//
//  SquirrelInputController.swift
//  Squirrel
//
//  Created by Leo Liu on 5/7/24.
//

import CoreText
import InputMethodKit

final class SquirrelInputController: IMKInputController {
  private static let keyRollOver = 50
  private static var renderableScalarCache: [UInt32: Bool] = [:]

  /// Bulletproof cached CoreText check to exclude missing-glyph [?] tofu characters,
  /// replacement chars (U+FFFD), PUA, and rare CJK Extension B-I code points (U+20000+)
  /// that render as [?] in macOS fonts or client apps.
  static func hasRenderableGlyphs(for text: String, baseFont: CTFont) -> Bool {
    guard !text.isEmpty else { return false }
    for scalar in text.unicodeScalars {
      let v = scalar.value
      // Reject replacement character, Private Use Areas, and noncharacters
      if v == 0xFFFD || (v >= 0xE000 && v <= 0xF8FF) || v >= 0xF0000 || (v >= 0xFDD0 && v <= 0xFDEF) || (v & 0xFFFE) == 0xFFFE {
        return false
      }
      // Reject supplementary CJK Extension B-I rare ideographs (U+20000..U+3FFFF) that frequently show as [?]
      if v >= 0x20000 && v <= 0x3FFFF {
        return false
      }
      if v < 0x2E80 { continue } // Standard ASCII/Latin/punctuation
      if let cached = renderableScalarCache[v] {
        if !cached { return false }
        continue
      }
      let s = String(scalar)
      let utf16 = Array(s.utf16)
      let fallback = CTFontCreateForString(baseFont, s as CFString, CFRange(location: 0, length: utf16.count))
      let psName = CTFontCopyPostScriptName(fallback) as String
      var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
      let gotGlyphs = CTFontGetGlyphsForCharacters(fallback, utf16, &glyphs, utf16.count)
      let ok = !psName.contains("LastResort") && gotGlyphs && (glyphs.first ?? 0) != 0
      renderableScalarCache[v] = ok
      if !ok { return false }
    }
    return true
  }
  private static var unknownAppCnt: UInt = 0

  private weak var client: IMKTextInput?
  private let rimeAPI: RimeApi_stdbool = rime_get_api_stdbool().pointee
  private var preedit: String = ""
  private var selRange: NSRange = .empty
  private var caretPos: Int = 0
  private var lastModifiers: NSEvent.ModifierFlags = .init()
  private var session: RimeSessionId = 0
  private var schemaId: String = ""
  private var inlinePreedit = false
  private var inlineCandidate = false
  private var chordKeyCodes: [UInt32] = .init(repeating: 0, count: SquirrelInputController.keyRollOver)
  private var chordModifiers: [UInt32] = .init(repeating: 0, count: SquirrelInputController.keyRollOver)
  private var chordKeyCount: Int = 0
  private var chordTimer: Timer?
  private var chordDuration: TimeInterval = 0
  private var currentApp: String = ""
  private var notificationObservers: [NSObjectProtocol] = []

  // swiftlint:disable:next cyclomatic_complexity
  override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
    guard let event = event else { return false }
    let modifiers = event.modifierFlags
    let changes = lastModifiers.symmetricDifference(modifiers)

    // Return true to consume the key event; return false to pass it to the client app.
    var handled = false

    if session == 0 || !rimeAPI.find_session(session) {
      createSession()
      if session == 0 {
        return false
      }
    }

    self.client ?= sender as? IMKTextInput
    if let app = client?.bundleIdentifier(), currentApp != app {
      resetPredictionContext()
      currentApp = app
      updateAppOptions()
    }

    switch event.type {
    case .flagsChanged:
      if NSApp.squirrelAppDelegate.panel?.isLookingUp == true && !changes.contains(.capsLock) {
        lastModifiers = modifiers
        return true
      }
      if lastModifiers == modifiers {
        handled = true
        break
      }
      let rimeModifiers: UInt32 = SquirrelKeycode.osxModifiersToRime(modifiers: modifiers)
      // Some remote desktop tools send flagsChanged with keyCode 0; infer the real modifier key when needed.
      var keyCode = event.keyCode
      if !SquirrelKeycode.modifierKeycodes.contains(keyCode) {
        guard let inferred = SquirrelKeycode.inferModifierKeycode(from: changes) else {
          lastModifiers = modifiers
          rimeUpdate()
          handled = true
          break
        }
        keyCode = inferred
      }
      let rimeKeycode: UInt32 = SquirrelKeycode.osxKeycodeToRime(keycode: keyCode, keychar: nil, shift: false, caps: false)

      if changes.contains(.capsLock) {
        // Caps Lock is handled by macOS system input source switching (TICapsLockLanguageSwitchCapable).
        // Quietly commit any raw English letters and close palettes WITHOUT triggering librime's
        // ascii_mode status bubble popup (eliminates the white panel flash on Caps Lock!).
        if session != 0 {
          if let rawInput = rimeAPI.get_input(session) {
            let rawStr = String(cString: rawInput)
            if !rawStr.isEmpty {
              commit(string: rawStr)
            }
          }
          rimeAPI.clear_composition(session)
          rimeAPI.set_option(session, "ascii_mode", false)
        }
        clearMarkedTextIfNeeded()
        hidePalettes()
        lastModifiers = modifiers
        return false
      }

      // While the expanded multi-row panel is open, swallow pure Shift changes so pressing
      // Shift+Tab to reverse-cycle tabs never triggers Rime's ascii_composer or closes the panel!
      if let panel = NSApp.squirrelAppDelegate.panel, panel.isVisible, panel.isExpanded,
         changes.isSubset(of: [.shift]) {
        lastModifiers = modifiers
        return true
      }

      // Process releases first because some modifier releases arrive with the next keydown.
      var buffer = [(keycode: UInt32, modifier: UInt32)]()
      for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command] where changes.contains(flag) {
        if modifiers.contains(flag) {
          buffer.append((keycode: rimeKeycode, modifier: rimeModifiers))
        } else {
          buffer.insert((keycode: rimeKeycode, modifier: rimeModifiers | kReleaseMask.rawValue), at: 0)
        }
      }
      for (keycode, modifier) in buffer {
        _ = processKey(keycode, modifiers: modifier)
      }

      lastModifiers = modifiers
      rimeUpdate()
      if session != 0 && rimeAPI.get_option(session, "ascii_mode") {
        // Ensure no residual IME markedText ("　") blocks subsequent English typing in Electron/WebViews.
        clearMarkedTextIfNeeded()
        hidePalettes()
      }

    case .keyDown:
      // Obscure on-demand AI rare-character lookup hotkey (default ⌃⌥⇧A, zero interference with normal typing)
      if SquirrelAIConfig.shared.hotkeyPreset.matches(event: event) {
        triggerAILookup()
        return true
      }

      if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "v",
         let panel = NSApp.squirrelAppDelegate.panel, panel.isVisible, panel.isLookingUp {
        panel.pasteLookup(NSPasteboard.general.string(forType: .string) ?? "")
        return true
      }
      // Navigation or editing outside composition breaks adjacency.
      if modifiers.contains(.command) || ([36, 48, 51, 53, 76, 117, 123, 124, 125, 126].contains(event.keyCode)
          && rimeAPI.get_input(session)?.pointee == 0) {
        resetPredictionContext()
      }

      // Let client apps handle Command shortcuts.
      if modifiers.contains(.command) {
        break
      }

      let keyCode = event.keyCode
      let pureModifiers = modifiers.intersection([.command, .control, .option, .shift])

      // Arrow-key, Tab, & shortcut navigation for Expandable Multi-Row Candidate Grid
      if let panel = NSApp.squirrelAppDelegate.panel, panel.isVisible {
        if panel.isExpanded {
          if panel.handleGridKey(event, select: selectExpandedItem) { return true }
        } else if pureModifiers.isEmpty && keyCode == 125 && panel.linear && !panel.vertical {
          // Pressing Down arrow in horizontal single-row mode expands the 2D candidate grid!
          if expandCandidatesFromCurrentContext() {
            return true
          }
        }
      }

      var keyChars = event.charactersIgnoringModifiers
      let capitalModifiers = modifiers.isSubset(of: [.shift, .capsLock])
      if let code = keyChars?.first,
         (capitalModifiers && !code.isLetter) || (!capitalModifiers && !code.isASCII) {
        keyChars = event.characters
      }
      if let char = keyChars?.first {
        let rimeKeycode = SquirrelKeycode.osxKeycodeToRime(keycode: keyCode, keychar: char,
                                                           shift: modifiers.contains(.shift),
                                                           caps: modifiers.contains(.capsLock))
        if rimeKeycode != 0 {
          let rimeModifiers = SquirrelKeycode.osxModifiersToRime(modifiers: modifiers)
          handled = processKey(rimeKeycode, modifiers: rimeModifiers)
          if !handled && rimeAPI.get_option(session, "ascii_mode") {
            // Fast-path passthrough in English mode: clear any stale IME composition so client receives raw English keystrokes cleanly.
            clearMarkedTextIfNeeded()
            return false
          }
          rimeUpdate()
          if handled && !rimeAPI.get_option(session, "ascii_mode"),
             let panel = NSApp.squirrelAppDelegate.panel, panel.isVisible {
            panel.triggerCharacterReaction(keyCode == 51 ? .backspace : .typing)
          }
        }
      }

    default:
      break
    }

    return handled
  }

  func selectCandidate(_ index: Int) -> Bool {
    let success = rimeAPI.select_candidate_on_current_page(session, index)
    if success {
      rimeUpdate()
    }
    return success
  }

  func selectExpandedItem(_ item: ExpandedCandidateItem) -> Bool {
    if item.aiPinyin != nil {
      guard client != nil, let panel = NSApp.squirrelAppDelegate.panel else { return false }
      return panel.insertLookupResult(item, session: session, insert: commit(string:), refresh: { rimeUpdate() })
    }
    if let directText = item.directCommitText {
      commit(string: directText)
      if session != 0 { rimeAPI.clear_composition(session) }
      return true
    }
    return selectGlobalCandidate(item.globalIndex)
  }

  func selectGlobalCandidate(_ globalIndex: Int) -> Bool {
    guard session != 0 else { return false }
    let success = rimeAPI.select_candidate(session, globalIndex)
    if success {
      rimeUpdate()
    }
    return success
  }

  func toggleExpandedCandidates() {
    guard let panel = NSApp.squirrelAppDelegate.panel else { return }
    if panel.isExpanded {
      panel.exitExpandedMode()
    } else {
      _ = expandCandidatesFromCurrentContext()
    }
  }

  func expandCandidatesFromCurrentContext() -> Bool {
    NSApp.squirrelAppDelegate.panel?.expandCandidates(session: session) ?? false
  }

  // swiftlint:disable:next identifier_name
  func page(up: Bool) -> Bool {
    var handled = false
    handled = rimeAPI.change_page(session, up)
    if handled {
      rimeUpdate()
    }
    return handled
  }

  func moveCaret(forward: Bool) -> Bool {
    let currentCaretPos = rimeAPI.get_caret_pos(session)
    guard let input = rimeAPI.get_input(session) else { return false }
    if forward {
      if currentCaretPos <= 0 {
        return false
      }
      rimeAPI.set_caret_pos(session, currentCaretPos - 1)
    } else {
      let inputStr = String(cString: input)
      if currentCaretPos >= inputStr.utf8.count {
        return false
      }
      rimeAPI.set_caret_pos(session, currentCaretPos + 1)
    }
    rimeUpdate()
    return true
  }

  override func recognizedEvents(_ sender: Any!) -> Int {
    return Int(NSEvent.EventTypeMask.Element(arrayLiteral: .keyDown, .flagsChanged).rawValue)
  }

  override func activateServer(_ sender: Any!) {
    self.client ?= sender as? IMKTextInput
    var keyboardLayout = NSApp.squirrelAppDelegate.config?.getString("keyboard_layout") ?? ""
    if keyboardLayout == "last" || keyboardLayout == "" {
      keyboardLayout = ""
    } else if keyboardLayout == "default" {
      keyboardLayout = "com.apple.keylayout.ABC"
    } else if !keyboardLayout.hasPrefix("com.apple.keylayout.") {
      keyboardLayout = "com.apple.keylayout.\(keyboardLayout)"
    }
    if keyboardLayout != "" {
      client?.overrideKeyboard(withKeyboardNamed: keyboardLayout)
    }
    // Activation delivers no flagsChanged event, and NSEvent.modifierFlags
    // only reflects this process's own event stream, so lastModifiers may
    // disagree with the actual Caps Lock state by now. Seed it from the
    // session-wide hardware state; otherwise the next Caps Lock press can
    // compare equal to the stale lastModifiers and be dropped by the
    // early-return in handle().
    if CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift) {
      lastModifiers.insert(.capsLock)
    } else {
      lastModifiers.remove(.capsLock)
    }
    preedit = ""
    if let pendingAI = SquirrelAILookupController.consumePendingCommitText(), !pendingAI.isEmpty {
      DispatchQueue.main.async { [weak self] in
        self?.commit(string: pendingAI)
      }
    }
    if session != 0 {
      SquirrelWebHub.shared.activeSession = session
      let state = rimeAPI.get_option(session, "ascii_mode")
      let label = rimeAPI.get_state_label_abbreviated(session, "ascii_mode", state, true).asString
      NSApp.squirrelAppDelegate.updateStatusIcon(asciiMode: state, schemaLabel: label)
    }
  }

  override init!(server: IMKServer!, delegate: Any!, client: Any!) {
    self.client = client as? IMKTextInput
    super.init(server: server, delegate: delegate, client: client)
    createSession()

    notificationObservers.append(NotificationCenter.default.addObserver(
      forName: .init("SquirrelSetASCIIModeNotification"),
      object: nil,
      queue: nil
    ) { [weak self] notification in
      self?.handleASCIIModeToggle(notification)
    })

    notificationObservers.append(NotificationCenter.default.addObserver(
      forName: .init("SquirrelReportASCIIModeNotification"),
      object: nil,
      queue: nil
    ) { [weak self] notification in
      self?.reportASCIIMode(notification)
    })
  }

  private func resetPredictionContext() {
    if session != 0 { rimeAPI.set_property(session, "ice_boundary", UUID().uuidString) }
  }

  override func deactivateServer(_ sender: Any!) {
    resetPredictionContext()
    hidePalettes()
    commitComposition(sender)
    client = nil
  }

  override func hidePalettes() {
    NSApp.squirrelAppDelegate.panel?.hide()
    super.hidePalettes()
  }

  override func commitComposition(_ sender: Any!) {
    self.client ?= sender as? IMKTextInput
    if session != 0 {
      if let input = rimeAPI.get_input(session) {
        let raw = String(cString: input)
        if !raw.isEmpty {
          commit(string: raw)
        }
        rimeAPI.clear_composition(session)
      }
    }
  }

  override func menu() -> NSMenu! {
    let menu = NSMenu()

    let controlCenter = NSMenuItem(title: "打开原字控制中心…", action: #selector(openControlCenter), keyEquivalent: "")
    controlCenter.target = self
    menu.addItem(controlCenter)

    let skins = NSApp.squirrelAppDelegate.availableSkins()
    if !skins.isEmpty {
      let currentID = SquirrelSkinManager.shared.selectedSkinID ?? skins.first?.id
      let currentName = skins.first(where: { $0.id == currentID })?.name ?? ""
      let galleryTitle = currentName.isEmpty ? "切换皮肤…" : "切换皮肤…（\(currentName)）"
      let openGallery = NSMenuItem(title: galleryTitle, action: #selector(openSkinGallery), keyEquivalent: "")
      openGallery.target = self
      menu.addItem(openGallery)
    }

    menu.addItem(NSMenuItem.separator())

    let aiShortcut = SquirrelAIConfig.shared.hotkeyPreset.shortDisplay
    let aiLookupTitle = aiShortcut == "无快捷键" ? "AI 找字…" : "AI 找字…（\(aiShortcut)）"
    let aiLookupItem = NSMenuItem(title: aiLookupTitle, action: #selector(openAILookupAction), keyEquivalent: "")
    aiLookupItem.target = self
    menu.addItem(aiLookupItem)

    let aiSettingsItem = NSMenuItem(title: "AI 找字设置…", action: #selector(openAISettingsAction), keyEquivalent: "")
    aiSettingsItem.target = self
    menu.addItem(aiSettingsItem)

    return menu
  }

  @objc func openControlCenter() {
    SquirrelWebHub.shared.openInBrowser(section: "words", session: session)
  }

  @objc func openSkinGallery() {
    SquirrelWebHub.shared.openInBrowser(section: "skins", session: session)
  }

  func triggerAILookup() {
    guard let panel = NSApp.squirrelAppDelegate.panel, session != 0, let client else {
      NSApp.squirrelAppDelegate.openAILookup()
      return
    }
    panel.inputController = self
    if !panel.isVisible {
      var rect = NSRect.zero
      client.attributes(forCharacterIndex: 0, lineHeightRectangle: &rect)
      panel.position = rect
    }
    panel.openLookup(session: session)
  }

  @objc func openAILookupAction() {
    triggerAILookup()
  }

  @MainActor @objc func openWordJournal() {
    SquirrelWebHub.shared.openInBrowser(section: "words", session: session)
  }

  @objc func openVirtualKeyboard() {
    SquirrelWebHub.shared.openInBrowser(section: "keyboard", session: session)
  }

  @objc func openStorageOverview() {
    SquirrelWebHub.shared.openInBrowser(section: "storage", session: session)
  }

  @objc func openAISettingsAction() {
    NSApp.squirrelAppDelegate.openAISettings()
  }

  @objc func randomizeSkinAction() {
    NSApp.squirrelAppDelegate.randomizeSkin()
  }

  @objc func toggleRandomSkinAction() {
    NSApp.squirrelAppDelegate.toggleRandomSkin()
  }

  @objc func toggleInteractiveMoodAction() {
    NSApp.squirrelAppDelegate.toggleInteractiveMood()
  }

  @objc func deploy() {
    NSApp.squirrelAppDelegate.deploy()
  }

  @objc func syncUserData() {
    NSApp.squirrelAppDelegate.syncUserData()
  }

  @objc func openLogFolder() {
    NSApp.squirrelAppDelegate.openLogFolder()
  }

  @objc func openRimeFolder() {
    NSApp.squirrelAppDelegate.openRimeFolder()
  }

  @objc func checkForUpdates() {
    NSApp.squirrelAppDelegate.checkForUpdates()
  }

  @objc func openWiki() {
    NSApp.squirrelAppDelegate.openWiki()
  }

  private(set) var specialCommentIndices: [ReservedPropertyKey: Set<Int>] = [:]

  func handleReservedProperty(key rawKey: String, value rawValue: String, for sessionId: RimeSessionId) throws(ReservedPropertyError) {
    guard session == sessionId, session != 0, rimeAPI.find_session(session) else { return }
    guard let key = ReservedPropertyKey(rawValue: rawKey) else { throw .unknownInput(rawKey) }
    let parsed = try ReservedPropertyValue.parse(rawValue)
    switch key {
    case .commentHighlight:
      specialCommentIndices[.commentHighlight] = try parsed.indices()
    case .commentWarning:
      specialCommentIndices[.commentWarning] = try parsed.indices()
    case .refreshUI:
      rimeUpdate(clearReservedComments: false)
    }
  }

  deinit {
    for obs in notificationObservers {
      NotificationCenter.default.removeObserver(obs)
    }
    notificationObservers.removeAll()
    destroySession()
  }
}

private extension SquirrelInputController {

  func onChordTimer(_: Timer) {
    var processedKeys = false
    if chordKeyCount > 0 && session != 0 {
      // Chord typing releases are synthesized after the configured timeout.
      for i in 0..<chordKeyCount {
        let handled = rimeAPI.process_key(session, Int32(chordKeyCodes[i]), Int32(chordModifiers[i] | kReleaseMask.rawValue))
        if handled {
          processedKeys = true
        }
      }
    }
    clearChord()
    if processedKeys {
      rimeUpdate()
    }
  }

  func updateChord(keycode: UInt32, modifiers: UInt32) {
    for i in 0..<chordKeyCount where chordKeyCodes[i] == keycode {
      return
    }
    if chordKeyCount >= Self.keyRollOver {
      return
    }
    chordKeyCodes[chordKeyCount] = keycode
    chordModifiers[chordKeyCount] = modifiers
    chordKeyCount += 1
    if let timer = chordTimer, timer.isValid {
      timer.invalidate()
    }
    chordDuration = 0.1
    if let duration = NSApp.squirrelAppDelegate.config?.getDouble("chord_duration"), duration > 0 {
      chordDuration = duration
    }
    chordTimer = Timer.scheduledTimer(withTimeInterval: chordDuration, repeats: false, block: onChordTimer)
  }

  func clearChord() {
    chordKeyCount = 0
    if let timer = chordTimer {
      if timer.isValid {
        timer.invalidate()
      }
      chordTimer = nil
    }
  }

  func createSession() {
    let app = client?.bundleIdentifier() ?? {
      SquirrelInputController.unknownAppCnt &+= 1
      return "UnknownApp\(SquirrelInputController.unknownAppCnt)"
    }()
    print("createSession: \(app)")
    currentApp = app
    session = rimeAPI.create_session()
    schemaId = ""

    if session != 0 {
      rimeAPI.set_option(session, "soft_cursor", false)
      updateAppOptions()
    }
  }

  func updateAppOptions() {
    if currentApp == "" {
      return
    }
    if let appOptions = NSApp.squirrelAppDelegate.config?.getAppOptions(currentApp) {
      for (key, value) in appOptions {
        print("set app option: \(key) = \(value)")
        rimeAPI.set_option(session, key, value)
      }
    }
    if let reportBundleID = NSApp.squirrelAppDelegate.config?.getBool("unsafe/report_bundleid"), reportBundleID {
      currentApp.withCString { name in
        rimeAPI.set_property(session, "client_app", name)
      }
    }
  }

  func destroySession() {
    if session != 0 {
      _ = rimeAPI.destroy_session(session)
      session = 0
    }
    clearChord()
  }

  func processKey(_ rimeKeycode: UInt32, modifiers rimeModifiers: UInt32) -> Bool {
    if let panel = NSApp.squirrelAppDelegate.panel {
      if panel.linear != rimeAPI.get_option(session, "_linear") {
        rimeAPI.set_option(session, "_linear", panel.linear)
      }
      if panel.vertical != rimeAPI.get_option(session, "_vertical") {
        rimeAPI.set_option(session, "_vertical", panel.vertical)
      }
    }

    let handled = rimeAPI.process_key(session, Int32(rimeKeycode), Int32(rimeModifiers))

    if !handled {
      let isVimBackInCommandMode = rimeKeycode == XK_Escape || ((rimeModifiers & kControlMask.rawValue != 0) && (rimeKeycode == XK_c || rimeKeycode == XK_C || rimeKeycode == XK_bracketleft))
      if isVimBackInCommandMode && rimeAPI.get_option(session, "vim_mode") &&
          !rimeAPI.get_option(session, "ascii_mode") {
        rimeAPI.set_option(session, "ascii_mode", true)
      }
    } else {
      let isChordingKey = switch Int32(rimeKeycode) {
      case XK_space...XK_asciitilde, XK_Control_L, XK_Control_R, XK_Alt_L, XK_Alt_R, XK_Shift_L, XK_Shift_R:
        true
      default:
        false
      }
      if isChordingKey && rimeAPI.get_option(session, "_chord_typing") {
        updateChord(keycode: rimeKeycode, modifiers: rimeModifiers)
      } else if (rimeModifiers & kReleaseMask.rawValue) == 0 {
        clearChord()
      }
    }

    return handled
  }

  func rimeConsumeCommittedText() {
    var commitText = RimeCommit.rimeStructInit()
    if rimeAPI.get_commit(session, &commitText) {
      if let text = commitText.text {
        let str = String(cString: text)
        WordJournal.shared.record(str, privateMode: rimeAPI.get_option(session, "incognito"))
        if !str.isEmpty {
          SquirrelSkinManager.shared.recordCommit()
          if let panel = NSApp.squirrelAppDelegate.panel, panel.isVisible {
            panel.triggerCharacterReaction(.commit)
          }
        }
        commit(string: str)
      }
      _ = rimeAPI.free_commit(&commitText)
    }
  }

  // Preserve reserved comment marks when librime requests a UI-only refresh.
  func rimeUpdate(clearReservedComments: Bool = true) {
    if NSApp.squirrelAppDelegate.panel?.isLookingUp == true { return }
    if clearReservedComments {
      specialCommentIndices = [:]
    }
    rimeConsumeCommittedText()

    var status = RimeStatus_stdbool.rimeStructInit()
    if rimeAPI.get_status(session, &status) {
      // swiftlint:disable:next identifier_name
      if let schema_id = status.schema_id, schemaId == "" || schemaId != String(cString: schema_id) {
        schemaId = String(cString: schema_id)
        NSApp.squirrelAppDelegate.loadSettings(for: schemaId)
        if let panel = NSApp.squirrelAppDelegate.panel {
          inlinePreedit = (panel.inlinePreedit && !rimeAPI.get_option(session, "no_inline")) || rimeAPI.get_option(session, "inline")
          inlineCandidate = panel.inlineCandidate && !rimeAPI.get_option(session, "no_inline")
          // Disable Rime's soft_cursor ("‸") symbol inside the candidate panel.
          rimeAPI.set_option(session, "soft_cursor", false)
        }
      }
      _ = rimeAPI.free_status(&status)
    }

    var ctx = RimeContext_stdbool.rimeStructInit()
    if rimeAPI.get_context(session, &ctx) {
      let preedit = ctx.composition.preedit.map({ String(cString: $0) }) ?? ""

      let start = String.Index(preedit.utf8.index(preedit.utf8.startIndex, offsetBy: Int(ctx.composition.sel_start)), within: preedit) ?? preedit.startIndex
      let end = String.Index(preedit.utf8.index(preedit.utf8.startIndex, offsetBy: Int(ctx.composition.sel_end)), within: preedit) ?? preedit.startIndex
      let caretPos = String.Index(preedit.utf8.index(preedit.utf8.startIndex, offsetBy: Int(ctx.composition.cursor_pos)), within: preedit) ?? preedit.startIndex

      if inlineCandidate {
        var candidatePreview = ctx.commit_text_preview.map { String(cString: $0) } ?? ""
        let endOfCandidatePreview = candidatePreview.endIndex
        if inlinePreedit {
          // 左移光標後的情形：
          // preedit:             ^已選某些字[xiang zuo yi dong]|guangbiao$
          // commit_text_preview: ^已選某些字向左移動$
          // candidate_preview:   ^已選某些字[向左移動]|guangbiao$
          // 繼續翻頁至指定更短字詞的情形：
          // preedit:             ^已選某些字[xiang zuo]yidong|guangbiao$
          // commit_text_preview: ^已選某些字向左yidong$
          // candidate_preview:   ^已選某些字[向左]yidong|guangbiao$
          // 光標移至當前段落最左端的情形：
          // preedit:             ^已選某些字|[xiang zuo yi dong guang biao]$
          // commit_text_preview: ^已選某些字向左移動光標$
          // candidate_preview:   ^已選某些字|[向左移動光標]$
          // 討論：
          // preedit 與 commit_text_preview 中“已選某些字”部分一致
          // 因此，選中範圍即正在翻譯的碼段“向左移動”中，兩者的 start 值一致
          // 光標位置的範圍是 start ..= endOfCandidatePreview
          if caretPos >= end && caretPos < preedit.endIndex {
            // 從 preedit 截取光標後未翻譯的編碼“guangbiao”
            candidatePreview += preedit[caretPos...]
          }
        } else {
          // 翻頁至指定更短字詞的情形：
          // preedit:             ^已選某些字[xiang zuo]yidong|guangbiao$
          // commit_text_preview: ^已選某些字向左yidongguangbiao$
          // candidate_preview:   ^已選某些字[向左???]|$
          // 光標移至當前段落最左端，繼續翻頁至指定更短字詞的情形：
          // preedit:             ^已選某些字|[xiang zuo]yidongguangbiao$
          // commit_text_preview: ^已選某些字向左yidongguangbiao$
          // candidate_preview:   ^已選某些字|[向左]???$
          // FIXME: add librime APIs to support preview candidate without remaining code.
        }
        // preedit can contain additional prompt text before start:
        // ^(prompt)[selection]$
        let start = min(start, candidatePreview.endIndex)
        let caretPos = caretPos <= start ? caretPos : endOfCandidatePreview
        show(preedit: candidatePreview,
             selRange: NSRange(location: start.utf16Offset(in: candidatePreview),
                               length: candidatePreview.utf16.distance(from: start, to: candidatePreview.endIndex)),
             caretPos: caretPos.utf16Offset(in: candidatePreview))
      } else {
        if inlinePreedit {
          show(preedit: preedit, selRange: NSRange(location: start.utf16Offset(in: preedit), length: preedit.utf16.distance(from: start, to: end)), caretPos: caretPos.utf16Offset(in: preedit))
        } else {
          // Use a full-width space placeholder to prevent iTerm2 from echoing raw preedit;
          // half-width placeholders make the Chinese composition baseline unstable.
          show(preedit: preedit.isEmpty ? "" : "　", selRange: NSRange(location: 0, length: 0), caretPos: 0)
        }
      }

      let numCandidates = Int(ctx.menu.num_candidates)
      var candidates = [String]()
      var comments = [String]()
      for i in 0..<numCandidates {
        let candidate = ctx.menu.candidates[i]
        candidates.append(candidate.text.map { String(cString: $0) } ?? "")
        comments.append(candidate.comment.map { String(cString: $0) } ?? "")
      }
      var labels = [String]()
      // swiftlint:disable identifier_name
      if let select_keys = ctx.menu.select_keys {
        labels = String(cString: select_keys).map { String($0) }
      } else if let select_labels = ctx.select_labels {
        let pageSize = Int(ctx.menu.page_size)
        for i in 0..<pageSize {
          labels.append(select_labels[i].map { String(cString: $0) } ?? "")
        }
      }
      // swiftlint:enable identifier_name
      let page = Int(ctx.menu.page_no)
      let lastPage = ctx.menu.is_last_page

      let panelPreedit = inlinePreedit ? "" : preedit.replacingOccurrences(of: "‸", with: "")
      let selRange = NSRange(location: start.utf16Offset(in: preedit), length: preedit.utf16.distance(from: start, to: end))
      let clampedSel = NSRange(
        location: min(selRange.location, panelPreedit.utf16.count),
        length: max(0, min(selRange.length, panelPreedit.utf16.count - min(selRange.location, panelPreedit.utf16.count)))
      )
      let clampedCaret = min(caretPos.utf16Offset(in: preedit), panelPreedit.utf16.count)
      showPanel(preedit: panelPreedit, selRange: clampedSel, caretPos: clampedCaret,
                candidates: candidates, comments: comments, labels: labels, highlighted: Int(ctx.menu.highlighted_candidate_index),
                page: page, lastPage: lastPage)
      _ = rimeAPI.free_context(&ctx)
    } else {
      hidePalettes()
    }
  }

  func commit(string: String) {
    guard let client = client else { return }

    let forceMarkedText =
      session != 0 &&
      rimeAPI.get_option(session, "force_marked_text_for_direct_commit")

    // Direct commits such as full-width punctuation do not necessarily have an
    // active marked-text phase. Some NSTextInputClient implementations require
    // one before accepting insertText.
    if forceMarkedText && preedit.isEmpty && !string.isEmpty {
      let markedText = NSMutableAttributedString(string: string)
      client.setMarkedText(
        markedText,
        selectionRange: NSRange(location: markedText.length, length: 0),
        replacementRange: .empty
      )
    }

    client.insertText(string, replacementRange: .empty)
    preedit = ""
    caretPos = 0
    selRange = .empty
    hidePalettes()
  }

  private func clearMarkedTextIfNeeded() {
    if !preedit.isEmpty {
      // Plain empty NSString (without NSMarkedClauseSegment attributes) cleanly exits IME composition in AppKit/Electron/WebViews.
      client?.setMarkedText("" as NSString, selectionRange: NSRange(location: 0, length: 0), replacementRange: .empty)
      preedit = ""
      caretPos = 0
      selRange = .empty
    }
  }

  func show(preedit: String, selRange: NSRange, caretPos: Int) {
    guard let client = client else { return }
    if self.preedit == preedit && self.caretPos == caretPos && self.selRange == selRange {
      return
    }

    self.preedit = preedit
    self.caretPos = caretPos
    self.selRange = selRange

    if preedit.isEmpty {
      // Plain empty NSString (without NSMarkedClauseSegment attributes) triggers unmarkText() in client editors.
      client.setMarkedText("" as NSString, selectionRange: NSRange(location: 0, length: 0), replacementRange: .empty)
      return
    }

    let start = selRange.location
    let attrString = NSMutableAttributedString(string: preedit)
    if start > 0 {
      let attrs = mark(forStyle: kTSMHiliteConvertedText, at: NSRange(location: 0, length: start))! as! [NSAttributedString.Key: Any]
      attrString.setAttributes(attrs, range: NSRange(location: 0, length: start))
    }
    let remainingRange = NSRange(location: start, length: preedit.utf16.count - start)
    let attrs = mark(forStyle: kTSMHiliteSelectedRawText, at: remainingRange)! as! [NSAttributedString.Key: Any]
    attrString.setAttributes(attrs, range: remainingRange)
    client.setMarkedText(attrString, selectionRange: NSRange(location: caretPos, length: 0), replacementRange: .empty)
  }

  // swiftlint:disable:next function_parameter_count
  func showPanel(preedit: String, selRange: NSRange, caretPos: Int, candidates: [String], comments: [String], labels: [String], highlighted: Int, page: Int, lastPage: Bool) {
    guard let client = client else { return }
    var inputPos = NSRect()
    client.attributes(forCharacterIndex: 0, lineHeightRectangle: &inputPos)
    // Normalize oversized multi-line chat box rectangles (e.g. Electron / IM clients reporting entire textarea height).
    if inputPos.height > 36 {
      let sel = client.selectedRange()
      if sel.location != NSNotFound {
        let caretRect = client.firstRect(forCharacterRange: NSRange(location: sel.location, length: 0), actualRange: nil)
        if caretRect.height > 0 && caretRect.height <= 36 && (caretRect.origin.x != 0 || caretRect.origin.y != 0) {
          inputPos = caretRect
        }
      }
      if inputPos.height > 36 {
        inputPos = NSRect(x: inputPos.minX, y: inputPos.maxY - 24, width: inputPos.width, height: 24)
      }
    }
    if let panel = NSApp.squirrelAppDelegate.panel {
      panel.position = inputPos
      panel.inputController = self
      panel.update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels,
                   highlighted: highlighted, page: page, lastPage: lastPage, update: true)
    }
  }

  private func handleASCIIModeToggle(_ notification: Notification) {
    guard let enableASCII = notification.object as? Bool else { return }
    guard session != 0 && rimeAPI.find_session(session) else { return }

    rimeAPI.set_option(session, "ascii_mode", enableASCII)
    rimeUpdate()
  }

  private func reportASCIIMode(_: Notification) {
    guard client != nil else { return }
    guard session != 0 && rimeAPI.find_session(session) else { return }

    let isASCIIMode = rimeAPI.get_option(session, "ascii_mode")
    let status = isASCIIMode ? "ascii" : "nascii"

    DistributedNotificationCenter.default().postNotificationName(
      .init("SquirrelASCIIModeResponse"),
      object: status
    )
  }

}
