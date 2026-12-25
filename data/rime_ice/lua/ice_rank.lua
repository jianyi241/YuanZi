-- Keep librime's candidate objects: a change in rank must also change what
-- Space, number keys, mouse and the expanded panel actually commit.
local db, refs, frequency = nil, 0, {}
local half_life = 14 * 86400
local function han(text)
  if not text or #text == 0 or #text > 36 then return false end
  for _, n in utf8.codes(text) do
    if n < 0x3400 or n > 0x9fff then return false end
  end
  return true
end

-- Each key holds up to six competing choices, not an ordered input log.
local function read(key, now)
  local weights = {}
  local value = db and db:fetch(key)
  if value then
    for word, count, stamp in value:gmatch("([^:;]+):([%d.]+):(%d+);") do
      local w = tonumber(count) * 0.5 ^ (math.max(0, now - tonumber(stamp)) / half_life)
      if w > 0.05 then weights[word] = w end
    end
  end
  return weights
end

local function learn(key, word, now)
  local weights = read(key, now)
  local words = {}
  weights[word] = (weights[word] or 0) + 1
  for text, weight in pairs(weights) do
    if text ~= word then weights[text] = weight * 0.8 end
    words[#words+1] = text
  end
  table.sort(words, function(a,b) return weights[a] > weights[b] end)
  local rows = {}
  for i = 1, math.min(6, #words) do
    local text = words[i]
    rows[i] = string.format("%s:%.4f:%d;", text, math.min(weights[text], 12), now)
  end
  db:update(key, table.concat(rows))
end

local function previous(env, ctx, now)
  if env.last and now - env.time < 30 and env.boundary == ctx:get_property("ice_boundary") then
    return env.last
  end
end

local function commit(env, ctx)
  local word, code = ctx:get_commit_text(), ctx.input
  if not db or ctx:get_option("incognito") or not han(word) or not code:match("^[a-z]+$") or #code > 48 then
    env.last, env.link = nil, nil
    return
  end
  local now = os.time()
  local prev = previous(env, ctx, now)
  learn("p/" .. code, word, now)
  if prev then
    learn("c/" .. prev .. "/" .. code, word, now)
    if #word >= 6 then learn("n/" .. prev .. "/" .. code:sub(1,1), word, now) end
  end
  -- A link survives only two consecutive commits inside the same boundary.
  -- Store competing continuations, never a sequence of timestamps or documents.
  if prev and env.link and prev ~= word and env.link.prev ~= word and #prev + #word <= 36 then
    learn("s/" .. env.link.prev .. "/" .. env.link.initial, prev .. word, now)
  end
  env.link = prev and #word <= 12 and prev ~= word and {prev=prev, initial=code:sub(1,1)} or nil
  if #word >= 12 and #code >= 7 then
    -- A short prefix can recall a repeatedly committed whole expression.
    learn("f/" .. code:sub(1,5), code .. "=" .. word, now)
  end
  env.last, env.time, env.boundary = word:sub(-12), now, ctx:get_property("ice_boundary")
end

-- Read through the active writer. Never open a second LevelDB handle, copy
-- a live database or expose context pairs to the dashboard.
local function library(ctx, name)
  if name ~= "ice_library" or not db or ctx:get_option("incognito") then return end
  local request = ctx:get_property(name)
  if request == "" then return end
  local code, word = request:match("^forget/([a-z]+)/(.+)$")
  if code and han(word) then
    local key = "p/" .. code
    local value = db:fetch(key) or ""
    local rows = {}
    for row in value:gmatch("[^;]+;") do
      if row:match("^([^:]+)") ~= word then rows[#rows+1] = row end
    end
    db:update(key, table.concat(rows))
  end
  local rows, now = {"ok"}, os.time()
  for key, value in db:query("p/"):iter() do
    local spelling = key:match("^p/([a-z]+)$")
    if spelling then
      for text, weight in pairs(read(key, now)) do
        if #rows > 10000 then
          rows[1] = "partial"
          break
        end
        rows[#rows+1] = string.format("%s %s %.4f", spelling, text, weight)
      end
      if rows[1] == "partial" then break end
    end
  end
  ctx:set_property("ice_library_result", table.concat(rows, "\n"))
end

local function init(env)
  if refs == 0 then
    local store = LevelDb(rime_api.get_user_data_dir() .. "/ice_preferences")
    if store:open() then db = store end
    -- Corpus prior for ambiguous one-key abbreviations. Zero counts in
    -- traditional essay data are missing evidence, not a negative signal.
    if not next(frequency) then
      local f = io.open(rime_api.get_shared_data_dir() .. "/essay.txt", "r")
      if f then
        for line in f:lines() do
          local char, count = line:match("^(...)%s+(%d+)$")
          if char and tonumber(count) >= 10000 then frequency[char] = tonumber(count) end
        end
        f:close()
      end
    end
  end
  refs = refs + 1
  env.library = env.engine.context.property_update_notifier:connect(library)
  env.connection = env.engine.context.commit_notifier:connect(function(ctx) commit(env, ctx) end)
end

local function fini(env)
  env.library:disconnect()
  env.connection:disconnect()
  refs = refs - 1
  if refs == 0 and db then
    -- DbAccessor destructors need the LevelDB cache to still be alive.
    collectgarbage("collect")
    db:close()
    db = nil
  end
end

local function winner(key, now)
  local best, runner, prediction = 0, 0
  for text, weight in pairs(read(key, now)) do
    if weight > best then
      runner, best, prediction = best, weight, text
    else
      runner = math.max(runner, weight)
    end
  end
  if best >= 1.95 and best >= runner * 1.5 then return prediction end
end

local function rank(input, env)
  local ctx, now = env.engine.context, os.time()
  local code = ctx.input
  local personal, pairs_for_prefix = {}, {}
  local prediction, label = nil, "联想"
  if not ctx:get_option("incognito") and code:match("^[a-z]+$") and #code <= 48 then
    personal = read("p/" .. code, now)
    local prev = previous(env, ctx, now)
    if prev then
      pairs_for_prefix = read("c/" .. prev .. "/" .. code, now)
      if #code == 1 then
        local key = prev .. "/" .. code
        local phrase = winner("s/" .. key, now)
        local word = winner("n/" .. key, now)
        prediction = phrase and (not word or phrase:sub(1,#word) == word) and phrase or word
      end
    end
    if #code >= 5 then
      local entry = winner("f/" .. code:sub(1,5), now)
      if entry then
        local spelling, text = entry:match("^([a-z]+)=(.+)$")
        if spelling and #code < #spelling and spelling:sub(1,#code) == code then
          prediction = text
        end
      end
    end
  end
  local function emit(candidate)
    yield(candidate)
    if prediction then
      if prediction ~= candidate.text and candidate.start == 0 then
        yield(Candidate("association", 0, #code, prediction, label))
      end
      prediction = nil
    end
  end
  local limit = next(personal) and 24 or (#code == 1 and 12 or 0)
  local batch = {}
  local function flush()
    table.sort(batch, function(a,b)
      if a.score == b.score then return a.index < b.index end
      return a.score > b.score
    end)
    for _, item in ipairs(batch) do emit(item.candidate) end
  end
  for cand in input:iter() do
    if limit > 0 and (#batch == limit or cand.start ~= 0 or cand._end ~= #code) then
      flush()
      limit = 0
    end
    if limit == 0 then
      emit(cand)
    else
      local word, i = cand.text, #batch + 1
      local base = -math.log(i)
      if #code == 1 then
        base = base + 1.25 * math.log(1 + (frequency[word] or 0) / 400000)
      end
      local usage = personal[word] or 0
      local context = pairs_for_prefix[word] or 0
      -- One incidental pairing cannot override established preferences.
      local score = base + 2.6 * math.log(1 + usage) + 6 * math.log(math.max(1, context))
      batch[i] = {candidate=cand, score=score, index=i}
    end
  end
  if limit > 0 then flush() end
end

return {init=init, func=rank, fini=fini}
