-- Conservative sentence repair. Partial pinyin, isolated words and valid
-- spellings stay with the native translator. No speculative key generation.
local syllables, index = {}, {}
local function init()
  if next(syllables) then return end
  local dir = rime_api.get_shared_data_dir()
  local chars = io.open(dir .. "/cn_dicts/8105.dict.yaml")
  if not chars then return end
  for line in chars:lines() do
    local py = line:match("^[^#%s]+%s+([a-z]+)%s")
    if py and (#py > 1 or py:match("^[aeo]$")) then syllables[py] = true end
  end
  chars:close()
  local file = io.open(dir .. "/sentence_words.tsv")
  if not file then return end
  for line in file:lines() do
    local py, word = line:match("^([a-z]+)%s+(%S+)$")
    if py then
      local key = py:sub(1,3) .. py:sub(-2)
      index[key] = index[key] or {}
      index[key][py] = word
    end
  end
  file:close()
end

-- Only allow a local edit surrounded by unchanged letters. Two changed
-- letters must be a transposition or a repeated pair, never arbitrary guesses.
local function close(a,b)
  if math.abs(#a-#b) > 2 then return false end
  local i = 1
  while i <= #a and a:sub(i,i) == b:sub(i,i) do i = i+1 end
  if #a < #b then return b:sub(i+#b-#a) == a:sub(i) and #b-#a == 1 end
  if #a > #b then
    return a:sub(i+#a-#b) == b:sub(i) and (#a-#b == 1 or a:sub(i-2,i-1) == a:sub(i,i+1))
  end
  return a:sub(i+1) == b:sub(i+1) or
    (a:sub(i,i) == b:sub(i+1,i+1) and a:sub(i+1,i+1) == b:sub(i,i) and a:sub(i+2) == b:sub(i+2))
end

local function translate(code, seg, env)
  local n = #code
  if n < 16 or n > 48 or seg.start ~= 0 or seg._end ~= n or not code:match("^[a-z]+$") then return end
  local left, right = {[0]=true}, {[n+1]=true}
  for i = 1,n do
    for j = math.max(1,i-5),i do
      if left[j-1] and syllables[code:sub(j,i)] then left[i] = true; break end
    end
  end
  if left[n] then return end
  for i = n,1,-1 do
    for j = i,math.min(n,i+5) do
      if right[j+1] and syllables[code:sub(i,j)] then right[i] = true; break end
    end
  end
  local fix, anchor, suffix
  for i = 3,n-7 do
    if left[i-1] then
      for j = i+5,math.min(i+29,n-2) do
        if right[j+1] then
          local bucket = index[code:sub(i,i+2) .. code:sub(j-1,j)]
          if bucket then
            for py, word in pairs(bucket) do
              if close(code:sub(i,j), py) then
                local alt = code:sub(1,i-1) .. py .. code:sub(j+1)
                if fix and fix ~= alt then return end
                fix, anchor, suffix = alt, word, code:sub(j+1)
              end
            end
          end
        end
      end
    end
  end
  if not fix then return end
  env.script = env.script or Component.Translator(env.engine, "", "script_translator@translator")
  -- A single trailing syllable often means the user is still composing.
  -- Require an independently recognized word after the repaired span.
  local tail = env.script:query(suffix,seg)
  if not tail then return end
  local ending
  for item in tail:iter() do
    if item._end == #suffix and #item.text >= 6 and item.quality > 0 then ending = item.text end
    break
  end
  if not ending then return end
  local result = env.script:query(fix,seg)
  if not result then return end
  for item in result:iter() do
    local start,finish = item.text:find(anchor,1,true)
    if item._end == #fix and #item.text >= 18 and start and start > 6 and item.text:sub(finish+1) == ending then
      local candidate = Candidate("correction",0,n,item.text,"整句纠错")
      candidate.quality = 1.1
      yield(candidate)
    end
    break
  end
end
return {init=init,func=translate}
