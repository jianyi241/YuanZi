//
//  SquirrelAILookup.swift
//  Squirrel
//
//  Configurable OpenAI-compatible AI rare-character lookup panel & settings window.
//  Triggered only on explicit obscure hotkey (default ⌃⌥⇧A), menu item, or expanded-grid button.
//

import AppKit
import CoreText

// MARK: - Configuration & Shortcut Presets

enum SquirrelAIHotkeyPreset: String, CaseIterable {
  case ctrlOptShiftA = "ctrl_opt_shift_a"
  case ctrlOptShiftZ = "ctrl_opt_shift_z"
  case ctrlOptShiftSlash = "ctrl_opt_shift_slash"
  case disabled = "disabled"

  var title: String {
    switch self {
    case .ctrlOptShiftA: return "⌃⌥⇧A（默认・冷门防误触）"
    case .ctrlOptShiftZ: return "⌃⌥⇧Z（冷门防误触）"
    case .ctrlOptShiftSlash: return "⌃⌥⇧/（冷门防误触）"
    case .disabled: return "关闭快捷键（仅从菜单 / 面板按钮唤起）"
    }
  }

  var shortDisplay: String {
    switch self {
    case .ctrlOptShiftA: return "⌃⌥⇧A"
    case .ctrlOptShiftZ: return "⌃⌥⇧Z"
    case .ctrlOptShiftSlash: return "⌃⌥⇧/"
    case .disabled: return "无快捷键"
    }
  }

  func matches(event: NSEvent) -> Bool {
    guard self != .disabled else { return false }
    let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
    guard mods == [.control, .option, .shift] else { return false }
    switch self {
    case .ctrlOptShiftA: return event.keyCode == 0   // A
    case .ctrlOptShiftZ: return event.keyCode == 6   // Z
    case .ctrlOptShiftSlash: return event.keyCode == 44 // /
    case .disabled: return false
    }
  }
}

final class SquirrelAIConfig {
  static let shared = SquirrelAIConfig()

  private let baseURLKey = "SquirrelAIBaseURL"
  private let apiKeyKey = "SquirrelAIApiKey"
  private let modelKey = "SquirrelAIModel"
  private let hotkeyKey = "SquirrelAIHotkeyPreset"

  var baseURL: String {
    get { UserDefaults.standard.string(forKey: baseURLKey) ?? "" }
    set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: baseURLKey) }
  }

  var apiKey: String {
    get { UserDefaults.standard.string(forKey: apiKeyKey) ?? "" }
    set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: apiKeyKey) }
  }

  var model: String {
    get { UserDefaults.standard.string(forKey: modelKey) ?? "" }
    set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: modelKey) }
  }

  var temperature: Double? {
    get { UserDefaults.standard.object(forKey: "SquirrelAITemperature") as? Double }
    set { UserDefaults.standard.set(newValue, forKey: "SquirrelAITemperature") }
  }

  var maxTokens: Int? {
    get { UserDefaults.standard.object(forKey: "SquirrelAIMaxTokens") as? Int }
    set { UserDefaults.standard.set(newValue, forKey: "SquirrelAIMaxTokens") }
  }

  var hotkeyPreset: SquirrelAIHotkeyPreset {
    get {
      guard let raw = UserDefaults.standard.string(forKey: hotkeyKey),
            let preset = SquirrelAIHotkeyPreset(rawValue: raw) else {
        return .ctrlOptShiftA
      }
      return preset
    }
    set {
      UserDefaults.standard.set(newValue.rawValue, forKey: hotkeyKey)
    }
  }

  var isConfigured: Bool {
    guard let host = Self.chatCompletionsURL(baseURL)?.host else { return false }
    return !model.isEmpty && (!apiKey.isEmpty || ["localhost", "127.0.0.1", "[::1]"].contains(host))
  }

  static func chatCompletionsURL(_ baseURL: String) -> URL? {
    var s = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    while s.hasSuffix("/") { s.removeLast() }
    guard let url = URL(string: s), let scheme = url.scheme?.lowercased(),
          ["http", "https"].contains(scheme), url.host != nil else { return nil }
    if s.hasSuffix("/chat/completions") {
      return URL(string: s)
    } else if s.hasSuffix("/v1") || s.hasSuffix("/v1beta") || s.hasSuffix("/api/v3") {
      return URL(string: "\(s)/chat/completions")
    } else {
      return URL(string: "\(s)/v1/chat/completions")
    }
  }
}

// MARK: - Shared Edit-Key Helper for LSUIElement IMK Panels

/// Because Squirrel is an LSUIElement IMK process without a standard Edit mainMenu,
/// panels must explicitly route ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z to the active field editor.
private func handleStandardTextEditShortcut(_ event: NSEvent) -> Bool {
  let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
  guard mods == .command || mods == [.command, .shift] else { return false }
  guard let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
  if mods == .command {
    switch key {
    case "v": return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
    case "c": return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
    case "x": return NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
    case "a": return NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil)
    case "z": return NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
    default: return false
    }
  } else if mods == [.command, .shift] && key == "z" {
    return NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
  }
  return false
}

// MARK: - OpenAI-Compatible Client & Cache

struct AICandidateResult: Decodable, Equatable {
  let char: String
  let pinyin: String
  let meaning: String
}

final class SquirrelAIClient {
  static let shared = SquirrelAIClient()

  private var cache: [String: [AICandidateResult]] = [:]
  private var cacheOrder: [String] = []
  private let maxCacheEntries = 64

  private let session: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 18
    cfg.timeoutIntervalForResource = 25
    return URLSession(configuration: cfg)
  }()

  @discardableResult
  func lookup(query rawQuery: String, completion: @escaping (Result<[AICandidateResult], Error>) -> Void) -> URLSessionDataTask? {
    let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else {
      completion(.success([]))
      return nil
    }

    let cfg = SquirrelAIConfig.shared
    guard let url = SquirrelAIConfig.chatCompletionsURL(cfg.baseURL) else {
      completion(.failure(makeError("Base URL 格式无效，请检查设置。")))
      return nil
    }
    guard cfg.isConfigured else {
      completion(.failure(makeError("请在设置中填写模型 ID 和所需密钥。")))
      return nil
    }

    let cacheKey = [url.absoluteString, cfg.model, String(describing: cfg.temperature), String(describing: cfg.maxTokens), query].joined(separator: "\u{0}")
    if let cached = cache[cacheKey] {
      completion(.success(cached))
      return nil
    }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if !cfg.apiKey.isEmpty {
      req.setValue("Bearer \(cfg.apiKey)", forHTTPHeaderField: "Authorization")
    }

    let systemPrompt = """
    你是中文生僻字、异体字与汉字反查专家。用户会用拆字结构、偏旁组合、读音线索或含义描述一个不认识或难打的汉字/词语。
    请严格只返回一个非空 JSON 数组（不要输出 markdown 代码块或额外废话），给出 3~8 个最相关的汉字或词语候选，按匹配度从高到低排序。
    示例1：输入“三个龙” -> [{"char":"龘","pinyin":"dá","meaning":"三龙，龙腾之貌"},{"char":"龖","pinyin":"dá","meaning":"双龙飞腾"}]
    示例2：输入“左边火右边华” -> [{"char":"烨","pinyin":"yè","meaning":"火光盛大、光辉灿烂"},{"char":"桦","pinyin":"huà","meaning":"木字旁，桦树"}]
    规则：
    1. 严禁返回空数组；若描述较模糊，也要给出最接近的候选字。
    2. char 必须是准确的目标汉字或词；pinyin 必须带声调；meaning 控制在 12 字以内。
    """

    var payload: [String: Any] = [
      "model": cfg.model,
      "messages": [
        ["role": "system", "content": systemPrompt],
        ["role": "user", "content": query]
      ]
    ]

    if let temperature = cfg.temperature { payload["temperature"] = temperature }
    if let maxTokens = cfg.maxTokens { payload["max_tokens"] = maxTokens }
    do {
      req.httpBody = try JSONSerialization.data(withJSONObject: payload)
    } catch {
      completion(.failure(error))
      return nil
    }

    let task = session.dataTask(with: req) { [weak self] data, response, error in
      if let error {
        DispatchQueue.main.async { completion(.failure(error)) }
        return
      }
      guard let http = response as? HTTPURLResponse, let data else {
        DispatchQueue.main.async { completion(.failure(self?.makeError("网络无响应") ?? NSError())) }
        return
      }
      guard (200...299).contains(http.statusCode) else {
        let body = String(data: data, encoding: .utf8) ?? ""
        let snippet = String(body.prefix(160))
        DispatchQueue.main.async {
          completion(.failure(self?.makeError("接口返回 HTTP \(http.statusCode)：\(snippet)") ?? NSError()))
        }
        return
      }

      do {
        let parsed = try Self.parseOpenAIResponse(data: data)
        let baseFont = (NSFont(name: "PingFang SC", size: 16) ?? NSFont.systemFont(ofSize: 16)) as CTFont
        var seen = Set<String>()
        let filtered = parsed.filter { item in
          let ch = item.char.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !ch.isEmpty, ch.count <= 16, ch.unicodeScalars.allSatisfy({ $0.properties.isIdeographic }), seen.insert(ch).inserted else { return false }
          // Allow renderable rare CJK Extension B-I chars in AI lookup (only exclude genuine LastResort/missing glyphs)
          return Self.hasRenderableRareGlyphs(for: ch, baseFont: baseFont)
        }
        DispatchQueue.main.async {
          if !filtered.isEmpty {
            self?.storeCache(query: cacheKey, items: filtered)
          }
          completion(.success(filtered))
        }
      } catch {
        DispatchQueue.main.async { completion(.failure(error)) }
      }
    }
    task.resume()
    return task
  }

  func testConnection(baseURL: String, apiKey: String, model: String, temperature: Double?, maxTokens: Int?, completion: @escaping (Result<String, Error>) -> Void) {
    let endpoint = SquirrelAIConfig.chatCompletionsURL(baseURL)
    guard let url = endpoint else {
      completion(.failure(makeError("Base URL 格式无效")))
      return
    }

    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      req.setValue("Bearer \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
    }
    var payload: [String: Any] = [
      "model": model.trimmingCharacters(in: .whitespacesAndNewlines),
      "messages": [
        ["role": "user", "content": "回复OK"]
      ]
    ]
    if let temperature { payload["temperature"] = temperature }
    if let maxTokens { payload["max_tokens"] = maxTokens }
    req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
    let start = CFAbsoluteTimeGetCurrent()

    session.dataTask(with: req) { [weak self] data, response, error in
      let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
      if let error {
        DispatchQueue.main.async { completion(.failure(error)) }
        return
      }
      guard let http = response as? HTTPURLResponse else {
        DispatchQueue.main.async { completion(.failure(self?.makeError("无响应") ?? NSError())) }
        return
      }
      if (200...299).contains(http.statusCode) {
        DispatchQueue.main.async { completion(.success("连接成功（\(ms) ms）")) }
      } else {
        let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        DispatchQueue.main.async {
          completion(.failure(self?.makeError("HTTP \(http.statusCode)：\(body.prefix(120))") ?? NSError()))
        }
      }
    }.resume()
  }

  private func storeCache(query: String, items: [AICandidateResult]) {
    cache[query] = items
    cacheOrder.removeAll { $0 == query }
    cacheOrder.append(query)
    while cacheOrder.count > maxCacheEntries {
      let oldest = cacheOrder.removeFirst()
      cache.removeValue(forKey: oldest)
    }
  }

  private func makeError(_ message: String) -> NSError {
    NSError(domain: "SquirrelAI", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
  }

  private static func hasRenderableRareGlyphs(for text: String, baseFont: CTFont) -> Bool {
    guard !text.isEmpty else { return false }
    for scalar in text.unicodeScalars {
      let v = scalar.value
      if v == 0xFFFD || (v >= 0xE000 && v <= 0xF8FF) || v >= 0xF0000 { return false }
      if v < 0x2E80 { continue }
      let s = String(scalar)
      let utf16 = Array(s.utf16)
      let fb = CTFontCreateForString(baseFont, s as CFString, CFRange(location: 0, length: utf16.count))
      let ps = CTFontCopyPostScriptName(fb) as String
      var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
      let ok = CTFontGetGlyphsForCharacters(fb, utf16, &glyphs, utf16.count)
      if ps.contains("LastResort") || !ok || (glyphs.first ?? 0) == 0 {
        return false
      }
    }
    return true
  }

  private static func decodeLooseItems(from jsonArray: [[String: Any]]) -> [AICandidateResult] {
    var out: [AICandidateResult] = []
    for dict in jsonArray {
      let ch = (dict["char"] as? String)
        ?? (dict["word"] as? String)
        ?? (dict["character"] as? String)
        ?? (dict["text"] as? String)
        ?? ""
      let py = (dict["pinyin"] as? String)
        ?? (dict["py"] as? String)
        ?? ""
      let meaning = (dict["meaning"] as? String)
        ?? (dict["desc"] as? String)
        ?? (dict["explain"] as? String)
        ?? ""
      let trimmed = ch.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        out.append(AICandidateResult(char: trimmed, pinyin: py.trimmingCharacters(in: .whitespacesAndNewlines), meaning: meaning.trimmingCharacters(in: .whitespacesAndNewlines)))
      }
    }
    return out
  }

  private static func parseOpenAIResponse(data: Data) throws -> [AICandidateResult] {
    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let choices = root["choices"] as? [[String: Any]],
          let first = choices.first,
          let msg = first["message"] as? [String: Any] else {
      throw NSError(domain: "SquirrelAI", code: -2, userInfo: [NSLocalizedDescriptionKey: "接口返回格式异常，缺少 choices.message"])
    }

    var content = (msg["content"] as? String) ?? ""
    if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
       let reasoning = msg["reasoning_content"] as? String {
      content = reasoning
    }
    content = content.trimmingCharacters(in: .whitespacesAndNewlines)

    // 1. Try JSON array [...] (strict or loose keys)
    if let startIdx = content.firstIndex(of: "["), let endIdx = content.lastIndex(of: "]"), startIdx < endIdx {
      let jsonSlice = String(content[startIdx...endIdx])
      if let jsonData = jsonSlice.data(using: .utf8) {
        if let items = try? JSONDecoder().decode([AICandidateResult].self, from: jsonData), !items.isEmpty {
          return items
        }
        if let rawArr = try? JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]] {
          let loose = decodeLooseItems(from: rawArr)
          if !loose.isEmpty { return loose }
        }
      }
    }

    // 2. Try wrapped JSON object {"results": [...]} / {"candidates": [...]} / {"data": [...]}
    if let startIdx = content.firstIndex(of: "{"), let endIdx = content.lastIndex(of: "}"), startIdx < endIdx {
      let objSlice = String(content[startIdx...endIdx])
      if let objData = objSlice.data(using: .utf8),
         let obj = try? JSONSerialization.jsonObject(with: objData) as? [String: Any] {
        for key in ["results", "candidates", "data", "items", "list"] {
          if let arr = obj[key] as? [[String: Any]] {
            let loose = decodeLooseItems(from: arr)
            if !loose.isEmpty { return loose }
          }
        }
        let single = decodeLooseItems(from: [obj])
        if !single.isEmpty { return single }
      }
    }

    // 3. Fallback: extract "汉字 (pinyin) - 释义" lines if model answered in plain text
    var fallbackItems: [AICandidateResult] = []
    if let regex = try? NSRegularExpression(pattern: "([\\p{Han}]{1,4})[\\s（(]+([a-zA-Zāáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜü\\s]+)[)）]?[\\s:：\\-—]*(.*)") {
      for line in content.split(separator: "\n") {
        let s = String(line)
        let nsRange = NSRange(s.startIndex..., in: s)
        if let m = regex.firstMatch(in: s, range: nsRange),
           let r1 = Range(m.range(at: 1), in: s),
           let r2 = Range(m.range(at: 2), in: s) {
          let ch = String(s[r1])
          let py = String(s[r2]).trimmingCharacters(in: .whitespaces)
          let desc = Range(m.range(at: 3), in: s).map { String(s[$0]).trimmingCharacters(in: .whitespaces) } ?? ""
          fallbackItems.append(AICandidateResult(char: ch, pinyin: py, meaning: String(desc.prefix(14))))
          if fallbackItems.count >= 8 { break }
        }
      }
    }
    if !fallbackItems.isEmpty {
      return fallbackItems
    }

    throw NSError(domain: "SquirrelAI", code: -3, userInfo: [NSLocalizedDescriptionKey: "模型未返回有效候选：\(content.prefix(80))"])
  }
}

// MARK: - Clean Borderless Elevated Text Input Container

/// Modern borderless input container: no harsh outline, slightly lighter elevated fill,
/// generous horizontal & vertical padding.
private final class SoftInputContainer: NSView {
  let textField: NSTextField

  init(placeholder: String, fontSize: CGFloat = 14.5, secure: Bool = false) {
    self.textField = secure ? NSSecureTextField() : NSTextField()
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 10
    layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.095).cgColor

    textField.placeholderAttributedString = NSAttributedString(
      string: placeholder,
      attributes: [
        .font: NSFont(name: "PingFang SC", size: fontSize) ?? NSFont.systemFont(ofSize: fontSize),
        .foregroundColor: NSColor(white: 1.0, alpha: 0.36)
      ]
    )
    textField.font = NSFont(name: "PingFang SC", size: fontSize) ?? NSFont.systemFont(ofSize: fontSize)
    textField.textColor = NSColor(white: 0.96, alpha: 1.0)
    textField.backgroundColor = .clear
    textField.drawsBackground = false
    textField.isBezeled = false
    textField.isBordered = false
    textField.focusRingType = .none
    textField.lineBreakMode = .byTruncatingHead
    textField.usesSingleLineMode = true
    textField.cell?.isScrollable = true
    textField.translatesAutoresizingMaskIntoConstraints = false

    addSubview(textField)
    NSLayoutConstraint.activate([
      textField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
      textField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13),
      textField.centerYAnchor.constraint(equalTo: centerYAnchor)
    ])
  }

  required init?(coder: NSCoder) { fatalError() }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(textField)
  }
}

// MARK: - Subtle Pill Action Button

private final class SoftPillButton: NSView {
  private let label: NSTextField
  private let baseBg: NSColor
  private let hoverBg: NSColor
  private let onClick: () -> Void
  private var isHovered = false
  private var trackingArea: NSTrackingArea?

  init(
    title: String,
    fontSize: CGFloat = 13,
    weight: NSFont.Weight = .medium,
    textColor: NSColor = .white,
    baseBg: NSColor,
    hoverBg: NSColor,
    cornerRadius: CGFloat = 9,
    onClick: @escaping () -> Void
  ) {
    self.label = NSTextField(labelWithString: title)
    self.baseBg = baseBg
    self.hoverBg = hoverBg
    self.onClick = onClick
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = cornerRadius
    layer?.backgroundColor = baseBg.cgColor

    label.font = NSFont.systemFont(ofSize: fontSize, weight: weight)
    label.textColor = textColor
    label.alignment = .center
    label.translatesAutoresizingMaskIntoConstraints = false
    addSubview(label)
    NSLayoutConstraint.activate([
      label.centerXAnchor.constraint(equalTo: centerXAnchor),
      label.centerYAnchor.constraint(equalTo: centerYAnchor)
    ])
  }

  required init?(coder: NSCoder) { fatalError() }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let ta = trackingArea { removeTrackingArea(ta) }
    let ta = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
    addTrackingArea(ta)
    trackingArea = ta
  }

  override func mouseEntered(with event: NSEvent) {
    isHovered = true
    layer?.backgroundColor = hoverBg.cgColor
  }

  override func mouseExited(with event: NSEvent) {
    isHovered = false
    layer?.backgroundColor = baseBg.cgColor
  }

  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) {
      onClick()
    }
  }
}

// MARK: - Result Card View

private final class AIResultCardButton: NSView {
  let index: Int
  let result: AICandidateResult
  private let onSelect: (AICandidateResult) -> Void
  private var isHovered = false
  private var trackingArea: NSTrackingArea?

  init(index: Int, result: AICandidateResult, onSelect: @escaping (AICandidateResult) -> Void) {
    self.index = index
    self.result = result
    self.onSelect = onSelect
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 10
    updateAppearance()
    setupUI()
  }

  required init?(coder: NSCoder) { fatalError() }

  private func setupUI() {
    let badge = NSTextField(labelWithString: "⌘\(index + 1)")
    badge.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
    badge.textColor = NSColor(white: 1.0, alpha: 0.36)
    badge.translatesAutoresizingMaskIntoConstraints = false

    let charLabel = NSTextField(labelWithString: result.char)
    charLabel.font = NSFont(name: "PingFang SC", size: 22) ?? NSFont.systemFont(ofSize: 22, weight: .medium)
    charLabel.textColor = .white
    charLabel.translatesAutoresizingMaskIntoConstraints = false

    let pyLabel = NSTextField(labelWithString: result.pinyin)
    pyLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
    pyLabel.textColor = NSColor(srgbRed: 0.94, green: 0.68, blue: 0.82, alpha: 1.0)
    pyLabel.translatesAutoresizingMaskIntoConstraints = false

    let meaningLabel = NSTextField(labelWithString: result.meaning)
    meaningLabel.font = NSFont.systemFont(ofSize: 11.5)
    meaningLabel.textColor = NSColor(white: 1.0, alpha: 0.66)
    meaningLabel.lineBreakMode = .byTruncatingTail
    meaningLabel.translatesAutoresizingMaskIntoConstraints = false

    addSubview(badge)
    addSubview(charLabel)
    addSubview(pyLabel)
    addSubview(meaningLabel)

    NSLayoutConstraint.activate([
      badge.topAnchor.constraint(equalTo: topAnchor, constant: 7),
      badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),

      charLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
      charLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

      pyLabel.leadingAnchor.constraint(equalTo: charLabel.trailingAnchor, constant: 10),
      pyLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
      pyLabel.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -6),

      meaningLabel.leadingAnchor.constraint(equalTo: charLabel.trailingAnchor, constant: 10),
      meaningLabel.topAnchor.constraint(equalTo: pyLabel.bottomAnchor, constant: 2),
      meaningLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
      meaningLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -7)
    ])
  }

  private func updateAppearance() {
    if isHovered {
      layer?.backgroundColor = NSColor(srgbRed: 0.50, green: 0.32, blue: 0.62, alpha: 0.55).cgColor
    } else {
      layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.065).cgColor
    }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let ta = trackingArea { removeTrackingArea(ta) }
    let ta = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
    addTrackingArea(ta)
    trackingArea = ta
  }

  override func mouseEntered(with event: NSEvent) {
    isHovered = true
    updateAppearance()
  }

  override func mouseExited(with event: NSEvent) {
    isHovered = false
    updateAppearance()
  }

  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) {
      onSelect(result)
    }
  }
}

// MARK: - Keyable Floating Panels

private final class AILookupPanel: NSPanel {
  var onEscape: (() -> Void)?
  var onNumberShortcut: ((Int) -> Bool)?

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }

  override func cancelOperation(_ sender: Any?) {
    onEscape?()
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.keyCode == 53 { // Escape
      onEscape?()
      return true
    }
    if handleStandardTextEditShortcut(event) {
      return true
    }
    let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if mods == .command,
       let chars = event.charactersIgnoringModifiers,
       chars.count == 1,
       let num = Int(chars), (1...8).contains(num) {
      if onNumberShortcut?(num - 1) == true {
        return true
      }
    }
    return super.performKeyEquivalent(with: event)
  }
}

private final class AISettingsPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.keyCode == 53 {
      orderOut(nil)
      return true
    }
    if handleStandardTextEditShortcut(event) {
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
}

// MARK: - Auto-Save AI Characters/Words into Rime User Custom Phrase Dictionary

enum SquirrelCustomPhraseStore {
  /// Convert tone-marked pinyin (e.g. "xī tè lā lì", "jié jué", "lüè", "dá") into
  /// Rime `custom_phrase` (stabledb) continuous input code without spaces ("xitelali", "jiejue", "lve", "da").
  static func normalizePinyin(_ raw: String) -> String {
    var s = raw.lowercased()
    // After j/q/x/y, ü is typed as "u" in standard Pinyin; only after l/n (or standalone) is it typed as "v".
    for (prefix, uUmlaut) in [("j", "ǖ"), ("j", "ǘ"), ("j", "ǚ"), ("j", "ǜ"), ("j", "ü"),
                              ("q", "ǖ"), ("q", "ǘ"), ("q", "ǚ"), ("q", "ǜ"), ("q", "ü"),
                              ("x", "ǖ"), ("x", "ǘ"), ("x", "ǚ"), ("x", "ǜ"), ("x", "ü"),
                              ("y", "ǖ"), ("y", "ǘ"), ("y", "ǚ"), ("y", "ǜ"), ("y", "ü")] {
      s = s.replacingOccurrences(of: prefix + uUmlaut, with: prefix + "u")
    }
    for uUmlaut in ["ǖ", "ǘ", "ǚ", "ǜ", "ü"] {
      s = s.replacingOccurrences(of: uUmlaut, with: "v")
    }
    let ms = NSMutableString(string: s)
    CFStringTransform(ms, nil, kCFStringTransformStripDiacritics, false)
    let stripped = (ms as String).lowercased()
    var result = ""
    for ch in stripped where ch >= "a" && ch <= "z" {
      result.append(ch)
    }
    return result
  }

  /// Save to custom_phrase.txt (continuous code without spaces) and trigger an async Rime redeploy
  /// so `table_translator@custom_phrase` (stabledb) reloads the new entry immediately.
  @discardableResult
  static func saveIfNeeded(char rawChar: String, pinyin rawPinyin: String) -> Bool {
    let text = rawChar.trimmingCharacters(in: .whitespacesAndNewlines)
    let code = normalizePinyin(rawPinyin)
    guard !text.isEmpty, !code.isEmpty, text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }

    let fileURL = SquirrelApp.userDir.appendingPathComponent("custom_phrase.txt")
    var existing = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
    if existing.isEmpty {
      existing = "# Rime table - AI 找字自动收录词库\n# 格式：字词<Tab>拼音<Tab>权重\n"
    }

    // Avoid duplicate (text, code) entries
    let prefixCheck = "\(text)\t\(code)\t"
    for line in existing.split(separator: "\n") {
      if line.hasPrefix(prefixCheck) {
        return false
      }
    }

    if !existing.hasSuffix("\n") {
      existing.append("\n")
    }
    existing.append("\(text)\t\(code)\t500\n")

    do {
      try FileManager.default.createDirectory(at: SquirrelApp.userDir, withIntermediateDirectories: true)
      try existing.write(to: fileURL, atomically: true, encoding: .utf8)
      #if !SQUIRREL_SANDBOX
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
        NSApp.squirrelAppDelegate.deploy()
      }
      #endif
      return true
    } catch {
      print("Failed to save AI word to custom_phrase.txt: \(error)")
      return false
    }
  }
}

// MARK: - AI Lookup Window Controller

final class SquirrelAILookupController: NSObject, NSTextFieldDelegate {
  static let shared = SquirrelAILookupController()

  private static var _pendingCommitText: String?
  private static var _pendingCommitTimestamp: Date = .distantPast

  static func consumePendingCommitText() -> String? {
    guard let text = _pendingCommitText else { return nil }
    _pendingCommitText = nil
    guard Date().timeIntervalSince(_pendingCommitTimestamp) < 3.0 else { return nil }
    return text
  }

  private let panelWidth: CGFloat = 500
  private let compactHeight: CGFloat = 114

  private var panel: AILookupPanel?
  private var previousApp: NSRunningApplication?
  private var queryField: NSTextField?
  private var statusLabel: NSTextField?
  private var hotkeyHintLabel: NSTextField?
  private var spinner: NSProgressIndicator?
  private var resultsGrid: NSStackView?
  private var currentResults: [AICandidateResult] = []
  private var queryGeneration: Int = 0

  func showWindow(initialQuery: String = "") {
    if let front = NSWorkspace.shared.frontmostApplication,
       front.bundleIdentifier != Bundle.main.bundleIdentifier {
      previousApp = front
    }

    if panel == nil {
      buildPanel()
    }
    guard let panel else { return }

    hotkeyHintLabel?.stringValue = SquirrelAIConfig.shared.hotkeyPreset.shortDisplay

    // Always start fresh on every open: clear previous query, results, and spinner!
    queryGeneration += 1
    spinner?.stopAnimation(nil)
    currentResults = []
    renderResults([])
    queryField?.stringValue = initialQuery

    if !SquirrelAIConfig.shared.isConfigured {
      statusLabel?.stringValue = "请先点击右上角「API 设置」填入 OpenAI 格式接口与 Key"
    } else {
      statusLabel?.stringValue = "输入描述后按回车查找 · 点击结果或按 ⌘1–⌘8 直接上屏并收录词库"
    }

    updatePanelHeight(forResultCount: 0, animated: false)
    positionPanelNearMouse(panel)
    NSApp.activate(ignoringOtherApps: true)
    panel.makeKeyAndOrderFront(nil)
    if let field = queryField {
      panel.makeFirstResponder(field)
      field.currentEditor()?.selectAll(nil)
    }

    if !initialQuery.isEmpty && SquirrelAIConfig.shared.isConfigured {
      runSearch()
    }
  }

  func closeAndReturnFocus() {
    panel?.orderOut(nil)
    if let app = previousApp, !app.isTerminated {
      app.activate(options: [])
    }
  }

  private func positionPanelNearMouse(_ panel: NSPanel) {
    let mouse = NSEvent.mouseLocation
    let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
    guard let visible = screen?.visibleFrame else {
      panel.center()
      return
    }
    let w = panel.frame.width
    let h = panel.frame.height
    let x = round(visible.midX - w * 0.5)
    let y = round(visible.minY + visible.height * 0.62 - h * 0.5)
    panel.setFrameOrigin(NSPoint(x: x, y: y))
  }

  private func updatePanelHeight(forResultCount count: Int, animated: Bool) {
    guard let panel else { return }
    let rows = min(4, (count + 1) / 2)
    let targetH: CGFloat = rows == 0
      ? compactHeight
      : compactHeight + CGFloat(rows) * 58.0 + 10.0
    var frame = panel.frame
    let delta = targetH - frame.height
    guard abs(delta) > 0.5 else { return }
    // Anchor top edge so the search bar never jumps vertically when results expand!
    frame.origin.y -= delta
    frame.size.height = targetH
    panel.setFrame(frame, display: true, animate: animated)
  }

  private func buildPanel() {
    let p = AILookupPanel(
      contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: compactHeight),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    p.level = .floating
    p.isOpaque = false
    p.backgroundColor = .clear
    p.hasShadow = true
    p.isMovableByWindowBackground = true
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    p.onEscape = { [weak self] in self?.closeAndReturnFocus() }
    p.onNumberShortcut = { [weak self] idx in
      guard let self, idx >= 0, idx < self.currentResults.count else { return false }
      self.commitSelection(self.currentResults[idx])
      return true
    }

    let root = NSView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: compactHeight))
    root.wantsLayer = true
    root.layer?.cornerRadius = 15
    root.layer?.backgroundColor = NSColor(srgbRed: 0.12, green: 0.10, blue: 0.16, alpha: 0.96).cgColor
    root.layer?.borderColor = NSColor(white: 1.0, alpha: 0.11).cgColor
    root.layer?.borderWidth = 1.0
    p.contentView = root

    // Header
    let title = NSTextField(labelWithString: "AI 找字")
    title.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
    title.textColor = NSColor(white: 0.94, alpha: 1.0)
    title.translatesAutoresizingMaskIntoConstraints = false

    let hint = NSTextField(labelWithString: SquirrelAIConfig.shared.hotkeyPreset.shortDisplay)
    hint.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
    hint.textColor = NSColor(white: 1.0, alpha: 0.42)
    hint.translatesAutoresizingMaskIntoConstraints = false
    self.hotkeyHintLabel = hint

    let settingsBtn = SoftPillButton(
      title: "API 设置",
      fontSize: 11.5,
      weight: .medium,
      textColor: NSColor(white: 0.85, alpha: 0.92),
      baseBg: NSColor(white: 1.0, alpha: 0.07),
      hoverBg: NSColor(white: 1.0, alpha: 0.14),
      cornerRadius: 6
    ) { [weak self] in
      self?.openSettings()
    }
    settingsBtn.translatesAutoresizingMaskIntoConstraints = false

    let closeBtn = SoftPillButton(
      title: "✕",
      fontSize: 12,
      weight: .medium,
      textColor: NSColor(white: 0.72, alpha: 0.9),
      baseBg: .clear,
      hoverBg: NSColor(white: 1.0, alpha: 0.10),
      cornerRadius: 6
    ) { [weak self] in
      self?.closeAndReturnFocus()
    }
    closeBtn.translatesAutoresizingMaskIntoConstraints = false

    // Borderless elevated soft-surface search input
    let inputBox = SoftInputContainer(
      placeholder: "描述字形或含义，如：三个龙、左边火右边华、上面竹下面天…",
      fontSize: 14.0
    )
    inputBox.translatesAutoresizingMaskIntoConstraints = false
    inputBox.textField.delegate = self
    self.queryField = inputBox.textField

    // Harmonious plum search button
    let searchBtn = SoftPillButton(
      title: "查找",
      fontSize: 13.5,
      weight: .semibold,
      textColor: .white,
      baseBg: NSColor(srgbRed: 0.51, green: 0.33, blue: 0.64, alpha: 1.0),
      hoverBg: NSColor(srgbRed: 0.59, green: 0.39, blue: 0.73, alpha: 1.0),
      cornerRadius: 10
    ) { [weak self] in
      self?.runSearch()
    }
    searchBtn.translatesAutoresizingMaskIntoConstraints = false

    let spin = NSProgressIndicator()
    spin.style = .spinning
    spin.controlSize = .small
    spin.isDisplayedWhenStopped = false
    spin.translatesAutoresizingMaskIntoConstraints = false
    self.spinner = spin

    let status = NSTextField(labelWithString: "输入描述后按回车查找 · 点击结果或按 ⌘1–⌘8 直接上屏")
    status.font = NSFont.systemFont(ofSize: 11.5)
    status.textColor = NSColor(white: 1.0, alpha: 0.50)
    status.lineBreakMode = .byTruncatingTail
    status.translatesAutoresizingMaskIntoConstraints = false
    self.statusLabel = status

    let grid = NSStackView()
    grid.orientation = .vertical
    grid.spacing = 8
    grid.alignment = .leading
    grid.translatesAutoresizingMaskIntoConstraints = false
    self.resultsGrid = grid

    for v in [title, hint, settingsBtn, closeBtn, inputBox, searchBtn, spin, status, grid] {
      root.addSubview(v)
    }

    NSLayoutConstraint.activate([
      title.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
      title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),

      hint.centerYAnchor.constraint(equalTo: title.centerYAnchor),
      hint.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 8),

      closeBtn.centerYAnchor.constraint(equalTo: title.centerYAnchor),
      closeBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
      closeBtn.widthAnchor.constraint(equalToConstant: 24),
      closeBtn.heightAnchor.constraint(equalToConstant: 22),

      settingsBtn.centerYAnchor.constraint(equalTo: title.centerYAnchor),
      settingsBtn.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -6),
      settingsBtn.widthAnchor.constraint(equalToConstant: 66),
      settingsBtn.heightAnchor.constraint(equalToConstant: 22),

      inputBox.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10),
      inputBox.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
      inputBox.heightAnchor.constraint(equalToConstant: 38),

      searchBtn.centerYAnchor.constraint(equalTo: inputBox.centerYAnchor),
      searchBtn.leadingAnchor.constraint(equalTo: inputBox.trailingAnchor, constant: 8),
      searchBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
      searchBtn.widthAnchor.constraint(equalToConstant: 66),
      searchBtn.heightAnchor.constraint(equalToConstant: 38),

      spin.topAnchor.constraint(equalTo: inputBox.bottomAnchor, constant: 10),
      spin.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),

      status.centerYAnchor.constraint(equalTo: spin.centerYAnchor),
      status.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
      status.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),

      grid.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 12),
      grid.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
      grid.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16)
    ])

    self.panel = p
  }

  private func openSettings() {
    SquirrelAISettingsController.shared.showWindow()
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
    if commandSelector == #selector(NSResponder.insertNewline(_:)) {
      runSearch()
      return true
    }
    if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
      closeAndReturnFocus()
      return true
    }
    return false
  }

  private func runSearch() {
    let query = queryField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !query.isEmpty else { return }

    queryGeneration += 1
    let gen = queryGeneration
    spinner?.startAnimation(nil)
    statusLabel?.stringValue = "      正在查找「\(query)」…"

    SquirrelAIClient.shared.lookup(query: query) { [weak self] result in
      guard let self, self.queryGeneration == gen else { return }
      self.spinner?.stopAnimation(nil)
      switch result {
      case .success(let items):
        self.currentResults = items
        self.renderResults(items)
        self.updatePanelHeight(forResultCount: items.count, animated: true)
        if items.isEmpty {
          self.statusLabel?.stringValue = "未找到匹配汉字，试试换一种描述方式"
        } else {
          self.statusLabel?.stringValue = "找到 \(items.count) 个候选 · 点击或按 ⌘1–⌘\(min(8, items.count)) 直接上屏"
        }
      case .failure(let err):
        self.currentResults = []
        self.renderResults([])
        self.updatePanelHeight(forResultCount: 0, animated: true)
        self.statusLabel?.stringValue = "查询失败：\(err.localizedDescription)"
      }
    }
  }

  private func renderResults(_ items: [AICandidateResult]) {
    guard let grid = resultsGrid else { return }
    for view in grid.arrangedSubviews {
      grid.removeArrangedSubview(view)
      view.removeFromSuperview()
    }
    let display = Array(items.prefix(8))
    let cols = 2
    let cardW: CGFloat = 230
    let cardH: CGFloat = 50

    var idx = 0
    while idx < display.count {
      let row = NSStackView()
      row.orientation = .horizontal
      row.spacing = 8
      row.distribution = .fillEqually
      for c in 0..<cols where idx + c < display.count {
        let item = display[idx + c]
        let card = AIResultCardButton(index: idx + c, result: item) { [weak self] chosen in
          self?.commitSelection(chosen)
        }
        card.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
          card.widthAnchor.constraint(equalToConstant: cardW),
          card.heightAnchor.constraint(equalToConstant: cardH)
        ])
        row.addArrangedSubview(card)
      }
      grid.addArrangedSubview(row)
      idx += cols
    }
  }

  private func commitSelection(_ item: AICandidateResult) {
    let text = item.char
    Self._pendingCommitText = text
    Self._pendingCommitTimestamp = Date()

    // Auto-save chosen rare character/word into ~/Library/Rime/custom_phrase.txt so future pinyin typing finds it directly!
    SquirrelCustomPhraseStore.saveIfNeeded(char: item.char, pinyin: item.pinyin)

    panel?.orderOut(nil)
    if let app = previousApp, !app.isTerminated {
      app.activate(options: [])
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
      if let unconsumed = Self._pendingCommitText, unconsumed == text {
        Self._pendingCommitText = nil
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(unconsumed, forType: .string)
        SquirrelApplicationDelegate.showMessage(msgText: "已复制「\(unconsumed)」，可直接 ⌘V 粘贴")
      }
    }
  }
}

// MARK: - OpenAI API Settings Window

final class SquirrelAISettingsController: NSObject {
  static let shared = SquirrelAISettingsController()

  private var window: AISettingsPanel?
  private var urlField: NSTextField?
  private var keyField: NSTextField?
  private var modelField: NSTextField?
  private var temperatureField: NSTextField?
  private var tokensField: NSTextField?
  private var hotkeyPopup: NSPopUpButton?
  private var statusLabel: NSTextField?

  func showWindow() {
    if window == nil {
      buildWindow()
    }
    guard let window else { return }
    let cfg = SquirrelAIConfig.shared
    urlField?.stringValue = cfg.baseURL
    keyField?.stringValue = cfg.apiKey
    modelField?.stringValue = cfg.model
    temperatureField?.stringValue = cfg.temperature.map { String($0) } ?? ""
    tokensField?.stringValue = cfg.maxTokens.map { String($0) } ?? ""
    if let idx = SquirrelAIHotkeyPreset.allCases.firstIndex(of: cfg.hotkeyPreset) {
      hotkeyPopup?.selectItem(at: idx)
    }
    statusLabel?.stringValue = "温度和最大输出留空时，使用服务端默认值。密钥保存在本机应用偏好设置中。"
    statusLabel?.textColor = NSColor(white: 1.0, alpha: 0.52)

    window.center()
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(cfg.baseURL.isEmpty ? urlField : modelField)
  }

  private func buildWindow() {
    let w: CGFloat = 480
    let h: CGFloat = 370
    let p = AISettingsPanel(
      contentRect: NSRect(x: 0, y: 0, width: w, height: h),
      styleMask: [.titled, .closable, .utilityWindow],
      backing: .buffered,
      defer: false
    )
    p.title = "AI 找字设置（OpenAI 兼容接口）"
    p.level = .floating
    p.isReleasedWhenClosed = false
    p.appearance = NSAppearance(named: .darkAqua)

    let root = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
    root.wantsLayer = true
    root.layer?.backgroundColor = NSColor(srgbRed: 0.12, green: 0.10, blue: 0.16, alpha: 1.0).cgColor
    p.contentView = root

    func makeLabel(_ text: String) -> NSTextField {
      let lbl = NSTextField(labelWithString: text)
      lbl.font = NSFont.systemFont(ofSize: 13, weight: .medium)
      lbl.textColor = NSColor(white: 0.90, alpha: 1.0)
      lbl.alignment = .right
      lbl.translatesAutoresizingMaskIntoConstraints = false
      return lbl
    }

    let urlLbl = makeLabel("Base URL")
    let keyLbl = makeLabel("API Key")
    let modelLbl = makeLabel("Model")
    let hotkeyLbl = makeLabel("唤起快捷键")
    let tempLabel = makeLabel("温度")
    let tokensLabel = makeLabel("最大输出")
    let temp = SoftInputContainer(placeholder: "可选", fontSize: 13.5)
    let tokens = SoftInputContainer(placeholder: "Token 数", fontSize: 13.5)
    temp.translatesAutoresizingMaskIntoConstraints = false
    tokens.translatesAutoresizingMaskIntoConstraints = false
    temperatureField = temp.textField
    tokensField = tokens.textField

    let urlBox = SoftInputContainer(placeholder: "https://你的服务地址/v1", fontSize: 13.5)
    urlBox.translatesAutoresizingMaskIntoConstraints = false
    self.urlField = urlBox.textField

    let keyBox = SoftInputContainer(placeholder: "本地服务可留空", fontSize: 13.5, secure: true)
    keyBox.translatesAutoresizingMaskIntoConstraints = false
    self.keyField = keyBox.textField

    let modelBox = SoftInputContainer(placeholder: "填写模型 ID", fontSize: 13.5)
    modelBox.translatesAutoresizingMaskIntoConstraints = false
    self.modelField = modelBox.textField

    let popup = NSPopUpButton()
    popup.translatesAutoresizingMaskIntoConstraints = false
    for preset in SquirrelAIHotkeyPreset.allCases {
      popup.addItem(withTitle: preset.title)
    }
    self.hotkeyPopup = popup

    let status = NSTextField(wrappingLabelWithString: "")
    status.font = NSFont.systemFont(ofSize: 11.5)
    status.textColor = NSColor(white: 1.0, alpha: 0.52)
    status.translatesAutoresizingMaskIntoConstraints = false
    self.statusLabel = status

    let testBtn = SoftPillButton(
      title: "测试连接",
      fontSize: 13,
      weight: .medium,
      textColor: NSColor(white: 0.92, alpha: 1.0),
      baseBg: NSColor(white: 1.0, alpha: 0.09),
      hoverBg: NSColor(white: 1.0, alpha: 0.16),
      cornerRadius: 8
    ) { [weak self] in
      self?.testAction()
    }
    testBtn.translatesAutoresizingMaskIntoConstraints = false

    let saveBtn = SoftPillButton(
      title: "保存设置",
      fontSize: 13,
      weight: .semibold,
      textColor: .white,
      baseBg: NSColor(srgbRed: 0.51, green: 0.33, blue: 0.64, alpha: 1.0),
      hoverBg: NSColor(srgbRed: 0.59, green: 0.39, blue: 0.73, alpha: 1.0),
      cornerRadius: 8
    ) { [weak self] in
      self?.saveAction()
    }
    saveBtn.translatesAutoresizingMaskIntoConstraints = false

    for v in [tempLabel, temp, tokensLabel, tokens, urlLbl, keyLbl, modelLbl, hotkeyLbl, urlBox, keyBox, modelBox, popup, status, testBtn, saveBtn] {
      root.addSubview(v)
    }

    NSLayoutConstraint.activate([
      urlLbl.topAnchor.constraint(equalTo: root.topAnchor, constant: 26),
      urlLbl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
      urlLbl.widthAnchor.constraint(equalToConstant: 78),
      urlBox.centerYAnchor.constraint(equalTo: urlLbl.centerYAnchor),
      urlBox.leadingAnchor.constraint(equalTo: urlLbl.trailingAnchor, constant: 12),
      urlBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
      urlBox.heightAnchor.constraint(equalToConstant: 32),

      keyLbl.topAnchor.constraint(equalTo: urlLbl.bottomAnchor, constant: 26),
      keyLbl.leadingAnchor.constraint(equalTo: urlLbl.leadingAnchor),
      keyLbl.widthAnchor.constraint(equalTo: urlLbl.widthAnchor),
      keyBox.centerYAnchor.constraint(equalTo: keyLbl.centerYAnchor),
      keyBox.leadingAnchor.constraint(equalTo: urlBox.leadingAnchor),
      keyBox.trailingAnchor.constraint(equalTo: urlBox.trailingAnchor),
      keyBox.heightAnchor.constraint(equalToConstant: 32),

      modelLbl.topAnchor.constraint(equalTo: keyLbl.bottomAnchor, constant: 26),
      modelLbl.leadingAnchor.constraint(equalTo: urlLbl.leadingAnchor),
      modelLbl.widthAnchor.constraint(equalTo: urlLbl.widthAnchor),
      modelBox.centerYAnchor.constraint(equalTo: modelLbl.centerYAnchor),
      modelBox.leadingAnchor.constraint(equalTo: urlBox.leadingAnchor),
      modelBox.trailingAnchor.constraint(equalTo: urlBox.trailingAnchor),
      modelBox.heightAnchor.constraint(equalToConstant: 32),

      tempLabel.topAnchor.constraint(equalTo: modelLbl.bottomAnchor, constant: 26),
      tempLabel.trailingAnchor.constraint(equalTo: modelLbl.trailingAnchor),
      temp.centerYAnchor.constraint(equalTo: tempLabel.centerYAnchor),
      temp.leadingAnchor.constraint(equalTo: modelBox.leadingAnchor),
      temp.widthAnchor.constraint(equalToConstant: 100),
      temp.heightAnchor.constraint(equalToConstant: 32),
      tokensLabel.leadingAnchor.constraint(equalTo: temp.trailingAnchor, constant: 22),
      tokensLabel.centerYAnchor.constraint(equalTo: temp.centerYAnchor),
      tokens.leadingAnchor.constraint(equalTo: tokensLabel.trailingAnchor, constant: 12),
      tokens.centerYAnchor.constraint(equalTo: temp.centerYAnchor),
      tokens.trailingAnchor.constraint(equalTo: modelBox.trailingAnchor),
      tokens.heightAnchor.constraint(equalToConstant: 32),

      hotkeyLbl.topAnchor.constraint(equalTo: tempLabel.bottomAnchor, constant: 26),
      hotkeyLbl.leadingAnchor.constraint(equalTo: urlLbl.leadingAnchor),
      hotkeyLbl.widthAnchor.constraint(equalTo: urlLbl.widthAnchor),
      popup.centerYAnchor.constraint(equalTo: hotkeyLbl.centerYAnchor),
      popup.leadingAnchor.constraint(equalTo: urlBox.leadingAnchor),
      popup.trailingAnchor.constraint(equalTo: urlBox.trailingAnchor),

      status.topAnchor.constraint(equalTo: hotkeyLbl.bottomAnchor, constant: 18),
      status.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
      status.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),

      saveBtn.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
      saveBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
      saveBtn.widthAnchor.constraint(equalToConstant: 92),
      saveBtn.heightAnchor.constraint(equalToConstant: 32),

      testBtn.centerYAnchor.constraint(equalTo: saveBtn.centerYAnchor),
      testBtn.trailingAnchor.constraint(equalTo: saveBtn.leadingAnchor, constant: -10),
      testBtn.widthAnchor.constraint(equalToConstant: 88),
      testBtn.heightAnchor.constraint(equalToConstant: 32)
    ])

    self.window = p
  }

  private func parameters() -> (temperature: Double?, maxTokens: Int?)? {
    let temp = temperatureField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let tokens = tokensField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let value = Double(temp)
    let limit = Int(tokens)
    guard temp.isEmpty || (value?.isFinite == true && (value ?? -1) >= 0),
          tokens.isEmpty || (limit ?? 0) > 0 else {
      statusLabel?.stringValue = "温度请填写非负数，最大输出请填写正整数，也可以留空。"
      statusLabel?.textColor = .systemOrange
      return nil
    }
    return (value, limit)
  }

  private func testAction() {
    guard let options = parameters() else { return }
    let url = urlField?.stringValue ?? ""
    let key = keyField?.stringValue ?? ""
    let model = modelField?.stringValue ?? ""
    statusLabel?.stringValue = "正在测试连接…"
    statusLabel?.textColor = NSColor(white: 0.88, alpha: 1.0)
    SquirrelAIClient.shared.testConnection(baseURL: url, apiKey: key, model: model, temperature: options.temperature, maxTokens: options.maxTokens) { [weak self] res in
      switch res {
      case .success(let msg):
        self?.statusLabel?.stringValue = "连接成功：\(msg)"
        self?.statusLabel?.textColor = NSColor(srgbRed: 0.48, green: 0.88, blue: 0.60, alpha: 1.0)
      case .failure(let err):
        self?.statusLabel?.stringValue = "连接失败：\(err.localizedDescription)"
        self?.statusLabel?.textColor = NSColor(srgbRed: 0.96, green: 0.52, blue: 0.54, alpha: 1.0)
      }
    }
  }

  private func saveAction() {
    guard let options = parameters() else { return }
    let cfg = SquirrelAIConfig.shared
    cfg.temperature = options.temperature
    cfg.maxTokens = options.maxTokens
    cfg.baseURL = urlField?.stringValue ?? ""
    cfg.apiKey = keyField?.stringValue ?? ""
    cfg.model = modelField?.stringValue ?? ""
    if let idx = hotkeyPopup?.indexOfSelectedItem,
       idx >= 0, idx < SquirrelAIHotkeyPreset.allCases.count {
      cfg.hotkeyPreset = SquirrelAIHotkeyPreset.allCases[idx]
    }
    UserDefaults.standard.synchronize()
    statusLabel?.stringValue = "已保存（唤起快捷键：\(cfg.hotkeyPreset.shortDisplay)）"
    statusLabel?.textColor = NSColor(srgbRed: 0.48, green: 0.88, blue: 0.60, alpha: 1.0)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      self?.window?.orderOut(nil)
    }
  }
}
