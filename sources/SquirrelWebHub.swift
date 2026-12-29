//
//  SquirrelWebHub.swift
//  Squirrel
//
//  Local loopback HTTP server (127.0.0.1) powering the browser-based «原字 · 控制中心»:
//  Word frequency & weight curves, live animated skin studio, virtual keyboard, and storage explorer.
//

import AppKit
import Foundation
import Network

final class SquirrelWebHub {
  static let shared = SquirrelWebHub()

  private var listener: NWListener?
  private let queue = DispatchQueue(label: "im.rime.squirrel.webhub", qos: .userInitiated)
  private let r2Queue = DispatchQueue(label: "im.rime.squirrel.r2sync", qos: .utility)
  private(set) var port: UInt16 = 0
  var activeSession: RimeSessionId = 0
  private var autoSyncTimer: DispatchSourceTimer?
  private static let preferredPort: UInt16 = 28460
  private static let autoSyncHoursKey = "YuanziAutoSyncHours"
  private static let lastSyncTimeKey = "YuanziLastSyncTime"
  private static let lastSyncStatusKey = "YuanziLastSyncStatus"

  private init() {}

  func startAutoSyncScheduler() {
    queue.async { [weak self] in
      self?.rescheduleAutoSyncLocked()
    }
  }

  private func rescheduleAutoSyncLocked() {
    autoSyncTimer?.cancel()
    autoSyncTimer = nil
    let hours = UserDefaults.standard.integer(forKey: Self.autoSyncHoursKey)
    guard hours > 0 else { return }
    let interval = TimeInterval(hours * 3600)
    let timer = DispatchSource.makeTimerSource(queue: queue)
    // Check 90s after launch (if overdue, sync right away), then every `interval`.
    timer.schedule(deadline: .now() + 90, repeating: interval)
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      let last = UserDefaults.standard.double(forKey: Self.lastSyncTimeKey)
      if Date().timeIntervalSince1970 - last >= interval * 0.9 {
        _ = self.performICloudSync()
        if R2Config.load().isConfigured {
          self.r2Queue.async { [weak self] in
            _ = self?.performR2Push()
          }
        }
      }
    }
    timer.resume()
    autoSyncTimer = timer
  }

  func openInBrowser(section: String = "words", session: RimeSessionId = 0) {
    if session != 0 {
      activeSession = session
    }
    ensureStarted { port in
      guard port > 0 else { return }
      let urlStr = "http://127.0.0.1:\(port)/#\(section)"
      if let url = URL(string: urlStr) {
        DispatchQueue.main.async {
          NSWorkspace.shared.open(url)
        }
      }
    }
  }

  private func ensureStarted(completion: @escaping (UInt16) -> Void) {
    queue.async { [weak self] in
      guard let self else { return }
      if let listener = self.listener, listener.state == .ready, self.port > 0 {
        completion(self.port)
        return
      }
      self.listener?.cancel()
      self.listener = nil
      self.port = 0

      self.startListenerLocked(port: NWEndpoint.Port(rawValue: Self.preferredPort)!, allowFallback: true, completion: completion)
    }
  }

  private func startListenerLocked(port targetPort: NWEndpoint.Port, allowFallback: Bool, completion: @escaping (UInt16) -> Void) {
    let params = NWParameters.tcp
    params.allowLocalEndpointReuse = true
    params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: targetPort)
    guard let newListener = try? NWListener(using: params) else {
      if allowFallback {
        startListenerLocked(port: .any, allowFallback: false, completion: completion)
      } else {
        completion(0)
      }
      return
    }

    var didComplete = false
    newListener.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      if case .ready = state {
        let boundPort = newListener.port?.rawValue ?? 0
        self.port = boundPort
        if !didComplete {
          didComplete = true
          completion(boundPort)
        }
      } else if case .failed = state {
        newListener.cancel()
        if !didComplete {
          if allowFallback {
            didComplete = true
            self.startListenerLocked(port: .any, allowFallback: false, completion: completion)
          } else {
            didComplete = true
            completion(0)
          }
        }
      }
    }
    newListener.newConnectionHandler = { [weak self] conn in
      self?.handleConnection(conn)
    }
    self.listener = newListener
    newListener.start(queue: self.queue)
  }

  private func handleConnection(_ conn: NWConnection) {
    conn.start(queue: queue)
    receiveRequest(conn, buffer: Data())
  }

  private func receiveRequest(_ conn: NWConnection, buffer: Data) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
      guard let self else { conn.cancel(); return }
      if error != nil { conn.cancel(); return }
      var acc = buffer
      if let data { acc.append(data) }

      if let headerEnd = acc.range(of: Data("\r\n\r\n".utf8)) {
        let headerData = acc[..<headerEnd.lowerBound]
        let headerStr = String(data: headerData, encoding: .utf8) ?? ""
        var contentLength = 0
        for line in headerStr.split(separator: "\r\n") {
          if line.lowercased().hasPrefix("content-length:") {
            contentLength = max(0, Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0)
          }
        }
        let bodyStart = headerEnd.upperBound
        if acc.count - bodyStart >= contentLength {
          let body = acc.subdata(in: bodyStart..<(bodyStart + contentLength))
          self.route(headerStr: headerStr, body: body, conn: conn)
          return
        }
      }
      if isComplete || acc.count > 25_000_000 {
        conn.cancel()
        return
      }
      self.receiveRequest(conn, buffer: acc)
    }
  }

  private func route(headerStr: String, body: Data, conn: NWConnection) {
    let firstLine = headerStr.split(separator: "\r\n").first.map(String.init) ?? ""
    let parts = firstLine.split(separator: " ")
    guard parts.count >= 2 else { sendResponse(conn, status: "400 Bad Request", type: "text/plain", body: Data()); return }
    let method = String(parts[0])
    let rawTarget = String(parts[1])
    let comps = URLComponents(string: "http://127.0.0.1" + rawTarget)
    let path = comps?.path ?? "/"
    let queryItems = comps?.queryItems ?? []

    if method == "OPTIONS" {
      sendResponse(conn, status: "204 No Content", type: "text/plain", body: Data())
      return
    }

    if method == "GET" && (path == "/" || path == "/index.html") {
      serveIndex(conn)
      return
    }

    if method == "GET" && path == "/api/words" {
      let days = max(7, min(90, Int(queryItems.first(where: { $0.name == "days" })?.value ?? "30") ?? 30))
      serveWords(days: days, conn: conn)
      return
    }

    if method == "POST" && path == "/api/words/toggle" {
      let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      let enabled = (obj["enabled"] as? Bool) ?? true
      DispatchQueue.main.async {
        try? WordJournal.shared.toggle(enabled)
        self.sendJSON(conn, ["ok": true, "recordingEnabled": WordJournal.shared.enabled])
      }
      return
    }

    if method == "POST" && path == "/api/words/forget" {
      let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      let code = (obj["code"] as? String) ?? ""
      let word = (obj["word"] as? String) ?? ""
      guard !code.isEmpty, !word.isEmpty else {
        sendJSON(conn, ["ok": false, "error": "missing code or word"])
        return
      }
      DispatchQueue.main.async {
        let (session, ephemeral) = self.obtainValidRimeSession()
        defer { if ephemeral && session != 0 { _ = rime_get_api_stdbool().pointee.destroy_session(session) } }
        _ = WordPreference.snapshot(session, forgetting: WordPreference(code: code, word: word, weight: 0))
        self.sendJSON(conn, ["ok": true])
      }
      return
    }

    if method == "POST" && path == "/api/words/clear" {
      WordJournal.shared.read(90, clear: true, callback: queue) { _, _ in
        self.sendJSON(conn, ["ok": true])
      }
      return
    }

    if method == "GET" && path == "/api/skins" {
      serveSkins(conn)
      return
    }

    if method == "GET" && path.hasPrefix("/api/skin/poster/") {
      let id = String(path.dropFirst("/api/skin/poster/".count)).removingPercentEncoding ?? ""
      serveSkinBinary(id: id, posterOnly: true, conn: conn)
      return
    }

    if method == "GET" && path.hasPrefix("/api/skin/atlas/") {
      let id = String(path.dropFirst("/api/skin/atlas/".count)).removingPercentEncoding ?? ""
      serveSkinBinary(id: id, posterOnly: false, conn: conn)
      return
    }

    if method == "GET" && path.hasPrefix("/api/skin/layout/") {
      let id = String(path.dropFirst("/api/skin/layout/".count)).removingPercentEncoding ?? ""
      serveSkinLayout(id: id, conn: conn)
      return
    }

    if method == "GET" && path.hasPrefix("/api/skin/asset/") {
      let rest = String(path.dropFirst("/api/skin/asset/".count))
      if let slash = rest.firstIndex(of: "/") {
        let id = String(rest[..<slash]).removingPercentEncoding ?? ""
        let file = String(rest[rest.index(after: slash)...]).removingPercentEncoding ?? ""
        serveSkinOverlayAsset(id: id, filename: file, conn: conn)
        return
      }
    }

    if method == "POST" && path == "/api/skin/select" {
      let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      let id = (obj["id"] as? String) ?? ""
      DispatchQueue.main.async {
        #if SQUIRREL_SANDBOX
        SquirrelSkinManager.shared.selectSkin(id: id)
        #else
        NSApp.squirrelAppDelegate.selectSkin(id: id)
        #endif
        self.sendJSON(conn, ["ok": true, "selectedSkinID": SquirrelSkinManager.shared.selectedSkinID ?? id])
      }
      return
    }

    if method == "POST" && path == "/api/skin/random" {
      DispatchQueue.main.async {
        #if SQUIRREL_SANDBOX
        SquirrelSkinManager.shared.pickRandomSkin(userDir: SquirrelApp.userDir, sharedSupportURL: Bundle.main.sharedSupportURL)
        #else
        NSApp.squirrelAppDelegate.randomizeSkin()
        #endif
        self.sendJSON(conn, ["ok": true, "selectedSkinID": SquirrelSkinManager.shared.selectedSkinID ?? ""])
      }
      return
    }

    if method == "POST" && path == "/api/skin/options" {
      let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      DispatchQueue.main.async {
        if let rand = obj["randomSkinEnabled"] as? Bool {
          SquirrelSkinManager.shared.randomSkinEnabled = rand
        }
        if let mood = obj["interactiveMoodEnabled"] as? Bool {
          SquirrelSkinManager.shared.interactiveMoodEnabled = mood
        }
        UserDefaults.standard.synchronize()
        self.sendJSON(conn, [
          "ok": true,
          "randomSkinEnabled": SquirrelSkinManager.shared.randomSkinEnabled,
          "interactiveMoodEnabled": SquirrelSkinManager.shared.interactiveMoodEnabled
        ])
      }
      return
    }

    if method == "POST" && path == "/api/skin/import" {
      handleSkinImport(body: body, conn: conn)
      return
    }

    if method == "GET" && path == "/api/storage" {
      serveStorage(conn)
      return
    }

    if method == "GET" && path == "/api/phrases" {
      servePhrases(conn)
      return
    }

    if method == "POST" && path == "/api/phrases/save" {
      savePhrases(body: body, conn: conn)
      return
    }

    if method == "GET" && path == "/api/dicts" {
      serveDictList(conn)
      return
    }

    if method == "GET" && path == "/api/dict/search" {
      let file = queryItems.first(where: { $0.name == "file" })?.value ?? "8105.dict.yaml"
      let q = (queryItems.first(where: { $0.name == "q" })?.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let page = max(1, Int(queryItems.first(where: { $0.name == "page" })?.value ?? "1") ?? 1)
      let limit = max(20, min(200, Int(queryItems.first(where: { $0.name == "limit" })?.value ?? "80") ?? 80))
      serveDictSearch(file: file, query: q, page: page, limit: limit, conn: conn)
      return
    }

    if method == "GET" && path == "/api/config" {
      let name = queryItems.first(where: { $0.name == "name" })?.value ?? "squirrel.custom.yaml"
      serveConfig(name: name, conn: conn)
      return
    }

    if method == "POST" && path == "/api/config/save" {
      saveConfig(body: body, conn: conn)
      return
    }

    if method == "GET" && path == "/api/prefs" {
      servePrefs(conn)
      return
    }

    if method == "POST" && path == "/api/prefs/save" {
      savePrefs(body: body, conn: conn)
      return
    }

    if method == "POST" && path == "/api/action/deploy" {
      DispatchQueue.main.async {
        #if !SQUIRREL_SANDBOX
        NSApp.squirrelAppDelegate.deploy()
        #endif
        self.sendJSON(conn, ["ok": true])
      }
      return
    }

    if method == "POST" && path == "/api/action/logs" {
      DispatchQueue.main.async {
        #if !SQUIRREL_SANDBOX
        NSApp.squirrelAppDelegate.openLogFolder()
        #endif
        self.sendJSON(conn, ["ok": true])
      }
      return
    }

    if method == "POST" && path == "/api/action/repair-input-source" {
      DispatchQueue.main.async {
        let health = InputSourceMonitor.repairIfPersisted(force: true)
        self.sendJSON(conn, ["ok": true, "sourceHealth": health.rawValue])
      }
      return
    }

    if method == "GET" && path == "/api/diagnostics" {
      serveDiagnostics(conn)
      return
    }

    if method == "GET" && path == "/api/rime/query" {
      let code = (queryItems.first(where: { $0.name == "code" })?.value ?? "")
        .lowercased()
        .filter { $0 >= "a" && $0 <= "z" }
      serveRimeQuery(code: String(code.prefix(32)), conn: conn)
      return
    }

    if method == "GET" && path == "/api/sync/status" {
      serveSyncStatus(conn)
      return
    }

    if method == "POST" && path == "/api/sync/config" {
      let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      let hours = max(0, min(168, (obj["autoSyncHours"] as? Int) ?? 0))
      UserDefaults.standard.set(hours, forKey: Self.autoSyncHoursKey)
      UserDefaults.standard.synchronize()
      rescheduleAutoSyncLocked()
      serveSyncStatus(conn)
      return
    }

    if method == "POST" && path == "/api/sync/now" {
      let result = performICloudSync()
      sendJSON(conn, result)
      return
    }

    if method == "POST" && path == "/api/sync/restore-icloud" {
      let result = restoreFromICloud()
      sendJSON(conn, result)
      return
    }

    if method == "GET" && path == "/api/backup/export" {
      serveBackupExport(conn)
      return
    }

    if method == "POST" && path == "/api/backup/import" {
      handleBackupImport(body: body, conn: conn)
      return
    }

    if method == "GET" && path == "/api/r2/config" {
      serveR2Config(conn)
      return
    }

    if method == "POST" && path == "/api/r2/config" {
      saveR2Config(body: body, conn: conn)
      return
    }

    if method == "POST" && path == "/api/r2/test" {
      r2Queue.async { [weak self] in
        self?.serveR2Test(conn)
      }
      return
    }

    if method == "POST" && path == "/api/r2/push" {
      r2Queue.async { [weak self] in
        guard let self else { return }
        self.sendJSON(conn, self.performR2Push())
      }
      return
    }

    if method == "POST" && path == "/api/r2/pull" {
      r2Queue.async { [weak self] in
        guard let self else { return }
        self.sendJSON(conn, self.performR2Pull())
      }
      return
    }

    if method == "POST" && path == "/api/reveal" {
      let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      let rawPath = (obj["path"] as? String) ?? ""
      let url = URL(fileURLWithPath: rawPath).standardizedFileURL
      let allowedRoots: [String] = [
        SquirrelApp.userDir.standardizedFileURL.path,
        Bundle.main.sharedSupportURL?.standardizedFileURL.path ?? ""
      ].filter { !$0.isEmpty }
      let allowed = allowedRoots.contains { url.path == $0 || url.path.hasPrefix($0 + "/") }
      guard allowed else {
        sendJSON(conn, ["ok": false, "error": "path not allowed"])
        return
      }
      DispatchQueue.main.async {
        if FileManager.default.fileExists(atPath: url.path) {
          NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
          NSWorkspace.shared.activateFileViewerSelecting([url.deletingLastPathComponent()])
        }
        self.sendJSON(conn, ["ok": true])
      }
      return
    }

    if method == "POST" && path == "/api/clipboard" {
      let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      let text = (obj["text"] as? String) ?? ""
      DispatchQueue.main.async {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        self.sendJSON(conn, ["ok": true])
      }
      return
    }

    sendResponse(conn, status: "404 Not Found", type: "text/plain; charset=utf-8", body: Data("Not Found".utf8))
  }

  private func serveIndex(_ conn: NWConnection) {
    let candidates: [URL?] = [
      SquirrelApp.userDir.appendingPathComponent("web_hub.html"),
      Bundle.main.url(forResource: "web_hub", withExtension: "html"),
      Bundle.main.sharedSupportURL?.appendingPathComponent("web_hub.html")
    ]
    for case let url? in candidates {
      if let data = try? Data(contentsOf: url) {
        sendResponse(conn, status: "200 OK", type: "text/html; charset=utf-8", body: data, cacheControl: "no-store")
        return
      }
    }
    sendResponse(conn, status: "500 Internal Server Error", type: "text/plain; charset=utf-8", body: Data("web_hub.html missing".utf8))
  }

  private func obtainValidRimeSession() -> (session: RimeSessionId, ephemeral: Bool) {
    let api = rime_get_api_stdbool().pointee
    if activeSession != 0 && api.find_session(activeSession) {
      return (activeSession, false)
    }
    let created = api.create_session()
    return (created, created != 0)
  }

  private func serveWords(days: Int, conn: NWConnection) {
    DispatchQueue.main.async {
      let (session, ephemeral) = self.obtainValidRimeSession()
      let (entries, note) = WordPreference.snapshot(session)
      if ephemeral && session != 0 {
        _ = rime_get_api_stdbool().pointee.destroy_session(session)
      }
      let sortedWeights = entries.sorted { $0.weight == $1.weight ? $0.id < $1.id : $0.weight > $1.weight }
      let recording = WordJournal.shared.enabled

      WordJournal.shared.read(days, clear: false, callback: self.queue) { totals, failed in
        let today = WordJournal.today
        let cal = Calendar.current
        let now = Date()
        let fmtShort = DateFormatter()
        fmtShort.dateFormat = "MM-dd"
        let fmtFull = DateFormatter()
        fmtFull.dateFormat = "yyyy-MM-dd"

        var dailySeries: [[String: Any]] = []
        for offset in stride(from: -(days - 1), through: 0, by: 1) {
          let ordinal = today + offset
          let date = cal.date(byAdding: .day, value: offset, to: now) ?? now
          dailySeries.append([
            "label": fmtShort.string(from: date),
            "date": fmtFull.string(from: date),
            "count": totals.daily[ordinal] ?? 0
          ])
        }

        let topCounts = totals.counts
          .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
          .prefix(150)
          .map { ["word": $0.key, "count": $0.value] }

        // Weight distribution buckets for curve visualization
        let bucketDefs: [(String, Double, Double)] = [
          ("0–1", 0, 1), ("1–2", 1, 2), ("2–4", 2, 4),
          ("4–6", 4, 6), ("6–9", 6, 9), ("9–12+", 9, 999)
        ]
        var buckets: [[String: Any]] = []
        for (label, lo, hi) in bucketDefs {
          let cnt = sortedWeights.filter { $0.weight >= lo && $0.weight < hi }.count
          buckets.append(["label": label, "count": cnt])
        }

        let topWeights: [[String: Any]] = sortedWeights.prefix(300).map {
          ["code": $0.code, "word": $0.word, "weight": round($0.weight * 1000) / 1000.0]
        }

        let tones: [[String: Any]] = totals.tones.map { group in
          [
            "name": group.0,
            "items": group.1.map { ["word": $0.0, "count": $0.1] }
          ]
        }

        var warning = note
        if failed {
          warning = warning.isEmpty ? "本机日统计读写失败。" : warning + " 本机日统计读写失败。"
        }

        self.sendJSON(conn, [
          "days": days,
          "recordingEnabled": recording,
          "totalCommits": totals.total,
          "uniqueWords": totals.counts.count,
          "activeDays": totals.daily.values.filter { $0 > 0 }.count,
          "totalWeightsCount": sortedWeights.count,
          "daily": dailySeries,
          "topCounts": topCounts,
          "weights": topWeights,
          "weightBuckets": buckets,
          "tones": tones,
          "warning": warning
        ])
      }
    }
  }

  private func seriesTitle(_ prefix: String) -> String {
    switch prefix {
    case "citlali": return "茜特菈莉"
    case "columbina": return "哥伦比娅"
    case "firefly": return "流萤"
    case "qingxiao": return "清宵"
    case "furina": return "芙宁娜"
    default: return "自定义皮肤"
    }
  }

  private func handleSkinImport(body: Data, conn: NWConnection) {
    guard !body.isEmpty else {
      sendJSON(conn, ["ok": false, "error": "上传的皮肤包为空"])
      return
    }
    let fm = FileManager.default
    let zipURL = fm.temporaryDirectory.appendingPathComponent("yuanzi-skin-\(UUID().uuidString).zip")
    let outDir = fm.temporaryDirectory.appendingPathComponent("yuanzi-skin-out-\(UUID().uuidString)", isDirectory: true)
    defer {
      try? fm.removeItem(at: zipURL)
      try? fm.removeItem(at: outDir)
    }
    do {
      try body.write(to: zipURL)
      try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
      proc.arguments = ["-x", "-k", zipURL.path, outDir.path]
      try proc.run()
      proc.waitUntilExit()
      guard proc.terminationStatus == 0 else {
        sendJSON(conn, ["ok": false, "error": "皮肤包解压失败，请确认是有效的 .yzskin 或 .zip 文件"])
        return
      }

      // Locate skin.json either at root or inside a single subdirectory
      var skinRoot: URL?
      if fm.fileExists(atPath: outDir.appendingPathComponent("skin.json").path) {
        skinRoot = outDir
      } else if let children = try? fm.contentsOfDirectory(at: outDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
        for child in children where child.lastPathComponent != "__MACOSX" {
          if fm.fileExists(atPath: child.appendingPathComponent("skin.json").path) {
            skinRoot = child
            break
          }
        }
      }

      guard let srcRoot = skinRoot,
            let manifestData = try? Data(contentsOf: srcRoot.appendingPathComponent("skin.json")),
            let manifest = try? JSONDecoder().decode(SkinManifest.self, from: manifestData) else {
        sendJSON(conn, ["ok": false, "error": "皮肤包内未找到合法的 skin.json 规范文件"])
        return
      }

      let rawID = (srcRoot == outDir ? "custom_\(Int(Date().timeIntervalSince1970))" : srcRoot.lastPathComponent)
      let safeID = String(rawID.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }.prefix(48))
      let finalID = safeID.isEmpty ? "custom_\(Int(Date().timeIntervalSince1970))" : safeID

      let skinsRoot = SquirrelApp.userDir.appendingPathComponent("skins", isDirectory: true)
      try fm.createDirectory(at: skinsRoot, withIntermediateDirectories: true)
      let dstDir = skinsRoot.appendingPathComponent(finalID, isDirectory: true)
      if fm.fileExists(atPath: dstDir.path) {
        try fm.removeItem(at: dstDir)
      }
      try fm.copyItem(at: srcRoot, to: dstDir)

      DispatchQueue.main.async {
        SquirrelSkinManager.shared.clearCache()
        #if SQUIRREL_SANDBOX
        SquirrelSkinManager.shared.selectSkin(id: finalID)
        #else
        NSApp.squirrelAppDelegate.selectSkin(id: finalID)
        #endif
        self.sendJSON(conn, ["ok": true, "id": finalID, "name": manifest.name])
      }
    } catch {
      sendJSON(conn, ["ok": false, "error": error.localizedDescription])
    }
  }

  private func seriesAccent(_ prefix: String) -> String {
    switch prefix {
    case "citlali": return "#5B4A8E"
    case "firefly": return "#386E5E"
    case "qingxiao": return "#214570"
    case "furina": return "#334282"
    default: return "#654569"
    }
  }

  private func actorYzaURL(in dir: URL) -> URL? {
    guard let skin = SquirrelSkin(directoryURL: dir),
          let spec = skin.scheme(linear: true) else { return nil }
    let img = spec.overlays.first(where: { $0.image.contains("actor") || $0.image.contains("character") })?.image
      ?? spec.backgroundImage
    let url = dir.appendingPathComponent(img)
    let stem = url.deletingPathExtension().path + "@2x"
    let yza = URL(fileURLWithPath: stem + ".yza")
    if FileManager.default.fileExists(atPath: yza.path) { return yza }
    return nil
  }

  private func readYzaMeta(_ url: URL) -> (w: Int, h: Int, cols: Int, rows: Int, count: Int, delayMs: Int)? {
    guard let fh = try? FileHandle(forReadingFrom: url),
          let header = try? fh.read(upToCount: 28),
          header.count == 28 else { return nil }
    try? fh.close()
    var w = 0, h = 0, cols = 0, count = 0, delayMs = 42
    let ok = header.withUnsafeBytes { raw -> Bool in
      func u32(_ off: Int) -> Int {
        Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: off, as: UInt32.self)))
      }
      guard u32(0) == Int(SkinFrames.atlasMagic) else { return false }
      w = u32(4); h = u32(8); cols = u32(12); count = u32(16); delayMs = u32(20)
      return true
    }
    guard ok, cols >= 1, count >= 1 else { return nil }
    let rows = max(1, (count + cols - 1) / cols)
    return (w, h, cols, rows, count, max(16, delayMs))
  }

  private func serveSkins(_ conn: NWConnection) {
    let skins = SquirrelSkinManager.shared.availableSkins(
      userDir: SquirrelApp.userDir,
      sharedSupportURL: Bundle.main.sharedSupportURL
    )
    let selectedID = SquirrelSkinManager.shared.selectedSkinID ?? skins.first?.id ?? ""
    let randomEnabled = SquirrelSkinManager.shared.randomSkinEnabled
    let moodEnabled = SquirrelSkinManager.shared.interactiveMoodEnabled

    var list: [[String: Any]] = []
    for skin in skins {
      let prefix = String(skin.id.prefix { $0 != "_" })
      let title = seriesTitle(prefix)
      let shortName = skin.name.hasPrefix(title + " · ") ? String(skin.name.dropFirst((title + " · ").count)) : skin.name
      var item: [String: Any] = [
        "id": skin.id,
        "name": skin.name,
        "shortName": shortName,
        "series": prefix,
        "seriesTitle": title,
        "accent": seriesAccent(prefix)
      ]
      if let yza = actorYzaURL(in: skin.directoryURL), let meta = readYzaMeta(yza) {
        item["frameW"] = meta.w
        item["frameH"] = meta.h
        item["cols"] = meta.cols
        item["rows"] = meta.rows
        item["count"] = meta.count
        item["delayMs"] = meta.delayMs
      }
      list.append(item)
    }

    sendJSON(conn, [
      "selectedSkinID": selectedID,
      "randomSkinEnabled": randomEnabled,
      "interactiveMoodEnabled": moodEnabled,
      "skins": list
    ])
  }

  private func serveSkinBinary(id: String, posterOnly: Bool, conn: NWConnection) {
    let skins = SquirrelSkinManager.shared.availableSkins(
      userDir: SquirrelApp.userDir,
      sharedSupportURL: Bundle.main.sharedSupportURL
    )
    guard let skin = skins.first(where: { $0.id == id }) else {
      sendResponse(conn, status: "404 Not Found", type: "text/plain", body: Data())
      return
    }
    if let loaded = SquirrelSkin(directoryURL: skin.directoryURL),
       let posterFile = loaded.manifest.liveActor?.poster,
       let pngData = try? Data(contentsOf: skin.directoryURL.appendingPathComponent(posterFile)) {
      sendResponse(conn, status: "200 OK", type: "image/png", body: pngData, cacheControl: "public, max-age=3600")
      return
    }
    guard let yza = actorYzaURL(in: skin.directoryURL),
          let bytes = try? Data(contentsOf: yza, options: .mappedIfSafe),
          bytes.count >= 28 else {
      sendResponse(conn, status: "404 Not Found", type: "text/plain", body: Data())
      return
    }
    let posterLen: Int = bytes.withUnsafeBytes { raw in
      Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 24, as: UInt32.self)))
    }
    guard posterLen > 0, 28 + posterLen <= bytes.count else {
      sendResponse(conn, status: "404 Not Found", type: "text/plain", body: Data())
      return
    }
    let payload = posterOnly
      ? bytes.subdata(in: 28..<(28 + posterLen))
      : bytes.subdata(in: (28 + posterLen)..<bytes.count)
    sendResponse(conn, status: "200 OK", type: "image/webp", body: payload, cacheControl: "public, max-age=3600")
  }

  private func serveSkinLayout(id: String, conn: NWConnection) {
    let skins = SquirrelSkinManager.shared.availableSkins(
      userDir: SquirrelApp.userDir,
      sharedSupportURL: Bundle.main.sharedSupportURL
    )
    guard let desc = skins.first(where: { $0.id == id }),
          let skin = SquirrelSkin(directoryURL: desc.directoryURL),
          var layout = skin.webPreviewLayout() else {
      sendJSON(conn, ["ok": false])
      return
    }
    let prefix = String(desc.id.prefix { $0 != "_" })
    layout["ok"] = true
    layout["id"] = desc.id
    layout["name"] = desc.name
    layout["accent"] = seriesAccent(prefix)
    sendJSON(conn, layout)
  }

  private func serveSkinOverlayAsset(id: String, filename: String, conn: NWConnection) {
    let safeFile = URL(fileURLWithPath: filename).lastPathComponent
    let skins = SquirrelSkinManager.shared.availableSkins(
      userDir: SquirrelApp.userDir,
      sharedSupportURL: Bundle.main.sharedSupportURL
    )
    guard let desc = skins.first(where: { $0.id == id }) else {
      sendResponse(conn, status: "404 Not Found", type: "text/plain", body: Data())
      return
    }
    let nsName = safeFile as NSString
    let ext = nsName.pathExtension
    let stem = nsName.deletingPathExtension
    let retinaName = ext.isEmpty ? "\(stem)@2x" : "\(stem)@2x.\(ext)"
    let yzaURL = desc.directoryURL.appendingPathComponent(retinaName).deletingPathExtension().appendingPathExtension("yza")
    if FileManager.default.fileExists(atPath: yzaURL.path),
       let bytes = try? Data(contentsOf: yzaURL, options: .mappedIfSafe),
       bytes.count >= 28 {
      let posterLen: Int = bytes.withUnsafeBytes { raw in
        Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 24, as: UInt32.self)))
      }
      if posterLen >= 0 && 28 + posterLen < bytes.count {
        let payload = bytes.subdata(in: (28 + posterLen)..<bytes.count)
        sendResponse(conn, status: "200 OK", type: "image/webp", body: payload, cacheControl: "public, max-age=3600")
        return
      }
    }
    for candidate in [desc.directoryURL.appendingPathComponent(retinaName), desc.directoryURL.appendingPathComponent(safeFile)] {
      if let data = try? Data(contentsOf: candidate) {
        sendResponse(conn, status: "200 OK", type: "image/png", body: data, cacheControl: "public, max-age=3600")
        return
      }
    }
    sendResponse(conn, status: "404 Not Found", type: "text/plain", body: Data())
  }

  private func directorySizeAndFiles(_ url: URL) -> (bytes: Int64, files: Int) {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return (0, 0) }
    if !isDir.boolValue {
      let sz = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
      return (sz, 1)
    }
    var total: Int64 = 0
    var count = 0
    if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) {
      for case let fileURL as URL in enumerator {
        if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
           vals.isRegularFile == true && vals.isSymbolicLink != true {
          total += Int64(vals.fileSize ?? 0)
          count += 1
        }
      }
    }
    return (total, count)
  }

  private func formatBytes(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter.string(fromByteCount: bytes)
  }

  private func serveStorage(_ conn: NWConnection) {
    let userDir = SquirrelApp.userDir
    let sharedDir = Bundle.main.sharedSupportURL ?? URL(fileURLWithPath: "/Library/Input Methods/Squirrel.app/Contents/SharedSupport")

    let defs: [(category: String, title: String, desc: String, url: URL)] = [
      ("用户词库与偏好", "个人权重与联想库", "记录你常用拼音对应的选词权重、上下文联想与整句回忆（LevelDB）。", userDir.appendingPathComponent("ice_preferences.userdb")),
      ("用户词库与偏好", "雾凇拼音用户词库", "Rime 引擎动态学习的个人词频与自造词库。", userDir.appendingPathComponent("rime_ice.userdb")),
      ("用户词库与偏好", "自定义短语表", "手写固定短语与快捷词条（支持直接文本编辑）。", userDir.appendingPathComponent("custom_phrase.txt")),
      ("用户词库与偏好", "本机词频日统计库", "近 90 天每日上屏字数与词频统计数据库（SQLite）。", userDir.appendingPathComponent("word-days.sqlite3")),
      ("基础字库与模型", "雾凇基础字库与词库", "8105 常用字表、基础词库、联想词库与扩展词典（cn_dicts）。", sharedDir.appendingPathComponent("cn_dicts")),
      ("基础字库与模型", "八股文整句语言模型", "39 MB 中文 N-gram 语言模型，决定整句流畅度与常用词排序。", sharedDir.appendingPathComponent("zh-hans-t-essay-bgw.gram")),
      ("外观与配置", "动态皮肤资源目录", "全部 70 套角色皮肤（含 2 套茜特菈莉实时骨骼互动版 + 68 套 YZA1 雪碧图）。", sharedDir.appendingPathComponent("skins")),
      ("外观与配置", "用户配置根目录", "squirrel.custom.yaml、default.custom.yaml 等个人配置与同步目录。", userDir),
      ("外观与配置", "Rime 编译缓存目录", "部署后生成的二进制词典索引（prism / table / reverse）。", userDir.appendingPathComponent("build"))
    ]

    let fm = FileManager.default
    var items: [[String: Any]] = []
    for def in defs {
      let exists = fm.fileExists(atPath: def.url.path)
      let stats = exists ? directorySizeAndFiles(def.url) : (bytes: Int64(0), files: 0)
      items.append([
        "category": def.category,
        "title": def.title,
        "desc": def.desc,
        "path": def.url.path,
        "exists": exists,
        "sizeBytes": stats.bytes,
        "sizeText": exists ? formatBytes(stats.bytes) : "尚未生成",
        "fileCount": stats.files
      ])
    }

    sendJSON(conn, ["items": items])
  }

  private func servePhrases(_ conn: NWConnection) {
    let url = SquirrelApp.userDir.appendingPathComponent("custom_phrase.txt")
    let raw = (try? String(contentsOf: url, encoding: .utf8)) ?? "# Rime table - 自定义短语词库\n# 格式：字词<Tab>拼音<Tab>权重\n"
    var entries: [[String: Any]] = []
    for line in raw.components(separatedBy: .newlines) {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
      let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
      guard parts.count >= 2 else { continue }
      let word = parts[0]
      let code = parts[1]
      let weight = parts.count >= 3 ? parts[2] : "100"
      entries.append(["word": word, "code": code, "weight": weight])
    }
    sendJSON(conn, ["path": url.path, "raw": raw, "entries": entries])
  }

  private func savePhrases(body: Data, conn: NWConnection) {
    let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let shouldDeploy = (obj["deploy"] as? Bool) ?? false
    let url = SquirrelApp.userDir.appendingPathComponent("custom_phrase.txt")

    let content: String
    if let raw = obj["raw"] as? String {
      content = raw
    } else if let entries = obj["entries"] as? [[String: Any]] {
      var lines = ["# Rime table - 原字自定义短语词库", "# 格式：字词<Tab>拼音<Tab>权重"]
      for item in entries {
        let word = ((item["word"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let code = ((item["code"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let weight = ((item["weight"] as? String) ?? "100").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, !code.isEmpty else { continue }
        lines.append("\(word)\t\(code)\t\(weight.isEmpty ? "100" : weight)")
      }
      content = lines.joined(separator: "\n") + "\n"
    } else {
      sendJSON(conn, ["ok": false, "error": "invalid payload"])
      return
    }

    do {
      try content.write(to: url, atomically: true, encoding: .utf8)
      if shouldDeploy {
        DispatchQueue.main.async {
          #if !SQUIRREL_SANDBOX
          NSApp.squirrelAppDelegate.deploy()
          #endif
        }
      }
      sendJSON(conn, ["ok": true, "deployed": shouldDeploy])
    } catch {
      sendJSON(conn, ["ok": false, "error": error.localizedDescription])
    }
  }

  private func dictTitle(_ filename: String) -> String {
    switch filename {
    case "8105.dict.yaml": return "8105 通用规范汉字表"
    case "base.dict.yaml": return "雾凇基础词库 (base)"
    case "ext.dict.yaml": return "雾凇扩展词库 (ext)"
    case "others.dict.yaml": return "其他补充词库 (others)"
    default: return filename
    }
  }

  private func serveDictList(_ conn: NWConnection) {
    let sharedDir = Bundle.main.sharedSupportURL ?? URL(fileURLWithPath: "/Library/Input Methods/Squirrel.app/Contents/SharedSupport")
    let dictsDir = sharedDir.appendingPathComponent("cn_dicts", isDirectory: true)
    let fm = FileManager.default
    let files = (try? fm.contentsOfDirectory(at: dictsDir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
    let items: [[String: Any]] = files
      .filter { $0.lastPathComponent.hasSuffix(".dict.yaml") }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
      .map { url in
        let sz = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        return [
          "file": url.lastPathComponent,
          "title": dictTitle(url.lastPathComponent),
          "sizeText": formatBytes(sz),
          "path": url.path
        ]
      }
    sendJSON(conn, ["items": items])
  }

  private func serveDictSearch(file: String, query: String, page: Int, limit: Int, conn: NWConnection) {
    let safeName = URL(fileURLWithPath: file).lastPathComponent
    guard safeName.hasSuffix(".dict.yaml") else {
      sendJSON(conn, ["ok": false, "error": "invalid dict file"])
      return
    }
    let sharedDir = Bundle.main.sharedSupportURL ?? URL(fileURLWithPath: "/Library/Input Methods/Squirrel.app/Contents/SharedSupport")
    let url = sharedDir.appendingPathComponent("cn_dicts", isDirectory: true).appendingPathComponent(safeName)
    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
          let text = String(data: data, encoding: .utf8) else {
      sendJSON(conn, ["ok": false, "error": "cannot read dict"])
      return
    }

    let qLower = query.lowercased()
    let skip = (page - 1) * limit
    var matchedTotal = 0
    var results: [[String: String]] = []
    results.reserveCapacity(limit)

    var inBody = false
    text.enumerateLines { line, _ in
      if !inBody {
        if line == "..." { inBody = true }
        return
      }
      if line.isEmpty || line.hasPrefix("#") { return }
      if !qLower.isEmpty {
        if !line.localizedCaseInsensitiveContains(qLower) { return }
      }
      if matchedTotal >= skip && results.count < limit {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
        let word = parts.count > 0 ? String(parts[0]) : line
        let code = parts.count > 1 ? String(parts[1]) : ""
        let weight = parts.count > 2 ? String(parts[2]) : ""
        results.append(["word": word, "code": code, "weight": weight])
      }
      matchedTotal += 1
    }

    sendJSON(conn, [
      "ok": true,
      "file": safeName,
      "query": query,
      "page": page,
      "limit": limit,
      "total": matchedTotal,
      "items": results
    ])
  }

  private static let editableConfigs: Set<String> = [
    "squirrel.custom.yaml",
    "default.custom.yaml",
    "rime_ice.custom.yaml"
  ]

  private func serveConfig(name: String, conn: NWConnection) {
    let safe = URL(fileURLWithPath: name).lastPathComponent
    guard Self.editableConfigs.contains(safe) else {
      sendJSON(conn, ["ok": false, "error": "config not editable"])
      return
    }
    let url = SquirrelApp.userDir.appendingPathComponent(safe)
    let content = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    sendJSON(conn, ["ok": true, "name": safe, "path": url.path, "content": content])
  }

  private func saveConfig(body: Data, conn: NWConnection) {
    let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let safe = URL(fileURLWithPath: (obj["name"] as? String) ?? "").lastPathComponent
    let content = (obj["content"] as? String) ?? ""
    let shouldDeploy = (obj["deploy"] as? Bool) ?? false
    guard Self.editableConfigs.contains(safe) else {
      sendJSON(conn, ["ok": false, "error": "config not editable"])
      return
    }
    let url = SquirrelApp.userDir.appendingPathComponent(safe)
    do {
      try content.write(to: url, atomically: true, encoding: .utf8)
      if shouldDeploy {
        DispatchQueue.main.async {
          #if !SQUIRREL_SANDBOX
          NSApp.squirrelAppDelegate.deploy()
          #endif
        }
      }
      sendJSON(conn, ["ok": true, "deployed": shouldDeploy])
    } catch {
      sendJSON(conn, ["ok": false, "error": error.localizedDescription])
    }
  }

  private func servePrefs(_ conn: NWConnection) {
    let userDir = SquirrelApp.userDir
    let sq = (try? String(contentsOf: userDir.appendingPathComponent("squirrel.custom.yaml"), encoding: .utf8)) ?? ""
    let def = (try? String(contentsOf: userDir.appendingPathComponent("default.custom.yaml"), encoding: .utf8)) ?? ""
    let ice = (try? String(contentsOf: userDir.appendingPathComponent("rime_ice.custom.yaml"), encoding: .utf8)) ?? ""

    let inlinePreedit = !sq.contains("style/inline_preedit: false")
    let candidateLayout = sq.contains("style/candidate_list_layout: stacked") ? "stacked" : "linear"
    let devAppsChinese = sq.contains("com.microsoft.VSCode/ascii_mode: false") || sq.contains("com.apple.Terminal/ascii_mode: false")

    var pageSize = 5
    if def.contains("\"menu/page_size\": 9") || def.contains("menu/page_size: 9") { pageSize = 9 }
    else if def.contains("\"menu/page_size\": 7") || def.contains("menu/page_size: 7") { pageSize = 7 }

    var switchKey = "commit_code"
    if def.contains("Caps_Lock\": clear") || def.contains("Caps_Lock: clear") { switchKey = "clear" }
    else if def.contains("Caps_Lock\": commit_text") || def.contains("Caps_Lock: commit_text") { switchKey = "commit_text" }

    let primarySchema = def.contains("- schema: luna_pinyin_simp") && !def.contains("- schema: rime_ice") ? "luna_pinyin_simp" : "rime_ice"

    let iceRankEnabled = ice.isEmpty || ice.contains("lua_filter@*ice_rank")
    let emojiEnabled = ice.isEmpty || ice.contains("simplifier@emoji")
    let traditionalizeEnabled = ice.isEmpty || ice.contains("simplifier@traditionalize")

    sendJSON(conn, [
      "userDir": userDir.path,
      "inlinePreedit": inlinePreedit,
      "candidateLayout": candidateLayout,
      "devAppsChinese": devAppsChinese,
      "pageSize": pageSize,
      "switchKeyBehavior": switchKey,
      "primarySchema": primarySchema,
      "iceRankEnabled": iceRankEnabled,
      "emojiEnabled": emojiEnabled,
      "traditionalizeEnabled": traditionalizeEnabled
    ])
  }

  private func savePrefs(body: Data, conn: NWConnection) {
    let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let inlinePreedit = (obj["inlinePreedit"] as? Bool) ?? true
    let candidateLayout = (obj["candidateLayout"] as? String) == "stacked" ? "stacked" : "linear"
    let devAppsChinese = (obj["devAppsChinese"] as? Bool) ?? true
    let pageSize = [5, 7, 9].contains((obj["pageSize"] as? Int) ?? 5) ? ((obj["pageSize"] as? Int) ?? 5) : 5
    let switchKey = ["commit_code", "clear", "commit_text"].contains((obj["switchKeyBehavior"] as? String) ?? "")
      ? ((obj["switchKeyBehavior"] as? String) ?? "commit_code") : "commit_code"
    let primarySchema = (obj["primarySchema"] as? String) == "luna_pinyin_simp" ? "luna_pinyin_simp" : "rime_ice"
    let iceRankEnabled = (obj["iceRankEnabled"] as? Bool) ?? true
    let emojiEnabled = (obj["emojiEnabled"] as? Bool) ?? true
    let traditionalizeEnabled = (obj["traditionalizeEnabled"] as? Bool) ?? true

    let userDir = SquirrelApp.userDir
    // Keep style/color_scheme anchored to the preset scheme "columbina_01" so Rime always loads
    // the crisp linear theme & typography; actual visual skins are switched via SquirrelSkinManager.
    var sqLines = [
      "patch:",
      "  style/color_scheme: columbina_01",
      "  style/candidate_list_layout: \(candidateLayout)",
      "  preset_color_schemes/columbina_01/candidate_list_layout: \(candidateLayout)",
      "  style/inline_preedit: \(inlinePreedit ? "true" : "false")"
    ]
    let devAscii = devAppsChinese ? "false" : "true"
    sqLines.append(contentsOf: [
      "  app_options/com.apple.Terminal/ascii_mode: \(devAscii)",
      "  app_options/com.googlecode.iterm2/ascii_mode: \(devAscii)",
      "  app_options/com.microsoft.VSCode/ascii_mode: \(devAscii)",
      "  app_options/com.apple.dt.Xcode/ascii_mode: \(devAscii)",
      "  app_options/co.zeit.hyper/ascii_mode: \(devAscii)"
    ])

    let schemas = primarySchema == "rime_ice"
      ? ["rime_ice", "luna_pinyin_simp", "luna_pinyin"]
      : ["luna_pinyin_simp", "rime_ice", "luna_pinyin"]
    let defLines = [
      "patch:",
      "  schema_list:"
    ] + schemas.map { "    - schema: \($0)" } + [
      "  \"menu/page_size\": \(pageSize)",
      "  \"ascii_composer/switch_key/Caps_Lock\": \(switchKey)",
      "  \"ascii_composer/switch_key/Eisu_toggle\": \(switchKey)",
      "  \"ascii_composer/switch_key/Shift_L\": \(switchKey)",
      "  \"ascii_composer/switch_key/Shift_R\": \(switchKey)"
    ]

    var filters: [String] = []
    if iceRankEnabled { filters.append("    - lua_filter@*ice_rank") }
    if emojiEnabled { filters.append("    - simplifier@emoji") }
    if traditionalizeEnabled { filters.append("    - simplifier@traditionalize") }
    filters.append("    - uniquifier")
    let iceLines = [
      "# 原字：雾凇拼音过滤器配置",
      "patch:",
      "  \"engine/filters\":"
    ] + filters

    do {
      try (sqLines.joined(separator: "\n") + "\n").write(to: userDir.appendingPathComponent("squirrel.custom.yaml"), atomically: true, encoding: .utf8)
      try (defLines.joined(separator: "\n") + "\n").write(to: userDir.appendingPathComponent("default.custom.yaml"), atomically: true, encoding: .utf8)
      try (iceLines.joined(separator: "\n") + "\n").write(to: userDir.appendingPathComponent("rime_ice.custom.yaml"), atomically: true, encoding: .utf8)
      DispatchQueue.main.async {
        #if !SQUIRREL_SANDBOX
        NSApp.squirrelAppDelegate.deploy()
        #endif
      }
      sendJSON(conn, ["ok": true])
    } catch {
      sendJSON(conn, ["ok": false, "error": error.localizedDescription])
    }
  }

  private static let backupWhitelist = [
    "custom_phrase.txt",
    "squirrel.custom.yaml",
    "default.custom.yaml",
    "rime_ice.custom.yaml",
    "word-days.sqlite3",
    "rime_ice.userdb",
    "ice_preferences.userdb"
  ]

  private func iCloudSyncDirectory() -> (url: URL, isICloud: Bool) {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let cloudDocs = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: cloudDocs.path, isDirectory: &isDir), isDir.boolValue {
      return (cloudDocs.appendingPathComponent("YuanziSync", isDirectory: true), true)
    }
    return (SquirrelApp.userDir.appendingPathComponent("sync/YuanziSync", isDirectory: true), false)
  }

  private func serveSyncStatus(_ conn: NWConnection) {
    let target = iCloudSyncDirectory()
    let hours = UserDefaults.standard.integer(forKey: Self.autoSyncHoursKey)
    let lastTs = UserDefaults.standard.double(forKey: Self.lastSyncTimeKey)
    let lastStatus = UserDefaults.standard.string(forKey: Self.lastSyncStatusKey) ?? "尚未同步"
    var lastTimeText = "从未同步"
    if lastTs > 0 {
      let fmt = DateFormatter()
      fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
      lastTimeText = fmt.string(from: Date(timeIntervalSince1970: lastTs))
    }
    let hasBackup = FileManager.default.fileExists(atPath: target.url.path)
    sendJSON(conn, [
      "icloudAvailable": target.isICloud,
      "syncDir": target.url.path,
      "hasRemoteBackup": hasBackup,
      "autoSyncHours": hours,
      "lastSyncTime": lastTimeText,
      "lastSyncStatus": lastStatus
    ])
  }

  private func performICloudSync() -> [String: Any] {
    let fm = FileManager.default
    let userDir = SquirrelApp.userDir
    let target = iCloudSyncDirectory()
    do {
      try fm.createDirectory(at: target.url, withIntermediateDirectories: true)
      var copied = 0
      for name in Self.backupWhitelist {
        let src = userDir.appendingPathComponent(name)
        guard fm.fileExists(atPath: src.path) else { continue }
        let dst = target.url.appendingPathComponent(name)
        if fm.fileExists(atPath: dst.path) {
          try fm.removeItem(at: dst)
        }
        try fm.copyItem(at: src, to: dst)
        copied += 1
      }
      // Also trigger Rime native text-snapshot sync (useful for cross-platform merging)
      DispatchQueue.main.async {
        #if !SQUIRREL_SANDBOX
        NSApp.squirrelAppDelegate.syncUserData()
        #endif
      }
      let now = Date().timeIntervalSince1970
      let status = target.isICloud ? "已同步 \(copied) 项数据至 iCloud 云盘" : "已备份 \(copied) 项数据至本地同步目录"
      UserDefaults.standard.set(now, forKey: Self.lastSyncTimeKey)
      UserDefaults.standard.set(status, forKey: Self.lastSyncStatusKey)
      UserDefaults.standard.synchronize()
      let fmt = DateFormatter()
      fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
      return ["ok": true, "status": status, "lastSyncTime": fmt.string(from: Date(timeIntervalSince1970: now)), "syncDir": target.url.path]
    } catch {
      let errMsg = "同步失败：\(error.localizedDescription)"
      UserDefaults.standard.set(errMsg, forKey: Self.lastSyncStatusKey)
      return ["ok": false, "error": errMsg]
    }
  }

  private func restoreFromICloud() -> [String: Any] {
    let fm = FileManager.default
    let userDir = SquirrelApp.userDir
    let target = iCloudSyncDirectory()
    guard fm.fileExists(atPath: target.url.path) else {
      return ["ok": false, "error": "同步目录中尚未找到备份数据"]
    }
    do {
      var restored = 0
      for name in Self.backupWhitelist {
        let src = target.url.appendingPathComponent(name)
        guard fm.fileExists(atPath: src.path) else { continue }
        let dst = userDir.appendingPathComponent(name)
        if fm.fileExists(atPath: dst.path) {
          try fm.removeItem(at: dst)
        }
        try fm.copyItem(at: src, to: dst)
        restored += 1
      }
      DispatchQueue.main.async {
        #if !SQUIRREL_SANDBOX
        NSApp.squirrelAppDelegate.deploy()
        #endif
      }
      return ["ok": true, "restored": restored]
    } catch {
      return ["ok": false, "error": error.localizedDescription]
    }
  }

  private func serveBackupExport(_ conn: NWConnection) {
    do {
      let data = try buildPersonalBackupZipData()
      let fmt = DateFormatter()
      fmt.dateFormat = "yyyyMMdd"
      let fname = "yuanzi-backup-\(fmt.string(from: Date())).zip"
      var header = "HTTP/1.1 200 OK\r\n"
      header += "Content-Type: application/zip\r\n"
      header += "Content-Disposition: attachment; filename=\"\(fname)\"\r\n"
      header += "Content-Length: \(data.count)\r\n"
      header += "Cache-Control: no-store\r\n"
      header += "Connection: close\r\n\r\n"
      var resp = Data(header.utf8)
      resp.append(data)
      conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
    } catch {
      sendResponse(conn, status: "500 Internal Server Error", type: "text/plain", body: Data(error.localizedDescription.utf8))
    }
  }

  private func handleBackupImport(body: Data, conn: NWConnection) {
    guard !body.isEmpty else {
      sendJSON(conn, ["ok": false, "error": "上传内容为空"])
      return
    }
    do {
      let restored = try restoreFromZipData(body)
      guard restored > 0 else {
        sendJSON(conn, ["ok": false, "error": "压缩包内未发现有效的原字词库或配置文件"])
        return
      }
      sendJSON(conn, ["ok": true, "restored": restored])
    } catch {
      sendJSON(conn, ["ok": false, "error": error.localizedDescription])
    }
  }

  private func currentMemoryMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
    let kerr = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    guard kerr == KERN_SUCCESS else { return 0 }
    return round((Double(info.phys_footprint) / 1024.0 / 1024.0) * 10) / 10.0
  }

  private func serveDiagnostics(_ conn: NWConnection) {
    let logDir = SquirrelApp.logDir
    let fm = FileManager.default
    var issues: [[String: String]] = []
    var status = "ok"

    func readRecentLines(filename: String, maxLines: Int = 30) -> [String] {
      let url = logDir.appendingPathComponent(filename)
      guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
      let lines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
      return Array(lines.suffix(maxLines))
    }

    let errLines = readRecentLines(filename: "rime.squirrel.ERROR", maxLines: 15)
    let warnLines = readRecentLines(filename: "rime.squirrel.WARNING", maxLines: 15)

    // Filter only recent entries (today) or genuine errors
    let todayPrefix: String = {
      let f = DateFormatter()
      f.dateFormat = "yyyyMMdd"
      return f.string(from: Date())
    }()

    for line in errLines where line.contains(todayPrefix) || errLines.count <= 5 {
      status = "error"
      let msg = line.components(separatedBy: "] ").last ?? line
      issues.append(["level": "error", "title": "引擎错误", "detail": msg])
    }
    for line in warnLines where line.contains(todayPrefix) {
      if status == "ok" { status = "warn" }
      let msg = line.components(separatedBy: "] ").last ?? line
      issues.append(["level": "warn", "title": "引擎警告", "detail": msg])
    }

    let memMB = currentMemoryMB()
    let activeSkin = SquirrelSkinManager.shared.selectedSkinID ?? "columbina_01"
    let logExists = fm.fileExists(atPath: logDir.path)
    var sourceHealth = "ready"
    DispatchQueue.main.sync {
      sourceHealth = SquirrelInstaller().sourceHealth().rawValue
    }
    if sourceHealth == "missing" || sourceHealth == "inactive" {
      if status == "ok" { status = "warn" }
      issues.insert(["level": "warn", "title": "系统输入法注册状态异常（\(sourceHealth)）", "detail": "检测到 macOS 输入法服务可能失活，点击下方「一键修复输入法连接」即可恢复。"], at: 0)
    }

    let summary: String
    if status == "error" {
      summary = "检测到 \(issues.filter { $0["level"] == "error" }.count) 条异常错误，建议查看下方详情或点击重新部署。"
    } else if status == "warn" {
      summary = "运行基本正常，有 \(issues.count) 条警告提示。"
    } else {
      summary = "输入法引擎、系统注册、词库与皮肤均运行正常，今日无任何报错或异常。"
    }

    sendJSON(conn, [
      "status": status,
      "summary": summary,
      "memoryMB": memMB,
      "activeSkin": activeSkin,
      "sourceHealth": sourceHealth,
      "logDir": logDir.path,
      "logExists": logExists,
      "issues": issues
    ])
  }

  private func serveRimeQuery(code: String, conn: NWConnection) {
    guard !code.isEmpty else {
      sendJSON(conn, ["code": "", "preedit": "", "candidates": []])
      return
    }
    DispatchQueue.main.async {
      let api = rime_get_api_stdbool().pointee
      let sid = api.create_session()
      guard sid != 0 else {
        self.sendJSON(conn, ["code": code, "preedit": code, "candidates": []])
        return
      }
      defer { _ = api.destroy_session(sid) }
      api.set_option(sid, "ascii_mode", false)
      _ = code.withCString { api.simulate_key_sequence(sid, $0) }
      var ctx = RimeContext_stdbool.rimeStructInit()
      var preedit = code
      var cands: [String] = []
      if api.get_context(sid, &ctx) {
        if let p = ctx.composition.preedit {
          preedit = String(cString: p).replacingOccurrences(of: "‸", with: "")
        }
        var iter = RimeCandidateListIterator()
        if api.candidate_list_begin(sid, &iter) {
          while cands.count < 9 && api.candidate_list_next(&iter) {
            if let t = iter.candidate.text {
              cands.append(String(cString: t))
            }
          }
          api.candidate_list_end(&iter)
        }
        _ = api.free_context(&ctx)
      }
      self.sendJSON(conn, ["code": code, "preedit": preedit, "candidates": cands])
    }
  }

  private func buildPersonalBackupZipData() throws -> Data {
    let fm = FileManager.default
    let userDir = SquirrelApp.userDir
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("yuanzi-r2zip-\(UUID().uuidString)", isDirectory: true)
    let zipURL = fm.temporaryDirectory.appendingPathComponent("yuanzi-r2zip-\(UUID().uuidString).zip")
    defer {
      try? fm.removeItem(at: tmpDir)
      try? fm.removeItem(at: zipURL)
    }
    try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    for name in Self.backupWhitelist {
      let src = userDir.appendingPathComponent(name)
      if fm.fileExists(atPath: src.path) {
        try fm.copyItem(at: src, to: tmpDir.appendingPathComponent(name))
      }
    }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    proc.arguments = ["-c", "-k", "--sequesterRsrc", tmpDir.path, zipURL.path]
    try proc.run()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else {
      throw NSError(domain: "R2", code: 10, userInfo: [NSLocalizedDescriptionKey: "打包本机词库失败"])
    }
    return try Data(contentsOf: zipURL)
  }

  private func restoreFromZipData(_ zipData: Data, deployAfter: Bool = true) throws -> Int {
    let fm = FileManager.default
    let userDir = SquirrelApp.userDir
    let zipURL = fm.temporaryDirectory.appendingPathComponent("yuanzi-r2imp-\(UUID().uuidString).zip")
    let outDir = fm.temporaryDirectory.appendingPathComponent("yuanzi-r2imp-\(UUID().uuidString)", isDirectory: true)
    defer {
      try? fm.removeItem(at: zipURL)
      try? fm.removeItem(at: outDir)
    }
    try zipData.write(to: zipURL)
    try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    proc.arguments = ["-x", "-k", zipURL.path, outDir.path]
    try proc.run()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else {
      throw NSError(domain: "R2", code: 11, userInfo: [NSLocalizedDescriptionKey: "云端备份包解压失败"])
    }
    var restored = 0
    for name in Self.backupWhitelist {
      let src = outDir.appendingPathComponent(name)
      guard fm.fileExists(atPath: src.path) else { continue }
      let dst = userDir.appendingPathComponent(name)
      if fm.fileExists(atPath: dst.path) {
        try fm.removeItem(at: dst)
      }
      try fm.copyItem(at: src, to: dst)
      restored += 1
    }
    if restored > 0 && deployAfter {
      DispatchQueue.main.async {
        #if !SQUIRREL_SANDBOX
        NSApp.squirrelAppDelegate.deploy()
        #endif
      }
    }
    return restored
  }

  private func serveR2Config(_ conn: NWConnection) {
    let cfg = R2Config.load()
    let lastTs = UserDefaults.standard.double(forKey: R2Config.lastSyncTimeKey)
    let lastStatus = UserDefaults.standard.string(forKey: R2Config.lastSyncStatusKey) ?? "尚未同步"
    var lastTime = "从未同步"
    if lastTs > 0 {
      let fmt = DateFormatter()
      fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
      lastTime = fmt.string(from: Date(timeIntervalSince1970: lastTs))
    }
    sendJSON(conn, [
      "endpoint": cfg.endpoint,
      "bucket": cfg.bucket,
      "accessKey": cfg.accessKey,
      "hasSecretKey": !cfg.secretKey.isEmpty,
      "deviceId": cfg.deviceId,
      "isConfigured": cfg.isConfigured,
      "lastSyncTime": lastTime,
      "lastSyncStatus": lastStatus
    ])
  }

  private func saveR2Config(body: Data, conn: NWConnection) {
    let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    var cfg = R2Config.load()
    if let ep = obj["endpoint"] as? String { cfg.endpoint = ep }
    if let bk = obj["bucket"] as? String { cfg.bucket = bk }
    if let ak = obj["accessKey"] as? String { cfg.accessKey = ak }
    if let sk = obj["secretKey"] as? String, !sk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      cfg.secretKey = sk
    }
    if let dev = obj["deviceId"] as? String, !dev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      cfg.deviceId = dev
    }
    cfg.save()
    sendJSON(conn, ["ok": true, "isConfigured": cfg.isConfigured])
  }

  private func formatR2List(_ list: [R2ObjectInfo]) -> [[String: Any]] {
    list.map {
      [
        "key": $0.key,
        "size": $0.size,
        "sizeText": formatBytes($0.size),
        "lastModified": $0.lastModified
      ]
    }
  }

  private func serveR2Test(_ conn: NWConnection) {
    let cfg = R2Config.load()
    guard cfg.isConfigured else {
      sendJSON(conn, ["ok": false, "error": "请先填写并保存 Endpoint、Bucket、Access Key 与 Secret Key"])
      return
    }
    do {
      let client = SquirrelR2Client(config: cfg)
      let items = try client.listObjects(prefix: "yuanzi/")
      sendJSON(conn, ["ok": true, "count": items.count, "files": formatR2List(items)])
    } catch {
      sendJSON(conn, ["ok": false, "error": error.localizedDescription])
    }
  }

  private func mergeCustomPhraseTexts(_ texts: [String]) -> String {
    var order: [String] = []
    var best: [String: (word: String, code: String, weight: Int)] = [:]
    for text in texts {
      for line in text.components(separatedBy: .newlines) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { continue }
        let word = parts[0].trimmingCharacters(in: .whitespaces)
        let code = parts[1].trimmingCharacters(in: .whitespaces)
        let weight = parts.count >= 3 ? (Int(parts[2].trimmingCharacters(in: .whitespaces)) ?? 100) : 100
        guard !word.isEmpty, !code.isEmpty else { continue }
        let key = "\(word)\t\(code)"
        if let existing = best[key] {
          if weight > existing.weight { best[key] = (word, code, weight) }
        } else {
          order.append(key)
          best[key] = (word, code, weight)
        }
      }
    }
    var lines = ["# Rime table - 原字多端合并自定义短语词库", "# 格式：字词<Tab>拼音<Tab>权重"]
    for key in order {
      if let e = best[key] {
        lines.append("\(e.word)\t\(e.code)\t\(e.weight)")
      }
    }
    return lines.joined(separator: "\n") + "\n"
  }

  private func performR2Push() -> [String: Any] {
    let cfg = R2Config.load()
    guard cfg.isConfigured else {
      return ["ok": false, "error": "请先填写并保存 Cloudflare R2 配置"]
    }
    do {
      let client = SquirrelR2Client(config: cfg)
      let devPrefix = "yuanzi/devices/\(cfg.deviceId)"
      let zipData = try buildPersonalBackupZipData()
      // 1. Per-device isolated backup (never overwrites other devices like Windows gaming PC)
      try client.putObject(key: "\(devPrefix)/backup.zip", data: zipData, contentType: "application/zip")
      try client.putObject(key: "yuanzi/backup-mac.zip", data: zipData, contentType: "application/zip")

      // 2. Multi-device conflict-free merge for custom_phrase.txt
      let phraseURL = SquirrelApp.userDir.appendingPathComponent("custom_phrase.txt")
      let localPhrase = (try? String(contentsOf: phraseURL, encoding: .utf8)) ?? ""
      if !localPhrase.isEmpty {
        try client.putObject(key: "\(devPrefix)/custom_phrase.txt", data: Data(localPhrase.utf8), contentType: "text/plain; charset=utf-8")
      }
      var allPhraseTexts: [String] = []
      if !localPhrase.isEmpty { allPhraseTexts.append(localPhrase) }
      if let remoteShared = try? client.getObject(key: "yuanzi/custom_phrase.txt"),
         let str = String(data: remoteShared, encoding: .utf8) {
        allPhraseTexts.append(str)
      }
      let existingObjs = (try? client.listObjects(prefix: "yuanzi/devices/")) ?? []
      for obj in existingObjs where obj.key.hasSuffix("/custom_phrase.txt") && obj.key != "\(devPrefix)/custom_phrase.txt" {
        if let d = try? client.getObject(key: obj.key), let str = String(data: d, encoding: .utf8) {
          allPhraseTexts.append(str)
        }
      }
      if !allPhraseTexts.isEmpty {
        let merged = mergeCustomPhraseTexts(allPhraseTexts)
        try client.putObject(key: "yuanzi/custom_phrase.txt", data: Data(merged.utf8), contentType: "text/plain; charset=utf-8")
        if merged != localPhrase {
          try? merged.write(to: phraseURL, atomically: true, encoding: .utf8)
        }
      }

      let now = Date()
      let iso = ISO8601DateFormatter().string(from: now)
      let manifestObj: [String: Any] = [
        "app": "原字",
        "platform": "macOS",
        "deviceId": cfg.deviceId,
        "updatedAt": iso,
        "backupZipBytes": zipData.count
      ]
      let manifestData = (try? JSONSerialization.data(withJSONObject: manifestObj, options: [.prettyPrinted])) ?? Data("{}".utf8)
      try client.putObject(key: "\(devPrefix)/manifest.json", data: manifestData, contentType: "application/json")
      try client.putObject(key: "yuanzi/manifest.json", data: manifestData, contentType: "application/json")

      let files = try client.listObjects(prefix: "yuanzi/")
      let fmt = DateFormatter()
      fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
      let timeStr = fmt.string(from: now)
      let status = "已多端同步至 R2（设备 \(cfg.deviceId)，共 \(files.count) 个云端文件）"
      UserDefaults.standard.set(now.timeIntervalSince1970, forKey: R2Config.lastSyncTimeKey)
      UserDefaults.standard.set(status, forKey: R2Config.lastSyncStatusKey)
      UserDefaults.standard.synchronize()
      return ["ok": true, "status": status, "lastSyncTime": timeStr, "files": formatR2List(files)]
    } catch {
      let msg = error.localizedDescription
      UserDefaults.standard.set("上传失败：" + msg, forKey: R2Config.lastSyncStatusKey)
      return ["ok": false, "error": msg]
    }
  }

  private func performR2Pull() -> [String: Any] {
    let cfg = R2Config.load()
    guard cfg.isConfigured else {
      return ["ok": false, "error": "请先填写并保存 Cloudflare R2 配置"]
    }
    do {
      let client = SquirrelR2Client(config: cfg)
      let zipData = try client.getObject(key: "yuanzi/backup-mac.zip")
      let restored = try restoreFromZipData(zipData, deployAfter: false)

      // Also merge the shared multi-device custom_phrase.txt so phrases added on Windows/other devices are preserved
      let phraseURL = SquirrelApp.userDir.appendingPathComponent("custom_phrase.txt")
      if let remoteShared = try? client.getObject(key: "yuanzi/custom_phrase.txt"),
         let remoteStr = String(data: remoteShared, encoding: .utf8),
         !remoteStr.isEmpty {
        let localStr = (try? String(contentsOf: phraseURL, encoding: .utf8)) ?? ""
        let merged = mergeCustomPhraseTexts([localStr, remoteStr])
        try? merged.write(to: phraseURL, atomically: true, encoding: .utf8)
      }

      if restored > 0 {
        DispatchQueue.main.async {
          #if !SQUIRREL_SANDBOX
          NSApp.squirrelAppDelegate.deploy()
          #endif
        }
      }

      let now = Date()
      let fmt = DateFormatter()
      fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
      let status = "已从 R2 拉取并恢复 \(restored) 项数据（含多端短语合并）"
      UserDefaults.standard.set(now.timeIntervalSince1970, forKey: R2Config.lastSyncTimeKey)
      UserDefaults.standard.set(status, forKey: R2Config.lastSyncStatusKey)
      UserDefaults.standard.synchronize()
      return ["ok": true, "restored": restored, "status": status, "lastSyncTime": fmt.string(from: now)]
    } catch {
      return ["ok": false, "error": error.localizedDescription]
    }
  }

  private func sendJSON(_ conn: NWConnection, _ obj: Any) {
    let data = (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data("{}".utf8)
    sendResponse(conn, status: "200 OK", type: "application/json; charset=utf-8", body: data, cacheControl: "no-store")
  }

  private func sendResponse(
    _ conn: NWConnection,
    status: String,
    type: String,
    body: Data,
    cacheControl: String = "no-store"
  ) {
    var header = "HTTP/1.1 \(status)\r\n"
    header += "Content-Type: \(type)\r\n"
    header += "Content-Length: \(body.count)\r\n"
    header += "Cache-Control: \(cacheControl)\r\n"
    header += "Access-Control-Allow-Origin: *\r\n"
    header += "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
    header += "Access-Control-Allow-Headers: Content-Type\r\n"
    header += "Connection: close\r\n\r\n"
    var response = Data(header.utf8)
    response.append(body)
    conn.send(content: response, completion: .contentProcessed { _ in
      conn.cancel()
    })
  }
}
