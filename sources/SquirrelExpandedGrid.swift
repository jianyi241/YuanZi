//
//  SquirrelExpandedGrid.swift
//  Squirrel
//
//  Multi-row, multi-column expandable candidate grid panel with macOS-style fixed number gutter
//  and bottom [ 词频 | 部首 | 笔画 | 表情 | 拆字 ] interactive filter tabs.
//

import AppKit
import CoreText

private struct HanziMetadataPayload: Decodable {
  let strokes: [String: Int]
  let radicals: [String: String]
  let components: [String: String]
  let emojis: [String: [String]]
}

final class SquirrelHanziMetadata {
  static let shared = SquirrelHanziMetadata()

  private var loaded = false
  private var strokes: [String: Int] = [:]
  private var radicals: [String: String] = [:]
  private var components: [String: String] = [:]
  private var emojis: [String: [String]] = [:]

  static let allPopularEmojis: [String] = [
    // 笑脸与情绪
    "😀", "😃", "😄", "😁", "😆", "😅", "🤣", "😂", "🙂", "🙃",
    "😉", "😊", "😇", "🥰", "😍", "🤩", "😘", "😗", "😚", "😋",
    "😛", "😜", "🤪", "😝", "🤑", "🤗", "🤭", "🤫", "🤔", "🤐",
    "🤨", "😐", "😑", "😶", "😏", "😒", "🙄", "😬", "😌", "😔",
    "😪", "🤤", "😴", "😷", "🤒", "🤕", "🤢", "🤮", "🥵", "🥶",
    "🥴", "😵", "🤯", "🤠", "🥳", "😎", "🤓", "🧐", "😕", "😟",
    "🙁", "😮", "😯", "😲", "😳", "🥺", "😦", "😧", "😨", "😰",
    "😥", "😢", "😭", "😱", "😖", "😣", "😞", "😓", "😩", "😫",
    "🥱", "😤", "😡", "😠", "🤬", "😈", "👿", "💀", "🤡", "👻",
    // 手势与人物
    "👍", "👎", "👌", "✌️", "🤞", "🤟", "🤘", "🤙", "👈", "👉",
    "👆", "👇", "☝️", "👋", "🤚", "🖐️", "✋", "👏", "🙌", "👐",
    "🤲", "🤝", "🙏", "💪", "🫶", "🫡", "🤦", "🤷", "🙆", "🙅",
    // 爱心与符号
    "❤️", "🧡", "💛", "💚", "💙", "💜", "🖤", "🤍", "🤎", "💔",
    "❤️‍🔥", "💕", "💞", "💓", "💗", "💖", "💘", "💝", "✨", "⭐",
    "🌟", "💫", "🔥", "💥", "💯", "💢", "💤", "💨", "🎉", "🎊",
    "🎈", "🎁", "🏆", "🥇", "🎵", "🎶", "✅", "❌", "⚠️", "❓",
    // 动物与自然
    "🐶", "🐱", "🐭", "🐹", "🐰", "🦊", "🐻", "🐼", "🐨", "🐯",
    "🦁", "🐮", "🐷", "🐸", "🐵", "🐔", "🐧", "🐦", "🕊️", "🦋",
    "🌸", "🌺", "🌻", "🌹", "🌷", "🍀", "🌿", "🍁", "🌙", "☀️",
    "⛅", "🌧️", "⛈️", "🌈", "❄️", "⚡", "🌊", "🌍", "🚀", "✈️",
    // 美食与日常
    "🍎", "🍓", "🍑", "🍉", "🍇", "🍋", "🥑", "🍔", "🍟", "🍕",
    "🍜", "🍣", "🍰", "🎂", "🍩", "🍪", "🍫", "☕", "🍵", "🧋",
    "🍺", "🍻", "🥂", "🍷", "📱", "💻", "⌨️", "📷", "🎧", "📌"
  ]

  private func ensureLoaded() {
    guard !loaded else { return }
    loaded = true
    var urls: [URL] = []
    if let shared = Bundle.main.sharedSupportURL {
      urls.append(shared.appendingPathComponent("hanzi_metadata.json"))
    }
    if let res = Bundle.main.resourceURL {
      urls.append(res.appendingPathComponent("hanzi_metadata.json"))
    }
    urls.append(URL(fileURLWithPath: "/Users/chenhao/project/my/inputMethod/squirrel/data/hanzi_metadata.json"))

    for url in urls where FileManager.default.fileExists(atPath: url.path) {
      if let data = try? Data(contentsOf: url),
         let decoded = try? JSONDecoder().decode(HanziMetadataPayload.self, from: data) {
        self.strokes = decoded.strokes
        self.radicals = decoded.radicals
        self.components = decoded.components
        self.emojis = decoded.emojis
        return
      }
    }
  }

  func radical(for text: String) -> String? {
    ensureLoaded()
    guard let first = text.first else { return nil }
    guard let rad = radicals[String(first)], !rad.isEmpty else { return nil }
    let baseFont = (NSFont(name: "PingFang SC", size: 14) ?? NSFont.systemFont(ofSize: 14)) as CTFont
    guard SquirrelInputController.hasRenderableGlyphs(for: rad, baseFont: baseFont) else { return nil }
    return rad
  }

  func strokeCount(for text: String) -> Int? {
    ensureLoaded()
    guard let first = text.first else { return nil }
    return strokes[String(first)]
  }

  func decomposition(for text: String) -> String? {
    ensureLoaded()
    guard let first = text.first else { return nil }
    let key = String(first)
    guard let comp = components[key], comp.count >= 2 || comp != key else { return nil }
    let baseFont = (NSFont(name: "PingFang SC", size: 14) ?? NSFont.systemFont(ofSize: 14)) as CTFont
    guard SquirrelInputController.hasRenderableGlyphs(for: comp, baseFont: baseFont) else { return nil }
    return comp
  }

  func matchedEmojis(for word: String) -> [String] {
    ensureLoaded()
    return emojis[word.lowercased()] ?? []
  }
}

enum ExpandedCandidateTab: Int, CaseIterable {
  case frequency = 0
  case emoji = 1
  case aiLookup = 2


  var title: String {
    switch self {
    case .frequency: return "词频"
    case .emoji: return "表情"
    case .aiLookup: return "AI 找字"
    }
  }
}

struct ExpandedCandidateItem {
  let globalIndex: Int
  let text: String
  let comment: String
  /// Non-nil for synthetic candidates (such as Emojis or inline AI results) that commit text directly.
  let directCommitText: String?
  /// Optional tone-marked pinyin for AI results so selecting them also saves to custom_phrase.txt.
  let aiPinyin: String?

  init(globalIndex: Int, text: String, comment: String, directCommitText: String? = nil, aiPinyin: String? = nil) {
    self.globalIndex = globalIndex
    self.text = text
    self.comment = comment
    self.directCommitText = directCommitText
    self.aiPinyin = aiPinyin
  }
}

struct ExpandedGridCell {
  let item: ExpandedCandidateItem
  let subtitle: String
  let row: Int
  let col: Int
  let colSpan: Int
  let indexInRow: Int
}

final class SquirrelExpandedGridView: NSView {
  static let columns = 5
  static let visibleRows = 5
  static let colWidth: CGFloat = 76.0
  static let rowHeight: CGFloat = 31.0
  static let preeditHeaderHeight: CGFloat = 24.0
  static let filterChipBarHeight: CGFloat = 26.0
  static let bottomTabBarHeight: CGFloat = 32.0
  /// Fixed left gutter in EVERY row so shortcut numbers never shift word alignment!
  static let badgeGutterWidth: CGFloat = 16.0

  private var rawItems: [ExpandedCandidateItem] = []
  var lookupWithoutCandidates: Bool { rawItems.isEmpty }
  private(set) var preedit: String = ""
  private(set) var activeTab: ExpandedCandidateTab = .frequency
  private(set) var filterChips: [String] = []
  private(set) var selectedChipIndex: Int = 0

  private(set) var cells: [ExpandedGridCell] = []
  private(set) var rows: [[ExpandedGridCell]] = []
  private(set) var highlightedCellIndex: Int = 0
  private(set) var scrollTopRow: Int = 0
  private var hoveredCellIndex: Int?

  private var chipRects: [NSRect] = []
  private var tabRects: [NSRect] = []

  // Auto-hiding overlay scrollbar state (hidden by default, visible only while scrolling)
  private var scrollbarAlpha: CGFloat = 0.0
  private var scrollbarHoldTimer: Timer?
  private var scrollbarFadeTimer: Timer?

  // Inline AI Lookup state inside the expanded panel's "AI 找字" tab
  private(set) var aiQuery: String = ""
  private var aiCaret = 0
  private var queryOrigin: CGFloat = 11
  private let queryFont = NSFont(name: "PingFang SC", size: 13.5) ?? NSFont.systemFont(ofSize: 13.5)
  var queryBox: NSRect {
    NSRect(x: 2, y: 2, width: max(120, bounds.width - 102), height: 28)
  }

  // Keep the document as the system key window. This editor owns only lookup events.
  func moveQueryCaret(_ offset: Int) {
    aiCaret = min(aiQuery.count, max(0, aiCaret + offset))
    needsDisplay = true
  }

  private func placeQueryCaret(at x: CGFloat) {
    var edge = queryOrigin
    aiCaret = 0
    for c in aiQuery {
      let width = (String(c) as NSString).size(withAttributes: [.font: queryFont]).width
      if x < edge + width / 2 { break }
      aiCaret += 1
      edge += width
    }
    needsDisplay = true
  }
  private(set) var aiComposingPreedit: String = ""
  private(set) var aiComposingCandidates: [String] = []
  private(set) var aiComposingHighlighted: Int = 0
  private(set) var aiStatusMessage: String = ""
  private(set) var aiIsLoading: Bool = false
  private var aiResults: [AICandidateResult] = []
  private var aiQueryGen: Int = 0
  private var lookupTask: URLSessionDataTask?
  var lookup: (String, @escaping (Result<[AICandidateResult], Error>) -> Void) -> URLSessionDataTask? =
    SquirrelAIClient.shared.lookup
  var onLeaveAI: (() -> Void)?
  private var lastFrequencyIndex: Int?
  private var aiSearchBtnRect: NSRect = .zero
  private var aiSettingsLinkRect: NSRect = .zero
  private var aiComposingCandRects: [NSRect] = []

  var isInInlineAIMode: Bool {
    activeTab == .aiLookup
  }

  /// Called when the user clicks "API 设置" inside the inline AI tab.
  var onOpenAISettings: (() -> Void)?
  /// Called when the user clicks a composing candidate inside the inline AI tab.
  var onSelectAIComposingCandidate: ((Int) -> Void)?

  var font: NSFont = NSFont(name: "PingFang SC", size: 16) ?? .systemFont(ofSize: 16)
  var labelFont: NSFont = NSFont(name: "PingFang SC", size: 11.5) ?? .systemFont(ofSize: 11.5)
  var subFont: NSFont = NSFont(name: "PingFang SC", size: 11) ?? .systemFont(ofSize: 11)
  var preeditColor: NSColor = NSColor(srgbRed: 0x79 / 255.0, green: 0x53 / 255.0, blue: 0x6b / 255.0, alpha: 1)
  var textColor: NSColor = NSColor(srgbRed: 0x49 / 255.0, green: 0x34 / 255.0, blue: 0x40 / 255.0, alpha: 1)
  var accentColor: NSColor = NSColor(srgbRed: 0x96 / 255.0, green: 0x37 / 255.0, blue: 0x59 / 255.0, alpha: 1)

  override var isFlipped: Bool { true }

  private var topContentOffset: CGFloat {
    if activeTab == .aiLookup {
      return 34.0 + (aiComposingCandidates.isEmpty ? 18.0 : 24.0)
    }
    var y: CGFloat = preedit.isEmpty ? 2.0 : Self.preeditHeaderHeight
    if !filterChips.isEmpty {
      y += Self.filterChipBarHeight
    }
    return y
  }

  var preferredGridSize: NSSize {
    let contentRows = activeTab == .aiLookup ? 4 : Self.visibleRows
    return NSSize(
      width: CGFloat(Self.columns) * Self.colWidth + 6.0,
      height: topContentOffset + CGFloat(contentRows) * Self.rowHeight + Self.bottomTabBarHeight
    )
  }

  var selectedItem: ExpandedCandidateItem? {
    guard highlightedCellIndex >= 0, highlightedCellIndex < cells.count else { return nil }
    return cells[highlightedCellIndex].item
  }

  func configure(
    preedit: String,
    items: [ExpandedCandidateItem],
    highlightedGlobalIndex: Int,
    theme: SquirrelTheme
  ) {
    self.preedit = preedit
    self.rawItems = items
    lastFrequencyIndex = highlightedGlobalIndex
    self.activeTab = .frequency
    self.selectedChipIndex = 0
    resetScrollbarImmediate()
    resetInlineAIState()
    self.font = theme.font
    self.labelFont = NSFont.monospacedDigitSystemFont(ofSize: max(11, theme.font.pointSize - 4.5), weight: .medium)
    self.subFont = NSFont(descriptor: theme.font.fontDescriptor, size: max(10.5, theme.font.pointSize - 5)) ?? .systemFont(ofSize: 11)
    if let fg = theme.preeditAttrs[.foregroundColor] as? NSColor {
      self.preeditColor = fg
    }
    if let fg = theme.attrs[.foregroundColor] as? NSColor {
      self.textColor = fg
    }
    if let fg = theme.highlightedAttrs[.foregroundColor] as? NSColor, theme.skin != nil {
      self.accentColor = fg
    }

    rebuildForActiveTab(preferredGlobalIndex: highlightedGlobalIndex)
  }

  func switchTab(_ tab: ExpandedCandidateTab) {
    guard tab != activeTab, !lookupWithoutCandidates || tab == .aiLookup else { return }
    if activeTab == .frequency { lastFrequencyIndex = selectedItem?.globalIndex }
    if activeTab == .aiLookup { endLookup() }
    activeTab = tab
    selectedChipIndex = 0
    resetScrollbarImmediate()
    if tab == .aiLookup {
      resetInlineAIState()
    }
    rebuildForActiveTab(preferredGlobalIndex: tab == .frequency ? lastFrequencyIndex : nil)
  }

  func cycleTab(forward: Bool) {
    // Tab (forward) / Shift+Tab (backward) cycles across [ 词频 | 表情 | AI 找字 ]
    let cycleTabs = ExpandedCandidateTab.allCases
    let currentIdx = cycleTabs.firstIndex(of: activeTab) ?? 0
    let nextIdx = (currentIdx + (forward ? 1 : cycleTabs.count - 1)) % cycleTabs.count
    switchTab(cycleTabs[nextIdx])
  }

  // MARK: - Inline AI Lookup Actions

  func endLookup() {
    guard isInInlineAIMode else { return }
    onLeaveAI?()
    resetInlineAIState()
  }

  private func invalidateResults() {
    aiQueryGen += 1
    lookupTask?.cancel()
    lookupTask = nil
    aiIsLoading = false
    aiResults = []
    aiStatusMessage = SquirrelAIConfig.shared.isConfigured
      ? "空格确认描述，回车查找，Esc 返回原输入"
      : "请在「设置」中配置模型和接口"
    if isInInlineAIMode { rebuildFilteredCells(preferredGlobalIndex: nil) }
    needsDisplay = true
  }

  func resetInlineAIState() {
    invalidateResults()
    aiQuery = ""
    aiCaret = 0
    aiComposingPreedit = ""
    aiComposingCandidates = []
    aiComposingHighlighted = 0
  }

  func showLookupHint(_ message: String) {
    aiStatusMessage = message
    needsDisplay = true
  }

  func appendAIQueryText(_ text: String) {
    guard activeTab == .aiLookup, !text.isEmpty else { return }
    invalidateResults()
    let before = String(aiQuery.prefix(aiCaret)) + text
    aiQuery = before + aiQuery.dropFirst(aiCaret)
    aiCaret = before.count
    aiComposingPreedit = ""
    aiComposingCandidates = []
    aiComposingHighlighted = 0
    needsDisplay = true
  }

  func backspaceAIQuery(forward: Bool = false) -> Bool {
    let index = forward ? aiCaret : aiCaret - 1
    guard activeTab == .aiLookup, index >= 0, index < aiQuery.count else { return false }
    invalidateResults()
    aiQuery.remove(at: aiQuery.index(aiQuery.startIndex, offsetBy: index))
    aiCaret = index
    needsDisplay = true
    return true
  }

  func updateAIComposing(preedit: String, candidates: [String], highlighted: Int) {
    guard activeTab == .aiLookup else { return }
    if !preedit.isEmpty && (aiIsLoading || !aiResults.isEmpty) { invalidateResults() }
    aiComposingPreedit = preedit
    aiComposingCandidates = Array(candidates.prefix(5))
    aiComposingHighlighted = highlighted
    needsDisplay = true
  }

  func triggerInlineAISearch() {
    guard activeTab == .aiLookup else { return }
    let q = aiQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty, !aiIsLoading, aiComposingPreedit.isEmpty else { return }
    invalidateResults()
    let gen = aiQueryGen
    aiIsLoading = true
    aiStatusMessage = "正在查找「\(q)」…"
    needsDisplay = true

    lookupTask = lookup(q) { [weak self] result in
      guard let self, self.aiQueryGen == gen, self.activeTab == .aiLookup else { return }
      self.lookupTask = nil
      self.aiIsLoading = false
      switch result {
      case .success(let items):
        self.aiResults = items
        if items.isEmpty {
          self.aiStatusMessage = "未找到匹配汉字，试试换个描述"
        } else {
          self.aiStatusMessage = "找到 \(items.count) 个候选 · 点击或按数字键直接上屏并收录词库"
        }
        self.rebuildFilteredCells(preferredGlobalIndex: nil)
      case .failure(let err):
        self.aiResults = []
        self.aiStatusMessage = "查询失败：\(err.localizedDescription)"
        self.rebuildFilteredCells(preferredGlobalIndex: nil)
      }
    }
  }

  func resetScrollbarImmediate() {
    scrollbarHoldTimer?.invalidate()
    scrollbarHoldTimer = nil
    scrollbarFadeTimer?.invalidate()
    scrollbarFadeTimer = nil
    scrollbarAlpha = 0.0
  }

  private func flashScrollbar() {
    guard rows.count > currentVisibleRows else { return }
    scrollbarHoldTimer?.invalidate()
    scrollbarFadeTimer?.invalidate()
    scrollbarAlpha = 1.0
    needsDisplay = true
    scrollbarHoldTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: false) { [weak self] _ in
      self?.startScrollbarFadeOut()
    }
  }

  private func startScrollbarFadeOut() {
    scrollbarFadeTimer?.invalidate()
    scrollbarFadeTimer = Timer.scheduledTimer(withTimeInterval: 0.025, repeats: true) { [weak self] timer in
      guard let self else {
        timer.invalidate()
        return
      }
      self.scrollbarAlpha = max(0.0, self.scrollbarAlpha - 0.10)
      self.needsDisplay = true
      if self.scrollbarAlpha <= 0.001 {
        self.scrollbarAlpha = 0.0
        timer.invalidate()
        self.scrollbarFadeTimer = nil
      }
    }
  }

  private var currentVisibleRows: Int {
    activeTab == .aiLookup ? 4 : Self.visibleRows
  }

  func cycleFilterChip(forward: Bool) {
    guard filterChips.count > 1 else { return }
    selectedChipIndex = (selectedChipIndex + (forward ? 1 : filterChips.count - 1)) % filterChips.count
    rebuildFilteredCells(preferredGlobalIndex: nil)
  }

  private func rebuildForActiveTab(preferredGlobalIndex: Int?) {
    filterChips = []
    selectedChipIndex = 0
    rebuildFilteredCells(preferredGlobalIndex: preferredGlobalIndex)
  }

  private func rebuildFilteredCells(preferredGlobalIndex: Int?) {
    let meta = SquirrelHanziMetadata.shared
    var displayPairs: [(ExpandedCandidateItem, String)] = []

    switch activeTab {
    case .frequency:
      // Frequency list + inline Apple Emoji matches (deduplicated against rime_ice native emoji candidates)
      var seenTexts = Set(rawItems.map { $0.text })
      var syntheticID = -1000
      for (idx, item) in rawItems.enumerated() {
        displayPairs.append((item, item.comment))
        if idx < 25 {
          for em in meta.matchedEmojis(for: item.text).prefix(1) where seenTexts.insert(em).inserted {
            displayPairs.append((ExpandedCandidateItem(globalIndex: syntheticID, text: em, comment: "", directCommitText: em), ""))
            syntheticID -= 1
          }
        }
      }

    case .emoji:
      // Independent full Emoji catalog (not filtered by current pinyin input)
      var syntheticID = -2000
      for em in SquirrelHanziMetadata.allPopularEmojis {
        displayPairs.append((ExpandedCandidateItem(globalIndex: syntheticID, text: em, comment: "", directCommitText: em), ""))
        syntheticID -= 1
      }

    case .aiLookup:
      var syntheticID = -3000
      for res in aiResults {
        let sub = res.meaning.isEmpty ? res.pinyin : "\(res.pinyin) · \(res.meaning)"
        let item = ExpandedCandidateItem(
          globalIndex: syntheticID,
          text: res.char,
          comment: sub,
          directCommitText: res.char,
          aiPinyin: res.pinyin
        )
        displayPairs.append((item, sub))
        syntheticID -= 1
      }
    }

    if displayPairs.isEmpty && activeTab != .aiLookup {
      displayPairs = rawItems.map { ($0, $0.comment) }
    }

    buildGridCells(from: displayPairs)

    if let preferredGlobalIndex,
       let idx = cells.firstIndex(where: { $0.item.globalIndex == preferredGlobalIndex && $0.item.directCommitText == nil }) {
      setHighlightedCell(index: idx)
    } else {
      setHighlightedCell(index: 0)
    }
  }

  private func buildGridCells(from pairs: [(ExpandedCandidateItem, String)]) {
    var builtCells: [ExpandedGridCell] = []
    var builtRows: [[ExpandedGridCell]] = []
    var currentRowCells: [ExpandedGridCell] = []
    var rowIdx = 0
    var colIdx = 0

    let wordAttrs: [NSAttributedString.Key: Any] = [.font: font]
    let subAttrs: [NSAttributedString.Key: Any] = [.font: subFont]

    for (item, sub) in pairs {
      var neededW = Self.badgeGutterWidth + (item.text as NSString).size(withAttributes: wordAttrs).width + 12.0
      if !sub.isEmpty {
        neededW += (sub as NSString).size(withAttributes: subAttrs).width + 4.0
      }
      let span = min(Self.columns, max(1, Int(ceil(neededW / Self.colWidth))))

      if colIdx + span > Self.columns && !currentRowCells.isEmpty {
        builtRows.append(currentRowCells)
        currentRowCells = []
        rowIdx += 1
        colIdx = 0
      }

      let cell = ExpandedGridCell(
        item: item,
        subtitle: sub,
        row: rowIdx,
        col: colIdx,
        colSpan: span,
        indexInRow: currentRowCells.count
      )
      currentRowCells.append(cell)
      builtCells.append(cell)
      colIdx += span

      if colIdx >= Self.columns {
        builtRows.append(currentRowCells)
        currentRowCells = []
        rowIdx += 1
        colIdx = 0
      }
    }
    if !currentRowCells.isEmpty {
      builtRows.append(currentRowCells)
    }

    self.cells = builtCells
    self.rows = builtRows
  }

  func setHighlightedCell(index: Int) {
    guard !cells.isEmpty else {
      highlightedCellIndex = 0
      scrollTopRow = 0
      needsDisplay = true
      return
    }
    let visRows = currentVisibleRows
    let oldScroll = scrollTopRow
    highlightedCellIndex = min(max(0, index), cells.count - 1)
    let targetRow = cells[highlightedCellIndex].row
    if targetRow < scrollTopRow {
      scrollTopRow = targetRow
    } else if targetRow >= scrollTopRow + visRows {
      scrollTopRow = targetRow - visRows + 1
    }
    scrollTopRow = max(0, min(scrollTopRow, max(0, rows.count - visRows)))
    if scrollTopRow != oldScroll {
      flashScrollbar()
    } else {
      needsDisplay = true
    }
  }

  func scrollRows(delta: Int) {
    let visRows = currentVisibleRows
    guard rows.count > visRows else { return }
    let nextTop = max(0, min(scrollTopRow + delta, rows.count - visRows))
    scrollTopRow = nextTop
    flashScrollbar()
  }

  func moveHorizontal(delta: Int) {
    guard !cells.isEmpty else { return }
    setHighlightedCell(index: highlightedCellIndex + delta)
  }

  /// Returns false when pressing Up on Row 0 (signals caller to collapse back to single-row bar!).
  func moveVertical(deltaRow: Int) -> Bool {
    guard highlightedCellIndex >= 0, highlightedCellIndex < cells.count else { return true }
    let currentCell = cells[highlightedCellIndex]
    let targetRow = currentCell.row + deltaRow
    if targetRow < 0 {
      return false
    }
    guard targetRow < rows.count else {
      return true
    }
    let targetColCenter = CGFloat(currentCell.col) + CGFloat(currentCell.colSpan) * 0.5
    let candidateRow = rows[targetRow]
    let best = candidateRow.min { a, b in
      let ca = CGFloat(a.col) + CGFloat(a.colSpan) * 0.5
      let cb = CGFloat(b.col) + CGFloat(b.colSpan) * 0.5
      return abs(ca - targetColCenter) < abs(cb - targetColCenter)
    } ?? candidateRow[0]
    if let bestPos = cells.firstIndex(where: { $0.row == best.row && $0.col == best.col }) {
      setHighlightedCell(index: bestPos)
    }
    return true
  }

  /// Returns candidate item for 1-based number shortcut (1..9) on the currently highlighted row.
  func itemForRowShortcut(_ number: Int) -> ExpandedCandidateItem? {
    guard number >= 1, highlightedCellIndex >= 0, highlightedCellIndex < cells.count else {
      return nil
    }
    let r = cells[highlightedCellIndex].row
    guard r < rows.count else { return nil }
    let idx = number - 1
    guard idx < rows[r].count else { return nil }
    return rows[r][idx].item
  }

  private func cellSlotRect(for cell: ExpandedGridCell) -> NSRect? {
    let visRow = cell.row - scrollTopRow
    guard visRow >= 0, visRow < currentVisibleRows else { return nil }
    return NSRect(
      x: CGFloat(cell.col) * Self.colWidth,
      y: topContentOffset + CGFloat(visRow) * Self.rowHeight,
      width: CGFloat(cell.colSpan) * Self.colWidth - 2.0,
      height: Self.rowHeight - 3.0
    )
  }

  /// Handles clicks on inline AI controls, filter chips, bottom tabs, or candidate cells.
  /// Returns selected ExpandedCandidateItem if a candidate cell was clicked; nil if a tab/control absorbed the click.
  func handleMouseClick(at point: NSPoint) -> ExpandedCandidateItem? {
    if activeTab == .aiLookup {
      if queryBox.contains(point) {
        if aiComposingPreedit.isEmpty {
          // Returning to editing must not leave Space/Return bound to a result.
          if aiIsLoading || !aiResults.isEmpty { invalidateResults() }
          placeQueryCaret(at: point.x)
        } else {
          showLookupHint("先按空格确认拼音，或按 Esc 取消拼音")
        }
        return nil
      }
      if aiSearchBtnRect.contains(point) {
        triggerInlineAISearch()
        return nil
      }
      if aiSettingsLinkRect.contains(point) {
        onOpenAISettings?()
        return nil
      }
      for (idx, rect) in aiComposingCandRects.enumerated() where rect.contains(point) {
        onSelectAIComposingCandidate?(idx)
        return nil
      }
    }
    for (idx, rect) in tabRects.enumerated() where rect.contains(point) {
      if !lookupWithoutCandidates, let tab = ExpandedCandidateTab(rawValue: idx) {
        switchTab(tab)
      }
      return nil
    }
    for (idx, rect) in chipRects.enumerated() where rect.contains(point) {
      selectedChipIndex = idx
      rebuildFilteredCells(preferredGlobalIndex: nil)
      return nil
    }
    if let cellIdx = hitTestCellIndex(at: point) {
      setHighlightedCell(index: cellIdx)
      return cells[cellIdx].item
    }
    return nil
  }

  private func hitTestCellIndex(at point: NSPoint) -> Int? {
    let visRows = currentVisibleRows
    for (idx, cell) in cells.enumerated() {
      let visRow = cell.row - scrollTopRow
      guard visRow >= 0, visRow < visRows else { continue }
      if let rect = cellSlotRect(for: cell), rect.contains(point) {
        return idx
      }
    }
    return nil
  }

  func updateHover(at point: NSPoint?) {
    let hit = point.flatMap { hitTestCellIndex(at: $0) }
    if hit != hoveredCellIndex {
      hoveredCellIndex = hit
      needsDisplay = true
    }
  }

  override func draw(_ dirtyRect: NSRect) {
    var cursorY: CGFloat = 2.0

    aiSearchBtnRect = .zero
    aiSettingsLinkRect = .zero
    aiComposingCandRects.removeAll()

    // 1. Inline AI Lookup header (borderless soft-surface query box + search/settings + composing strip)
    if activeTab == .aiLookup {
      let btnW: CGFloat = 46.0
      let setW: CGFloat = 38.0
      let boxH: CGFloat = 28.0
      let boxRect = queryBox
      let border = NSBezierPath(roundedRect: boxRect, xRadius: 8, yRadius: 8)
      accentColor.withAlphaComponent(0.08).setFill()
      border.fill()
      accentColor.withAlphaComponent(0.5).setStroke()
      border.stroke()
      let style: [NSAttributedString.Key: Any] = [.font: queryFont, .foregroundColor: textColor]
      let queryAttr = NSMutableAttributedString(string: String(aiQuery.prefix(aiCaret)), attributes: style)
      queryAttr.append(NSAttributedString(string: aiComposingPreedit, attributes: [
        .font: queryFont, .foregroundColor: accentColor, .underlineStyle: NSUnderlineStyle.single.rawValue
      ]))
      let caretX = queryAttr.size().width
      queryAttr.append(NSAttributedString(string: String(aiQuery.dropFirst(aiCaret)), attributes: style))
      if queryAttr.length == 0 {
        queryAttr.append(NSAttributedString(string: "直接打字描述生僻字，回车查找…", attributes: [
          .font: queryFont, .foregroundColor: preeditColor.withAlphaComponent(0.45)
        ]))
      }
      let qSize = queryAttr.size()
      queryOrigin = min(boxRect.minX + 9, boxRect.maxX - 11 - caretX)
      NSGraphicsContext.saveGraphicsState()
      NSBezierPath(rect: boxRect.insetBy(dx: 8, dy: 2)).addClip()
      queryAttr.draw(at: NSPoint(x: queryOrigin, y: boxRect.midY - qSize.height * 0.5))
      accentColor.setFill()
      NSRect(x: queryOrigin + caretX, y: boxRect.midY - 8, width: 1.5, height: 16).fill()
      NSGraphicsContext.restoreGraphicsState()

      // Search pill button
      let sRect = NSRect(x: boxRect.maxX + 6.0, y: 2.0, width: btnW, height: boxH)
      aiSearchBtnRect = sRect
      accentColor.setFill()
      NSBezierPath(roundedRect: sRect, xRadius: 8, yRadius: 8).fill()
      let sTitle = aiIsLoading ? "…" : "查找"
      let sAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
        .foregroundColor: NSColor.white
      ]
      let stSize = (sTitle as NSString).size(withAttributes: sAttrs)
      (sTitle as NSString).draw(at: NSPoint(x: sRect.midX - stSize.width * 0.5, y: sRect.midY - stSize.height * 0.5), withAttributes: sAttrs)

      // Settings subtle link
      let setRect = NSRect(x: sRect.maxX + 4.0, y: 2.0, width: setW, height: boxH)
      aiSettingsLinkRect = setRect
      NSColor(srgbRed: 150.0 / 255.0, green: 120.0 / 255.0, blue: 170.0 / 255.0, alpha: 0.10).setFill()
      NSBezierPath(roundedRect: setRect, xRadius: 8, yRadius: 8).fill()
      let setAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
        .foregroundColor: preeditColor.withAlphaComponent(0.85)
      ]
      let setSize = ("设置" as NSString).size(withAttributes: setAttrs)
      ("设置" as NSString).draw(at: NSPoint(x: setRect.midX - setSize.width * 0.5, y: setRect.midY - setSize.height * 0.5), withAttributes: setAttrs)

      // Sub-row: either active Chinese composing candidates OR status hint
      let subY: CGFloat = 33.0
      if !aiComposingCandidates.isEmpty {
        var cx: CGFloat = 4.0
        for (i, cand) in aiComposingCandidates.enumerated() {
          let label = "\(i + 1).\(cand)"
          let isHi = (i == aiComposingHighlighted)
          let cAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont(name: "PingFang SC", size: 12.5) ?? NSFont.systemFont(ofSize: 12.5),
            .foregroundColor: isHi ? accentColor : textColor.withAlphaComponent(0.85)
          ]
          let cSize = (label as NSString).size(withAttributes: cAttrs)
          if cx + cSize.width + 8 > bounds.width - 6 { break }
          let cRect = NSRect(x: cx, y: subY, width: cSize.width + 6, height: 20)
          aiComposingCandRects.append(cRect)
          (label as NSString).draw(at: NSPoint(x: cx + 2, y: subY + 1), withAttributes: cAttrs)
          cx += cSize.width + 10
        }
      } else {
        let stAttrs: [NSAttributedString.Key: Any] = [
          .font: NSFont.systemFont(ofSize: 11.0),
          .foregroundColor: preeditColor.withAlphaComponent(0.75)
        ]
        (aiStatusMessage as NSString).draw(at: NSPoint(x: 4, y: subY + 1), withAttributes: stAttrs)
      }
      cursorY = topContentOffset
    } else if !preedit.isEmpty {
      // Optional preedit header (only when inline_preedit is disabled)
      let preeditAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: preeditColor]
      (preedit as NSString).draw(at: NSPoint(x: 4, y: 1), withAttributes: preeditAttrs)
      cursorY = Self.preeditHeaderHeight
    }

    // 2. Optional filter chip bar (for 部首 / 笔画 / 拆字)
    chipRects.removeAll()
    if !filterChips.isEmpty {
      var chipX: CGFloat = 2.0
      let chipY = cursorY + 2.0
      let chipH: CGFloat = 20.0
      for (idx, title) in filterChips.enumerated() {
        let isSel = (idx == selectedChipIndex)
        let attrs: [NSAttributedString.Key: Any] = [
          .font: NSFont.systemFont(ofSize: 11.5, weight: isSel ? .semibold : .regular),
          .foregroundColor: isSel ? NSColor.white : preeditColor
        ]
        let tw = (title as NSString).size(withAttributes: attrs).width
        let cw = max(24.0, tw + 12.0)
        if chipX + cw > bounds.width - 8 { break }
        let rect = NSRect(x: chipX, y: chipY, width: cw, height: chipH)
        chipRects.append(rect)
        let pill = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        if isSel {
          accentColor.setFill()
        } else {
          accentColor.withAlphaComponent(0.09).setFill()
        }
        pill.fill()
        let ty = rect.midY - (title as NSString).size(withAttributes: attrs).height * 0.5
        (title as NSString).draw(at: NSPoint(x: rect.minX + (cw - tw) * 0.5, y: ty), withAttributes: attrs)
        chipX += cw + 4.0
      }
      cursorY += Self.filterChipBarHeight
    }

    let gridTop = topContentOffset
    let visRows = currentVisibleRows
    let activeRow = (highlightedCellIndex >= 0 && highlightedCellIndex < cells.count) ? cells[highlightedCellIndex].row : 0
    let endRow = min(rows.count, scrollTopRow + visRows)

    // 3. Draw 5 aligned rows with fixed left number gutter (numbers NEVER shift Chinese word alignment!)
    for r in scrollTopRow..<endRow {
      let visRow = r - scrollTopRow
      if visRow > 0 {
        let y = gridTop + CGFloat(visRow) * Self.rowHeight - 1.5
        let line = NSBezierPath()
        line.move(to: NSPoint(x: 2, y: y))
        line.line(to: NSPoint(x: bounds.width - 8, y: y))
        line.lineWidth = 0.5
        NSColor(srgbRed: 224.0 / 255.0, green: 215.0 / 255.0, blue: 232.0 / 255.0, alpha: 0.6).setStroke()
        line.stroke()
      }

      for cell in rows[r] {
        guard let slotRect = cellSlotRect(for: cell) else { continue }
        let cellIdx = cells.firstIndex(where: { $0.row == cell.row && $0.col == cell.col }) ?? -1
        let isSelected = (cellIdx == highlightedCellIndex)
        let isHovered = (cellIdx == hoveredCellIndex && !isSelected)
        let showRowBadge = (r == activeRow)

        let itemFont = isSelected
          ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
          : font
        let fgColor = isSelected ? NSColor.white : textColor
        let wordAttrs: [NSAttributedString.Key: Any] = [.font: itemFont, .foregroundColor: fgColor]
        let wordSize = (cell.item.text as NSString).size(withAttributes: wordAttrs)

        let subColor = isSelected ? NSColor.white.withAlphaComponent(0.85) : preeditColor.withAlphaComponent(0.75)
        let subAttrs: [NSAttributedString.Key: Any] = [.font: subFont, .foregroundColor: subColor]
        let subSize = cell.subtitle.isEmpty ? .zero : (cell.subtitle as NSString).size(withAttributes: subAttrs)

        // Fixed word X across ALL rows -> vertical columns stay 100% razor-aligned!
        let wordX = slotRect.minX + Self.badgeGutterWidth
        let contentW = Self.badgeGutterWidth + wordSize.width + (cell.subtitle.isEmpty ? 0 : subSize.width + 3.0) + 9.0
        let pillW = min(slotRect.width, max(44.0, contentW))
        let pillRect = NSRect(x: slotRect.minX, y: slotRect.minY, width: pillW, height: slotRect.height)

        if isSelected {
          let pill = NSBezierPath(roundedRect: pillRect, xRadius: 9, yRadius: 9)
          accentColor.setFill()
          pill.fill()
        } else if isHovered {
          let pill = NSBezierPath(roundedRect: pillRect, xRadius: 9, yRadius: 9)
          accentColor.withAlphaComponent(0.10).setFill()
          pill.fill()
        }

        if showRowBadge {
          let badgeStr = "\(cell.indexInRow + 1)"
          let badgeColor = isSelected ? NSColor.white.withAlphaComponent(0.92) : preeditColor.withAlphaComponent(0.72)
          let badgeAttrs: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: badgeColor]
          let bSize = (badgeStr as NSString).size(withAttributes: badgeAttrs)
          let bX = slotRect.minX + max(2.0, (Self.badgeGutterWidth - bSize.width) * 0.5)
          let bY = slotRect.midY - bSize.height * 0.5 + 0.5
          (badgeStr as NSString).draw(at: NSPoint(x: bX, y: bY), withAttributes: badgeAttrs)
        }

        let clipRect = NSRect(x: wordX, y: slotRect.minY, width: max(4, slotRect.maxX - wordX - 2), height: slotRect.height)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: clipRect).addClip()
        let wordY = slotRect.midY - wordSize.height * 0.5
        (cell.item.text as NSString).draw(at: NSPoint(x: wordX, y: wordY), withAttributes: wordAttrs)
        if !cell.subtitle.isEmpty {
          let subX = wordX + wordSize.width + 3.0
          let subY = slotRect.midY - subSize.height * 0.5 + 0.5
          (cell.subtitle as NSString).draw(at: NSPoint(x: subX, y: subY), withAttributes: subAttrs)
        }
        NSGraphicsContext.restoreGraphicsState()
      }
    }

    // 4. Auto-hiding overlay scrollbar thumb (hidden by default, fades in only while scrolling!)
    if rows.count > visRows && scrollbarAlpha > 0.01 {
      let trackTop = gridTop + 2
      let trackH = CGFloat(visRows) * Self.rowHeight - 6
      let thumbH = max(16, trackH * CGFloat(visRows) / CGFloat(rows.count))
      let maxScroll = max(1, rows.count - visRows)
      let progress = CGFloat(scrollTopRow) / CGFloat(maxScroll)
      let thumbY = trackTop + (trackH - thumbH) * progress
      let thumbRect = NSRect(x: bounds.width - 3.5, y: thumbY, width: 2.5, height: thumbH)
      accentColor.withAlphaComponent(0.38 * scrollbarAlpha).setFill()
      NSBezierPath(roundedRect: thumbRect, xRadius: 1.25, yRadius: 1.25).fill()
    }

    // 5. Bottom Segmented Bar: [ 词频 | 表情 | AI 找字 ]
    tabRects.removeAll()
    let barY = gridTop + CGFloat(visRows) * Self.rowHeight + 4.0
    let tabWidths: [CGFloat] = [68.0, 68.0, 76.0]
    let tabH: CGFloat = 23.0
    let allTabs = lookupWithoutCandidates ? [.aiLookup] : ExpandedCandidateTab.allCases
    let totalBarW = tabWidths.prefix(allTabs.count).reduce(0, +) + 6.0
    let barX = max(2.0, round((bounds.width - 8.0 - totalBarW) * 0.5))
    let barBgRect = NSRect(x: barX, y: barY, width: totalBarW, height: tabH + 3.0)
    let barBgPath = NSBezierPath(roundedRect: barBgRect, xRadius: 8, yRadius: 8)
    NSColor(srgbRed: 233.0 / 255.0, green: 226.0 / 255.0, blue: 240.0 / 255.0, alpha: 0.78).setFill()
    barBgPath.fill()

    var curTabX = barX + 3.0
    for (idx, tab) in allTabs.enumerated() {
      let tw = idx < tabWidths.count ? tabWidths[idx] : 72.0
      let rect = NSRect(x: curTabX, y: barY + 1.5, width: tw, height: tabH)
      curTabX += tw
      tabRects.append(rect)
      let isActive = (tab == activeTab)
      let isAI = (tab == .aiLookup)
      if isActive {
        let activePill = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 0.5), xRadius: 6.5, yRadius: 6.5)
        NSColor.white.setFill()
        activePill.fill()
        accentColor.withAlphaComponent(0.35).setStroke()
        activePill.lineWidth = 0.8
        activePill.stroke()
      } else if idx > 0 && ExpandedCandidateTab(rawValue: idx - 1) != activeTab {
        let sep = NSBezierPath()
        sep.move(to: NSPoint(x: rect.minX, y: rect.minY + 5))
        sep.line(to: NSPoint(x: rect.minX, y: rect.maxY - 5))
        sep.lineWidth = 0.6
        preeditColor.withAlphaComponent(0.22).setStroke()
        sep.stroke()
      }

      let tAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12.0, weight: (isActive || isAI) ? .semibold : .regular),
        .foregroundColor: (isActive || isAI) ? accentColor : textColor.withAlphaComponent(0.78)
      ]
      let tSize = (tab.title as NSString).size(withAttributes: tAttrs)
      let tx = rect.midX - tSize.width * 0.5
      let ty = rect.midY - tSize.height * 0.5
      (tab.title as NSString).draw(at: NSPoint(x: tx, y: ty), withAttributes: tAttrs)
    }
  }
}
