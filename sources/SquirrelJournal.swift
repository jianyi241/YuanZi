import AppKit
import SwiftUI
import SQLite3

struct WordPreference: Identifiable {
  let code: String
  let word: String
  let weight: Double
  var id: String { code + "/" + word }

  // Only ask the active Lua writer for the personal p/ namespace.
  static func snapshot(_ session: RimeSessionId, forgetting: WordPreference? = nil) -> ([WordPreference], String) {
    let api = rime_get_api_stdbool().pointee
    let unavailable = "个人偏好暂不可用，请确认已启用雾凇拼音并退出隐私模式。"
    guard session != 0, api.find_session(session), !api.get_option(session, "incognito") else { return ([], unavailable) }
    var buffer = [CChar](repeating: 0, count: 1024 * 1024)
    api.set_property(session, "ice_library", forgetting.map { "forget/" + $0.id } ?? "read")
    defer {
      api.set_property(session, "ice_library_result", "")
      api.set_property(session, "ice_library", "")
    }
    guard api.get_property(session, "ice_library_result", &buffer, buffer.count) else { return ([], unavailable) }
    let lines = String(cString: buffer).split(separator: "\n")
    guard lines.first == "ok" || lines.first == "partial" else { return ([], unavailable) }
    let items = lines.dropFirst().compactMap { row -> WordPreference? in
      let parts = row.split(separator: " ")
      guard parts.count == 3, let weight = Double(parts[2]) else { return nil }
      return WordPreference(code: String(parts[0]), word: String(parts[1]), weight: weight)
    }
    return (items, lines.first == "partial" ? "偏好过多，仅读取前 10,000 条。" : "")
  }
}

// No event log, document content, app identifiers or individual timestamps.
struct WordTotals {
  var counts: [String: Int] = [:]
  var daily: [Int: Int] = [:]
  var total: Int { daily.values.reduce(0,+) }
  var tones: [(String, [(String, Int)])] {
    let groups = [("喜悦", ["开心","快乐","高兴","惊喜","喜欢","幸福","期待","太棒了","哈哈"]),
                  ("感谢", ["感谢","谢谢","感恩","辛苦了","多谢"]),
                  ("压力", ["紧张","焦虑","压力","着急","烦躁","担心","崩溃"]),
                  ("疲惫", ["疲惫","好累","累了","困了","疲劳","心累","累死了"]),
                  ("低落", ["难过","失望","伤心","委屈","沮丧","郁闷"])]
    return groups.compactMap { name, words in
      let hits = words.compactMap { w in counts[w].map { (w,$0) } }
      return hits.isEmpty ? nil : (name, hits)
    }
  }
}

final class WordJournal {
  static let shared = WordJournal(directory: SquirrelApp.userDir)
  static var today: Int { Calendar.current.ordinality(of: .day, in: .era, for: Date())! }
  private let queue = DispatchQueue(label: "yuanzi.daily", qos: .utility)
  private let file: URL
  private let flag: URL
  private let disableFlag: URL
  private var lastCleanup = 0
  private var failed = false
  private(set) var enabled: Bool

  init(directory: URL) {
    file = directory.appendingPathComponent("word-days.sqlite3")
    flag = directory.appendingPathComponent(".record-word-days")
    disableFlag = directory.appendingPathComponent(".disable-word-days")
    // Default ON so daily usage curves accumulate automatically unless the user explicitly pauses it.
    if FileManager.default.fileExists(atPath: disableFlag.path) {
      enabled = false
    } else {
      enabled = true
    }
    if FileManager.default.fileExists(atPath: file.path) {
      queue.async { self.access(day: Self.today) { _ in true } }
    }
  }

  func toggle(_ on: Bool) throws {
    if on {
      try Data().write(to: flag, options: .atomic)
      if FileManager.default.fileExists(atPath: disableFlag.path) {
        try? FileManager.default.removeItem(at: disableFlag)
      }
    } else {
      try Data().write(to: disableFlag, options: .atomic)
      if FileManager.default.fileExists(atPath: flag.path) {
        try? FileManager.default.removeItem(at: flag)
      }
    }
    enabled = on
  }

  // Serial, short-lived connections. A locked/full disk cannot block typing.
  private func access(day: Int, body: (OpaquePointer) -> Bool) {
    var handle: OpaquePointer?
    defer { sqlite3_close(handle) }
    guard sqlite3_open(file.path, &handle) == SQLITE_OK, let db = handle else { failed = true; return }
    sqlite3_busy_timeout(db, 500)
    if day != lastCleanup {
      let sql = """
        PRAGMA secure_delete=ON;
        CREATE TABLE IF NOT EXISTS daily(day INTEGER, word TEXT, n INTEGER, PRIMARY KEY(day,word)) WITHOUT ROWID;
        DELETE FROM daily WHERE day < \(day - 89);
        """
      guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { failed = true; return }
      lastCleanup = day
    }
    if !body(db) { failed = true }
  }

  func record(_ word: String, privateMode: Bool, day: Int = WordJournal.today) {
    guard enabled, !privateMode, (1...12).contains(word.utf8.count / 3),
          word.unicodeScalars.allSatisfy({ (0x3400...0x9fff).contains($0.value) }) else { return }
    queue.async {
      self.access(day: day) { db in
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "INSERT INTO daily VALUES(?, ?, 1) ON CONFLICT(day,word) DO UPDATE SET n=n+1"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        sqlite3_bind_int64(statement, 1, Int64(day))
        return word.withCString { ptr in
          sqlite3_bind_text(statement, 2, ptr, -1, nil) == SQLITE_OK && sqlite3_step(statement) == SQLITE_DONE
        }
      }
    }
  }

  func read(_ days: Int, clear: Bool = false, callback: DispatchQueue = .main, reply: @escaping (WordTotals, Bool) -> Void) {
    queue.async {
      let day = Self.today
      var totals = WordTotals()
      if FileManager.default.fileExists(atPath: self.file.path) {
        self.access(day: day) { db in
          if clear { return sqlite3_exec(db, "PRAGMA secure_delete=ON; DELETE FROM daily;", nil, nil, nil) == SQLITE_OK }
          var statement: OpaquePointer?
          defer { sqlite3_finalize(statement) }
          let sql = "SELECT day,word,n FROM daily WHERE day BETWEEN \(day-days+1) AND \(day)"
          guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return false }
          while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return true }
            guard status == SQLITE_ROW, let word = sqlite3_column_text(statement, 1) else { return false }
            let n = Int(sqlite3_column_int64(statement, 2))
            totals.counts[String(cString: word), default: 0] += n
            totals.daily[Int(sqlite3_column_int64(statement, 0)), default: 0] += n
          }
        }
      }
      let result = (totals, self.failed)
      self.failed = false
      callback.async { reply(result.0, result.1) }
    }
  }

  func flush() { queue.sync {} }
}

private struct WordFlow: Layout {
  private func arrange(_ views: Subviews, _ width: CGFloat) -> ([CGPoint], CGFloat) {
    var points: [CGPoint] = []
    var x: CGFloat = 0, y: CGFloat = 0, height: CGFloat = 0
    for view in views {
      let size = view.sizeThatFits(.unspecified)
      if x > 0 && x + size.width > width { y += height + 10; x = 0; height = 0 }
      points.append(CGPoint(x: x, y: y))
      height = max(height, size.height)
      x += size.width + 22
    }
    return (points, y + height)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? 760
    return CGSize(width: width, height: arrange(subviews, width).1)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for (view, point) in zip(subviews, arrange(subviews, bounds.width).0) {
      view.place(at: CGPoint(x: point.x + bounds.minX, y: point.y + bounds.minY), proposal: .unspecified)
    }
  }
}

private struct WordPage: View {
  let session: RimeSessionId
  @State private var tab = 0
  @State private var days = 7
  @State private var query = ""
  @State private var personal: [WordPreference] = []
  @State private var totals = WordTotals()
  @State private var warning = ""
  @State private var recording = WordJournal.shared.enabled
  @State private var byCount = false
  @State private var pending: WordPreference?
  @State private var confirming = false
  private let accent = Color(red: 0.65, green: 0.24, blue: 0.39)

  private func reload(forget: WordPreference? = nil, clear: Bool = false) {
    let (entries, note) = WordPreference.snapshot(session, forgetting: forget)
    personal = entries.sorted { $0.weight == $1.weight ? $0.id < $1.id : $0.weight > $1.weight }
    warning = note
    WordJournal.shared.read(days, clear: clear) { data, failed in
      totals = data
      if failed { warning = "本机统计读写失败，数据可能不完整。" }
    }
  }

  private var cloud: some View {
    var scores = [String: Double]()
    if byCount { scores = totals.counts.mapValues(Double.init) }
    else { for item in personal { scores[item.word] = max(scores[item.word] ?? 0, item.weight) } }
    let items = scores.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(36)
    let high = items.first?.value ?? 1
    let low = items.last?.value ?? 0
    return VStack(alignment: .leading, spacing: 22) {
      HStack {
        Text(byCount ? "按所选时段的上屏次数排列" : "按每个词当前最高的个人权重排列").foregroundStyle(.secondary)
        Spacer()
        Picker("", selection: $byCount) {
          Text("个人权重").tag(false)
          Text("时段词频").tag(true)
        }.pickerStyle(.segmented).frame(width: 206)
      }
      if items.isEmpty {
        Text(byCount ? "这段时间还没有统计记录。开启下方的本机统计后，选词次数会从零开始累积。" : "试打几个常用词，再点刷新，就能看到你的词云。")
          .foregroundStyle(.secondary).padding(.vertical, 48)
      } else {
        WordFlow {
          ForEach(Array(items), id: \.key) { word, score in
            let ratio = high == low ? 0.45 : sqrt((score-low)/(high-low))
            let fontSize = min(18 + ratio * 39, 650 / Double(max(1,word.count)))
            Text(word)
              .font(.system(size: fontSize, weight: ratio > 0.7 ? .heavy : ratio > 0.35 ? .semibold : .regular))
              .foregroundColor(ratio > 0.72 ? accent : ratio > 0.35 ? Color.indigo : Color.primary.opacity(0.74))
              .help(byCount ? "\(Int(score)) 次" : String(format: "个人权重 %.2f", score))
              .onTapGesture { query = word; tab = 1 }
          }
        }
        Text("展示前 36 个词 · 悬停看数值，点击查词").font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  private var library: some View {
    let rows = personal.filter { query.isEmpty || $0.word.contains(query) || $0.code.contains(query.lowercased()) }
    return VStack(alignment: .leading, spacing: 12) {
      TextField("搜索汉字或拼音", text: $query).textFieldStyle(.roundedBorder)
      Text("个人偏好 · \(rows.count) 条　同一个词的不同拼音分别学习，次数按词合计。").foregroundStyle(.secondary)
      HStack {
        Text("字词").frame(width: 208, alignment: .leading)
        Text("输入码").frame(maxWidth: .infinity, alignment: .leading)
        Text("个人权重").frame(width: 72)
        Text("时段次数").frame(width: 72)
        Text("管理").frame(width: 68)
      }.font(.caption).foregroundStyle(.secondary)
      LazyVStack(spacing: 9) {
        ForEach(rows) { row in
          HStack {
            Text(row.word).font(.headline).frame(width: 208, alignment: .leading)
            Text(row.code).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            Text(String(format: "%.2f", row.weight)).frame(width: 72)
            Text(totals.counts[row.word].map(String.init) ?? "—").frame(width: 72)
            Button("忘记") { pending = row; confirming = true }.frame(width: 68)
          }.monospacedDigit()
          Divider()
        }
      }
      if rows.isEmpty { Text("没有符合条件的个人偏好。").foregroundStyle(.secondary) }
    }
  }

  private var review: some View {
    let maxCount = totals.daily.values.max() ?? 1
    let today = WordJournal.today
    return VStack(alignment: .leading, spacing: 16) {
      Text("每天上屏次数").font(.headline)
      HStack(alignment: .bottom, spacing: days > 30 ? 2 : 6) {
        ForEach(0..<days, id: \.self) { i in
          let back = days-1-i
          let n = totals.daily[today-back] ?? 0
          RoundedRectangle(cornerRadius: 3).fill(n == 0 ? Color.secondary.opacity(0.2) : accent.opacity(0.8))
            .frame(maxWidth: 80).frame(height: max(2, 92 * CGFloat(n) / CGFloat(maxCount)))
            .help((back == 0 ? "今天" : "\(back) 天前") + " · \(n) 次")
        }
      }.frame(maxWidth: .infinity, minHeight: 96, alignment: .bottomLeading)
      Text(days == 1 ? "今天" : "从 \(days - 1) 天前到今天，悬停看每日次数").font(.caption).foregroundStyle(.secondary)
      Divider()
      Text("情绪相关用词").font(.headline)
      if totals.tones.isEmpty { Text("这段时间暂未匹配到情绪词。").foregroundStyle(.secondary) }
      ForEach(totals.tones, id: \.0) { group in
        HStack {
          Text(group.0).bold().foregroundColor(accent).frame(width: 60, alignment: .leading)
          Text(group.1.map { "\($0.0) × \($0.1)" }.joined(separator: "　"))
        }
      }
      Text("按本机小词表匹配整次上屏的词。无法辨别否定、引用和语境，不据此判断你的心情或健康状态。")
        .foregroundStyle(.secondary).font(.caption)
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Text("我的用词").font(.largeTitle.bold())
        Spacer()
        Picker("", selection: $tab) {
          Text("词云").tag(0); Text("个人词库").tag(1); Text("近期回顾").tag(2)
        }.pickerStyle(.segmented).frame(width: 310)
        Button { reload() } label: { Image(systemName: "arrow.clockwise") }.help("刷新")
      }
      HStack {
        Text("\(totals.total) 次上屏　\(totals.counts.count) 个不同词　\(totals.daily.count) 天有记录").monospacedDigit()
        Spacer()
        Picker("", selection: Binding(get: { days }, set: { days = $0; reload() })) {
          Text("今天").tag(1)
          ForEach([7,30,90], id: \.self) { Text("近 \($0) 天").tag($0) }
        }.frame(width: 120)
      }.foregroundStyle(.secondary)
      if !warning.isEmpty { Text(warning).foregroundColor(.orange) }
      ScrollView {
        Group {
          if tab == 0 { cloud } else if tab == 1 { library } else { review }
        }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
      }.background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 15))
      HStack {
        Toggle("本机日统计", isOn: Binding(get: { recording }, set: { on in
          do { try WordJournal.shared.toggle(on); recording = on; reload() }
          catch { warning = "无法保存统计开关。" }
        })).toggleStyle(.switch)
        Text("仅汇总 1–12 字纯汉字词条，保留近 90 天。暂停后仍保留已有记录。")
          .font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button("清空统计") { pending = nil; confirming = true }
      }
    }.padding(24).frame(minWidth: 800, minHeight: 540).tint(accent)
    .onAppear { reload() }
    .alert(pending.map { "忘记「\($0.code) → \($0.word)」的个人权重？" } ?? "清空全部日期的统计记录？", isPresented: $confirming) {
      Button("取消", role: .cancel) {}
      Button("确认", role: .destructive) { reload(forget: pending, clear: pending == nil) }
    } message: {
      Text(pending == nil ? "不影响个人偏好和原生词库。此操作无法撤销。" : "仅移除这一条偏好，原生词库、上下文和日统计保留。")
    }
  }
}

@MainActor
final class WordWindow {
  static let shared = WordWindow()
  private var window: NSWindow?
  func show(_ session: RimeSessionId) {
    let win = window ?? NSWindow(contentRect: NSRect(x: 0,y: 0,width: 880,height: 640),
                                 styleMask: [.titled,.closable,.resizable], backing: .buffered, defer: false)
    win.isReleasedWhenClosed = false
    win.title = "原字 · 我的用词"
    win.contentView = NSHostingView(rootView: WordPage(session: session))
    if window == nil { win.center() }
    window = win
    NSApp.activate(ignoringOtherApps: true)
    win.makeKeyAndOrderFront(nil)
  }
}
