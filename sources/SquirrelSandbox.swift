#if SQUIRREL_SANDBOX
import AppKit

// This build never creates an IMK server or registers an input source.
final class SquirrelSandbox: NSWindow, NSWindowDelegate {
  private let api = rime_get_api_stdbool().pointee
  private var session: RimeSessionId = 0
  private let panel = SquirrelPanel(position: .zero)
  private let output = NSTextField(wrappingLabelWithString: "")
  private let composition = NSTextField(labelWithString: "")

  static func run() -> Int32 {
    let fm = FileManager.default
    let dir = SquirrelApp.userDir
    let remember = SquirrelApp.keepPreviewMemory
    guard let shared = Bundle.main.sharedSupportPath, fm.changeCurrentDirectoryPath(shared) else { return 1 }
    do {
      try fm.createDirectory(at: dir, withIntermediateDirectories: remember)
    } catch { print(error); return 1 }
    defer {
      if !remember { try? fm.removeItem(at: dir) }
    }
    // A second writer must not silently run without access to its learning database.
    let lock = Darwin.open(dir.appendingPathComponent("preview.lock").path, O_CREAT | O_RDWR, 0o600)
    guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
      print("学习库正在使用，请先关闭已打开的记忆沙盒。")
      return 1
    }
    defer { Darwin.close(lock) }
    do {
      try "patch:\n  schema_list:\n    - schema: rime_ice\n  menu/page_size: 5\n"
        .write(to: dir.appendingPathComponent("default.custom.yaml"), atomically: true, encoding: .utf8)
    } catch { print(error); return 1 }
    let api = rime_get_api_stdbool().pointee
    var traits = RimeTraits.rimeStructInit()
    traits.setCString(shared, to: \.shared_data_dir)
    traits.setCString(dir.path, to: \.user_data_dir)
    traits.setCString(dir.path, to: \.log_dir)
    traits.setCString("rime.preview", to: \.app_name)
    traits.min_log_level = 2
    api.setup(&traits)
    api.initialize(nil)
    defer { api.finalize() }
    _ = api.start_maintenance(true)
    api.join_maintenance_thread()
    let id = api.create_session()
    guard id != 0 else { return 1 }
    defer { _ = api.destroy_session(id) }
    guard api.select_schema(id, "rime_ice") else { print("无法加载雾凇拼音"); return 1 }
    if CommandLine.arguments.contains("--test") { return test(id) }

    _ = api.deploy_config_file("squirrel.yaml", "config_version")
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let window = SquirrelSandbox(contentRect: NSRect(x: 0, y: 0, width: 680, height: 260),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.prepare(id)
    app.activate(ignoringOtherApps: true)
    if CommandLine.arguments.contains("--gallery") { window.openSkins() }
    if CommandLine.arguments.contains("--test-window") {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        window.makeKeyAndOrderFront(nil)
        window.checkWindow()
        window.close()
      }
    }
    app.run()
    WordJournal.shared.flush()
    return 0
  }

  private static func test(_ id: RimeSessionId) -> Int32 {
    let api = rime_get_api_stdbool().pointee
    var failures: Int32 = 0
    for (code, expected) in [("jixuba", "继续吧"), ("meiguanzhuguo", "没关注过"), ("l", "了"),
                             ("lai", "来"), ("le", "了"), ("lu", "路"), ("jixu", "继续"),
                             ("haole", "好了"), ("nihao", "你好"), ("zhongwen", "中文"),
                             ("zhongguo", "中国"), ("shurufa", "输入法"), ("women", "我们")] {
      api.clear_composition(id)
      for key in code.utf8 { _ = api.process_key(id, Int32(key), 0) }
      _ = api.process_key(id, 32, 0)
      var commit = RimeCommit.rimeStructInit()
      var actual = ""
      if api.get_commit(id, &commit) {
        actual = commit.text.map { String(cString: $0) } ?? ""
        _ = api.free_commit(&commit)
      }
      print(code, actual, actual == expected ? "✓" : "✗ 预期 " + expected)
      if actual != expected { failures += 1 }
    }
    // Select by text, never by an assumed position. Train two conflicting
    // readings, then check the learned order without selecting either one.
    func candidates(_ code: String) -> [String] {
      api.clear_composition(id)
      for key in code.utf8 { _ = api.process_key(id, Int32(key), 0) }
      var ctx = RimeContext_stdbool.rimeStructInit()
      guard api.get_context(id, &ctx) else { return [] }
      defer { _ = api.free_context(&ctx) }
      return (0..<Int(ctx.menu.num_candidates)).map { String(cString: ctx.menu.candidates[$0].text) }
    }
    func choose(_ code: String, _ word: String) {
      let list = candidates(code)
      guard let index = list.firstIndex(of: word), api.select_candidate_on_current_page(id, index) else {
        print("无法选择", code, word, list)
        failures += 1
        return
      }
      var result = RimeCommit.rimeStructInit()
      if api.get_commit(id, &result) {
        if String(cString: result.text) != word { failures += 1 }
        _ = api.free_commit(&result)
      } else { failures += 1 }
    }
    func check(_ code: String, _ word: String, _ position: Int = 0) {
      let list = candidates(code)
      let ok = list.indices.contains(position) && list[position] == word
      print(code, word, list, ok ? "✓" : "✗")
      if !ok { failures += 1 }
    }
    for _ in 0..<4 { choose("l", "来") }
    check("l", "来")
    for _ in 0..<5 { choose("l", "了") }
    check("l", "了")
    // Full spellings and initials must not compete for one personal score.
    for _ in 0..<60 { choose("lie", "列") }
    for _ in 0..<3 { choose("l", "了") }
    check("l", "了")
    check("lie", "列")
    for _ in 0..<3 {
      choose("dianying", "电影")
      choose("shichang", "时长")
    }
    for _ in 0..<3 {
      choose("gupiao", "股票")
      choose("shichang", "市场")
    }
    choose("dianying", "电影")
    check("shichang", "时长")
    check("s", "时长", 1)
    api.set_property(id, "ice_boundary", "new-document")
    check("shichang", "市场")
    choose("gupiao", "股票")
    check("shichang", "市场")
    choose("dianying", "电影")
    choose("s", "时长")
    for i in 0..<3 {
      api.set_property(id, "ice_boundary", "meeting-\(i)")
      choose("mingtian", "明天")
      choose("shangwu", "上午")
      choose("kaihui", "开会")
    }
    choose("mingtian", "明天")
    check("s", "上午开会", 1)
    for _ in 0..<3 { choose("meiguanzhuguo", "没关注过") }
    check("meigu", "没关注过", 1)
    check("meiguan", "没关注过", 1)
    api.set_option(id, "incognito", true)
    if candidates("meigu").contains("没关注过") { failures += 1 }
    api.set_option(id, "incognito", false)
    let repairsExpected = ["wozaiyongshurfadazi": "我在用输入法打字",
                           "wozaiyongshurrufadazi": "我在用输入法打字",
                           "wozaiyanjiurengongzihnengjishu": "我在研究人工智能技术"]
    let untouched = ["haole", "nihoa", "jixbua", "shurfa", "zhonggup", "meiguanzhuguoo",
                     "wozaiyongshurufadazi", "wozaiyongshurffada", "wozaiyongshurufada"]
    for code in untouched + Array(repairsExpected.keys) {
      let list = candidates(code)
      var ctx = RimeContext_stdbool.rimeStructInit()
      guard api.get_context(id, &ctx) else { failures += 1; continue }
      defer { _ = api.free_context(&ctx) }
      let repairs = list.indices.filter { ctx.menu.candidates[$0].comment.map { String(cString: $0).contains("纠错") } ?? false }
      print(code, list, repairs)
      if let expected = repairsExpected[code] {
        if repairs.count != 1 || repairs.map({ list[$0] }) != [expected] { failures += 1 }
      } else if !repairs.isEmpty { failures += 1 }
      if code == "haole" && !Set(list).isDisjoint(with: ["毫克", "改了", "好客", "高了"]) { failures += 1 }
    }
    let (prefs, message) = WordPreference.snapshot(id)
    if let pref = prefs.first(where: { $0.code == "l" && $0.word == "了" }) {
      let (after, error) = WordPreference.snapshot(id, forgetting: pref)
      if !error.isEmpty || after.contains(where: { $0.id == pref.id }) || !after.contains(where: { $0.word == "列" }) { failures += 1 }
      else { print("读取、移除单条个人偏好 ✓") }
    } else { print(message); failures += 1 }
    return failures
  }

  private func prepare(_ id: RimeSessionId) {
    session = id
    panel.previewToggle = { [weak self] in
      guard let self else { return }
      if self.panel.isExpanded { self.panel.exitExpandedMode() }
      else { _ = self.panel.expandCandidates(session: id) }
    }
    panel.previewExpandedSelect = { [weak self] in self?.selectExpanded($0) ?? false }
    panel.previewSelect = { [weak self] index in
      guard let self else { return }
      _ = self.api.select_candidate_on_current_page(id, index)
      self.refresh()
    }
    panel.previewPage = { [weak self] up in
      guard let self else { return }
      _ = self.api.process_key(id, up ? 0xff55 : 0xff56, 0)
      self.refresh()
    }
    delegate = self
    isReleasedWhenClosed = false
    title = SquirrelApp.keepPreviewMemory ? "原字 · 记忆沙盒（本机保存）" : "原字 · 输入沙盒（临时）"
    let config = SquirrelConfig()
    if config.openBaseConfig() {
      panel.load(config: config, forDarkMode: false)
      panel.load(config: config, forDarkMode: true)
    }
    let guide = NSTextField(labelWithString: "↓ 展开    方向键移动    空格或数字选词    Tab 切换    Esc 收起    ⌘K 清空")
    let lookup = NSButton(title: "AI 找字", target: self, action: #selector(openLookup))
    let settings = NSButton(title: "模型设置", target: self, action: #selector(openSettings))
    let gallery = NSButton(title: "动态皮肤", target: self, action: #selector(openSkins))
    let journal = NSButton(title: "我的用词", target: self, action: #selector(openJournal))
    for (i, button) in [journal, gallery, lookup, settings].enumerated() {
      button.frame = NSRect(x: 276 + CGFloat(i) * 96, y: 22, width: 96, height: 32)
      contentView?.addSubview(button)
    }
    guide.textColor = .secondaryLabelColor
    guide.frame = NSRect(x: 24, y: 212, width: 632, height: 22)
    output.font = .systemFont(ofSize: 22)
    output.frame = NSRect(x: 24, y: 72, width: 632, height: 120)
    composition.font = .monospacedSystemFont(ofSize: 16, weight: .medium)
    composition.lineBreakMode = .byTruncatingHead
    composition.textColor = .controlAccentColor
    composition.frame = NSRect(x: 24, y: 24, width: 244, height: 32)
    for field in [guide, output, composition] { contentView?.addSubview(field) }
    center()
    makeKeyAndOrderFront(nil)
    refresh()
  }

  private func checkWindow() {
    func type(_ chars: String) {
      for char in chars {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                    windowNumber: windowNumber, context: nil, characters: String(char),
                                    charactersIgnoringModifiers: String(char), isARepeat: false, keyCode: 0)!
        sendEvent(event)
      }
    }
    type("jixuba")
    precondition(panel.isVisible && panel.frame.width > 0)
    type(" ")
    precondition(output.stringValue == "继续吧" && !panel.isVisible)
    type("l1")
    precondition(output.stringValue == "继续吧了")
    type("meiguanzhuguo")
    panel.previewSelect?(0)
    precondition(output.stringValue == "继续吧了没关注过")
    let clear = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                 windowNumber: windowNumber, context: nil, characters: "k",
                                 charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40)!
    precondition(performKeyEquivalent(with: clear) && output.stringValue.isEmpty)
    func press(_ key: UInt16, _ chars: String) {
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                  windowNumber: windowNumber, context: nil, characters: chars,
                                  charactersIgnoringModifiers: chars, isARepeat: false, keyCode: key)!
      sendEvent(event)
    }
    type("shi")
    press(125, "\u{f701}")
    precondition(panel.isExpanded && panel.gridView.rows.count > 1)
    press(126, "\u{f700}")
    precondition(!panel.isExpanded && panel.isVisible)
    press(125, "\u{f701}")
    press(48, "\t")
    precondition(panel.gridView.activeTab == .emoji)
    press(48, "\t")
    let grid = panel.gridView
    precondition(grid.isInInlineAIMode, "Tab 没有进入 AI 找字")
    type("nihao")
    precondition(!grid.aiComposingPreedit.isEmpty && api.get_input(session).map({ String(cString: $0) }) == "shi")
    press(49, " ")
    precondition(grid.aiQuery == "你好" && output.stringValue.isEmpty)
    _ = grid.handleMouseClick(at: NSPoint(x: grid.queryBox.minX + 9, y: grid.queryBox.midY))
    type("zhongguo")
    press(36, "\r")
    precondition(grid.aiQuery == "中国你好")
    press(123, "\u{f702}")
    press(117, "\u{f728}")
    panel.pasteLookup("文")
    precondition(grid.aiQuery == "中文你好" && api.get_input(session).map { String(cString: $0) } == "shi")
    print("找字点击定位、中文插入、左移、删除、粘贴、正文隔离 ✓")
    press(53, "\u{1b}")
    precondition(!panel.isExpanded && panel.isVisible)
    press(125, "\u{f701}")
    press(124, "\u{f703}")
    precondition(panel.gridView.highlightedCellIndex == 1)
    press(125, "\u{f701}")
    let target = panel.gridView.selectedItem!
    precondition(target.globalIndex >= 5)
    press(49, " ")
    precondition(output.stringValue == target.text && !panel.isVisible)
    print("候选窗、展开收起、Tab、跨行选词、空格、数字、清空 ✓")
    precondition(performKeyEquivalent(with: clear))
    var responses: [(Result<[AICandidateResult], Error>) -> Void] = []
    grid.lookup = { query, reply in
      precondition(query == "你好")
      responses.append(reply)
      return nil
    }
    let answer = [AICandidateResult(char: "龘", pinyin: "dá", meaning: "龙腾")]
    type("jixu")
    openLookup()
    type("nihao")
    press(53, "\u{1b}")
    precondition(grid.aiComposingPreedit.isEmpty && panel.isLookingUp)
    type("nihao")
    grid.onSelectAIComposingCandidate?(0)
    press(36, "\r")
    precondition(grid.aiIsLoading && responses.count == 1)
    press(51, "\u{7f}")
    responses[0](.success(answer))
    precondition(grid.selectedItem == nil && !grid.aiIsLoading)
    press(53, "\u{1b}")
    precondition(!panel.isExpanded && panel.isVisible)
    openLookup()
    type("nihao")
    press(49, " ")
    press(36, "\r")
    responses[1](.success(answer))
    precondition(grid.selectedItem?.text == "龘")
    _ = grid.handleMouseClick(at: NSPoint(x: grid.queryBox.maxX - 5, y: grid.queryBox.midY))
    press(49, " ")
    precondition(grid.aiQuery == "你好 " && grid.selectedItem == nil && output.stringValue.isEmpty)
    press(36, "\r")
    responses.removeLast()(.success(answer))
    precondition(grid.selectedItem?.text == "龘")
    press(49, " ")
    precondition(output.stringValue == "龘" && panel.isVisible && !panel.isExpanded)
    press(49, " ")
    precondition(output.stringValue == "龘继续")
    let phrases = try? String(contentsOf: SquirrelApp.userDir.appendingPathComponent("custom_phrase.txt"), encoding: .utf8)
    precondition(phrases?.contains("龘\tda\t500") == true)
    openLookup()
    precondition(panel.isLookingUp)
    press(53, "\u{1b}")
    precondition(!panel.isVisible)
    openLookup()
    type("shichang")
    guard let alternate = grid.aiComposingCandidates.firstIndex(of: "时长") else {
      preconditionFailure("描述输入未加载词典")
    }
    grid.onSelectAIComposingCandidate?(alternate)
    precondition(grid.aiQuery == "时长")
    press(53, "\u{1b}")
    type("shichang")
    press(49, " ")
    precondition(output.stringValue == "龘继续市场", "AI 描述污染了正文词频")
    var config = RimeConfig()
    precondition(api.user_config_open("user", &config))
    let selected = api.config_get_cstring(&config, "var/previously_selected_schema").map { String(cString: $0) }
    _ = api.config_close(&config)
    precondition(selected == "rime_ice")
    print("AI 独立拼音、取消、过期响应、插字后继续原拼音、空输入唤起、词频与方案隔离 ✓")
    openLookup()
    type("nihao")
    press(36, "\r")
    precondition(grid.aiQuery == "你好" && !grid.aiIsLoading)
    press(36, "\r")
    precondition(grid.aiIsLoading)
    press(53, "\u{1b}")
    responses[2](.success(answer))
    precondition(!panel.isVisible && output.stringValue == "龘继续市场")
    openSettings()
    guard let settings = NSApp.windows.first(where: { $0.title.hasPrefix("AI 找字设置") }) else {
      preconditionFailure("缺少模型设置窗口")
    }
    settings.contentView?.layoutSubtreeIfNeeded()
    precondition(settings.isVisible)
    settings.orderOut(nil)
    print("AI 短语保存、确认描述、取消后晚到响应、设置窗口 ✓")
    let journal = WordJournal.shared
    let day = WordJournal.today
    precondition(!journal.enabled)
    try! journal.toggle(true)
    journal.record("过期", privateMode: false, day: day-90)
    journal.record("开心", privateMode: false, day: day-8)
    journal.record("谢谢", privateMode: false)
    journal.record("谢谢", privateMode: false)
    journal.record("私密", privateMode: true)
    journal.record("abc123", privateMode: false)
    journal.flush()
    let reopened = WordJournal(directory: SquirrelApp.userDir)
    precondition(reopened.enabled)
    func read(_ days: Int, clear: Bool = false) -> WordTotals {
      var totals: WordTotals?
      let done = DispatchSemaphore(value: 0)
      reopened.read(days, clear: clear, callback: .global()) { data, error in
        precondition(!error)
        totals = data
        done.signal()
      }
      precondition(done.wait(timeout: .now() + 3) == .success)
      return totals!
    }
    precondition(read(7).counts == ["谢谢":2] && read(90).total == 3 && read(30).tones.count == 2)
    openJournal()
    let words = NSApp.windows.first { $0.title == "原字 · 我的用词" }!
    words.contentView?.layoutSubtreeIfNeeded()
    precondition(words.isVisible)
    words.close()
    _ = read(90, clear: true)
    precondition(read(90).total == 0)
    try! journal.toggle(false)
    print("词库窗口、日统计、隐私过滤、跨日保留与清空 ✓")
    openSkins()
    let gallery = NSApp.windows.first { $0.title == "原字 · 动态皮肤" }!
    gallery.contentView?.layoutSubtreeIfNeeded()
    precondition(gallery.isVisible)
    let browser = gallery.contentView!.subviews.first { $0.subviews.contains { $0 is NSScrollView } }!
    let headers = browser.subviews.compactMap { $0 as? NSButton }
    let scroll = browser.subviews.compactMap { $0 as? NSScrollView }.first!
    if let dir = ProcessInfo.processInfo.environment["SQUIRREL_TEST_PREVIEWS"],
       let bitmap = browser.bitmapImageRepForCachingDisplay(in: browser.bounds) {
      browser.cacheDisplay(in: browser.bounds, to: bitmap)
      try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir).appendingPathComponent("sections.png"))
    }
    let selectedID = SquirrelSkinManager.shared.selectedSkinID
    precondition(headers.map({ $0.title.trimmingCharacters(in: .whitespaces) }) == ["哥伦比娅", "流萤", "清宵", "芙宁娜"])
    let initial = scroll.documentView!.subviews.map { $0.identifier!.rawValue }
    precondition(initial.contains("skin." + (selectedID ?? "columbina_01")))
    for header in headers {
      let prefix = header.identifier!.rawValue.replacingOccurrences(of: "series.", with: "skin.") + "_"
      if scroll.documentView?.subviews.first?.identifier?.rawValue.hasPrefix(prefix) == true {
        header.performClick(nil)
      }
      header.performClick(nil)
      let cards = scroll.documentView!.subviews
      precondition(!scroll.isHidden && cards.count == (header.title.hasSuffix("流萤") ? 18 : 17))
      precondition(cards.allSatisfy { $0.identifier!.rawValue.hasPrefix(prefix) })
      precondition(headers.allSatisfy { !$0.frame.intersects(scroll.frame) })
      header.performClick(nil)
      precondition(scroll.isHidden && scroll.documentView == nil)
    }
    precondition(SquirrelSkinManager.shared.selectedSkinID == selectedID)
    print("按角色展开、切换、收起、保留当前选择 ✓")
    gallery.close()
    let skins = SquirrelSkinManager.shared.availableSkins(userDir: SquirrelApp.userDir, sharedSupportURL: Bundle.main.sharedSupportURL)
    let originalSkins = (1...17).map { String(format: "columbina_%02d", $0) }
    precondition(Set(originalSkins).isSubset(of: Set(skins.map(\.id))), "哥伦比娅皮肤缺失")
    print("皮肤中心共 \(skins.count) 款，哥伦比娅 01–17 完整 ✓")
    for id in originalSkins + ["firefly_00","firefly_01","qingxiao_01","furina_01"] {
      autoreleasepool {
        let skin = SquirrelSkin(directoryURL: skins.first { $0.id == id }!.directoryURL)!
        for linear in [true,false] {
          let spec = skin.scheme(linear: linear)!
          let bounds = NSRect(x:0, y:0, width:560, height:linear ? spec.minimumPanelSize.height : 290)
          let (root,_,_,button) = skin.buildLayers(for:bounds,linear:linear,expanded:!linear,hasPreedit:false,
                                                   showExpandChevron:true,canPageUp:false,canPageDown:true,flipped:false)
          precondition(button != nil && root.sublayers!.prefix(2).allSatisfy { $0 is CAShapeLayer })
          let layers = root.sublayers!.filter { $0.name?.hasPrefix("skin_overlay_") == true }
          precondition(layers.count == spec.overlays.count)
          for overlay in spec.overlays {
            if let asset = skin.asset(named: overlay.image), asset.isAnimated {
              precondition(abs(Double(asset.frames.count)/asset.totalDuration - 60) < 0.01)
            }
          }
          if linear, let dir = ProcessInfo.processInfo.environment["SQUIRREL_TEST_PREVIEWS"] {
            let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil, pixelsWide:Int(bounds.width)*2, pixelsHigh:Int(bounds.height)*2,
                bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
            let ctx = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext
            ctx.scaleBy(x:2,y:2)
            // Match the flipped AppKit host without flipping the CGImage contents.
            ctx.translateBy(x:0,y:bounds.height)
            ctx.scaleBy(x:1,y:-1)
            root.isGeometryFlipped = true
            let text = CATextLayer()
            text.contentsScale = 2
            text.string = "1.你好   2.月光   3.晴天   4.晚安"
            text.fontSize = 16
            text.foregroundColor = NSColor.darkGray.cgColor
            let inset = spec.textInsets(hasPreedit: false)
            text.frame = CGRect(x:inset.left,y:inset.top,width:320,height:24)
            root.addSublayer(text)
            root.render(in:ctx)
            try! bitmap.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:dir).appendingPathComponent(id+".png"))
          }
        }
      }
    }
    print("皮肤中心、三组角色、纯输入框、横竖布局、矢量边框和动画时长 ✓")
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.modifierFlags.contains(.command) {
      if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "v",
         panel.isVisible, panel.isLookingUp {
        panel.pasteLookup(NSPasteboard.general.string(forType: .string) ?? "")
        return true
      }
      switch event.charactersIgnoringModifiers {
      case "w", "q": close(); return true
      case "k":
        api.clear_composition(session)
        api.set_property(session, "ice_boundary", UUID().uuidString)
        output.stringValue = ""
        refresh()
        return true
      default: break
      }
    }
    return super.performKeyEquivalent(with: event)
  }

  private func selectExpanded(_ item: ExpandedCandidateItem) -> Bool {
    if item.aiPinyin != nil {
      return panel.insertLookupResult(item, session: session,
                                      insert: { output.stringValue += $0 }, refresh: refresh)
    }
    if let text = item.directCommitText {
      output.stringValue += text
      api.clear_composition(session)
      api.set_property(session, "ice_boundary", UUID().uuidString)
    } else if !api.select_candidate(session, item.globalIndex) {
      return false
    }
    refresh()
    return true
  }

  @objc private func openLookup() {
    panel.position = convertToScreen(composition.frame)
    panel.openLookup(session: session)
  }

  @objc private func openSkins() {
    let gallery = SquirrelSkinGalleryController.shared
    gallery.previewRefresh = { [weak self] in self?.panel.refreshSkin() }
    gallery.showWindow()
  }

  @objc private func openJournal() { WordWindow.shared.show(session) }

  @objc private func openSettings() {
    SquirrelAISettingsController.shared.showWindow()
  }

  override func keyDown(with event: NSEvent) {
    if SquirrelAIConfig.shared.hotkeyPreset.matches(event: event) {
      openLookup()
      return
    }
    if panel.isVisible {
      let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
      if panel.isExpanded {
        if panel.handleGridKey(event, select: selectExpanded) { return }
      } else if event.keyCode == 125 && mods.isEmpty && panel.linear && !panel.vertical,
                panel.expandCandidates(session: session) {
        return
      }
    }
    let char = event.charactersIgnoringModifiers?.first
    let key = SquirrelKeycode.osxKeycodeToRime(keycode: event.keyCode, keychar: char, shift: false, caps: false)
    if !api.process_key(session, Int32(key), 0) {
      api.set_property(session, "ice_boundary", UUID().uuidString)
      if event.keyCode == 51 { output.stringValue = String(output.stringValue.dropLast()) }
      else if let char, char.isASCII && !char.isNewline && char >= " " { output.stringValue.append(char) }
    }
    refresh()
  }

  private func refresh() {
    var commit = RimeCommit.rimeStructInit()
    if api.get_commit(session, &commit) {
      if let text = commit.text {
        let word = String(cString: text)
        output.stringValue += word
        WordJournal.shared.record(word, privateMode: api.get_option(session, "incognito"))
      }
      _ = api.free_commit(&commit)
    }
    var ctx = RimeContext_stdbool.rimeStructInit()
    guard api.get_context(session, &ctx) else { panel.hide(); return }
    defer { _ = api.free_context(&ctx) }
    let preedit = ctx.composition.preedit.map { String(cString: $0) } ?? ""
    composition.stringValue = preedit.isEmpty ? "试试 jixuba 或 haole" : preedit
    guard ctx.menu.num_candidates > 0, isKeyWindow else { panel.hide(); return }
    let items = (0..<Int(ctx.menu.num_candidates)).map { ctx.menu.candidates[$0] }
    panel.position = convertToScreen(composition.frame)
    panel.update(preedit: "", selRange: .empty, caretPos: 0,
                 candidates: items.map { String(cString: $0.text) },
                 comments: items.map { $0.comment.map { String(cString: $0) } ?? "" },
                 labels: [], highlighted: Int(ctx.menu.highlighted_candidate_index),
                 page: Int(ctx.menu.page_no), lastPage: ctx.menu.is_last_page, update: true)
  }

  func windowDidMove(_ notification: Notification) { if session != 0 { refresh() } }
  func windowDidBecomeKey(_ notification: Notification) { refresh() }
  func windowDidResignKey(_ notification: Notification) {
    api.set_property(session, "ice_boundary", UUID().uuidString)
    panel.hide()
  }
  func windowWillClose(_ notification: Notification) { panel.hide(); NSApp.stop(nil) }
}
#endif
