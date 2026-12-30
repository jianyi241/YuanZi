//
//  InputSource.swift
//  Squirrel
//
//  Created by Leo Liu on 5/10/24.
//

import Foundation
import InputMethodKit

@_silgen_name("TISEnableInputSourceWithOptions")
private func TISEnableInputSourceWithOptions(_ source: TISInputSource, _ options: Int) -> OSStatus

final class SquirrelInstaller {
  static let bundleID = "im.rime.inputmethod.Squirrel"
  // Bit 1 instructs HIToolbox's TSMEnableInputSourceWithOptions to directly invoke
  // _TSMSetInputSourceEnabled (persisting into com.apple.inputsources) instead of
  // redirecting third-party input methods to System Settings via AppleEvent.
  private static let directEnableOptions = 2

  enum InputMode: String, CaseIterable {
    static let primary = Self.hans
    case hans = "im.rime.inputmethod.Squirrel.Hans"
    case hant = "im.rime.inputmethod.Squirrel.Hant"
  }

  private func loadInputSources(includeAllInstalled: Bool = true) -> [String: TISInputSource] {
    var map = [String: TISInputSource]()
    guard let listRef = TISCreateInputSourceList(nil, includeAllInstalled)?.takeRetainedValue(),
          let sourceList = listRef as? [TISInputSource] else {
      return map
    }
    for inputSource in sourceList {
      let sourceIDRef = TISGetInputSourceProperty(inputSource, kTISPropertyInputSourceID)
      guard let sourceID = unsafeBitCast(sourceIDRef, to: CFString?.self) as String? else { continue }
      map[sourceID] = inputSource
    }
    return map
  }

  private func persistedState() -> (hasParent: Bool, modes: Set<InputMode>) {
    var hasParent = false
    var modes = Set<InputMode>()
    let domains: [(String, String)] = [
      ("com.apple.inputsources", "AppleEnabledThirdPartyInputSources"),
      ("com.apple.HIToolbox", "AppleEnabledInputSources"),
    ]
    for (domain, key) in domains {
      guard let items = UserDefaults(suiteName: domain)?.array(forKey: key) as? [[String: Any]] else {
        continue
      }
      for item in items {
        guard (item["Bundle ID"] as? String) == Self.bundleID else { continue }
        let kind = item["InputSourceKind"] as? String
        if kind == "Keyboard Input Method" {
          hasParent = true
        } else if kind == "Input Mode",
                  let modeStr = item["Input Mode"] as? String,
                  let mode = InputMode(rawValue: modeStr) {
          modes.insert(mode)
        }
      }
    }
    return (hasParent, modes)
  }

  func enabledModes() -> [InputMode] {
    let persisted = persistedState()
    guard persisted.hasParent else { return [] }
    let activeSources = loadInputSources(includeAllInstalled: false)
    var enabled = Set<InputMode>()
    for mode in InputMode.allCases where persisted.modes.contains(mode) {
      if let src = activeSources[mode.rawValue],
         getBool(for: src, key: kTISPropertyInputSourceIsEnabled) == true {
        enabled.insert(mode)
      }
    }
    return Array(enabled)
  }

  enum SourceHealth: String {
    case notConfigured, unavailable, missing, inactive, ready

    static func assess(parent: Bool, expected: Set<InputMode>, installed: Set<String>,
                       selectable: Set<String>) -> Self {
      guard parent, !expected.isEmpty else { return .notConfigured }
      // A failed enumeration is not evidence that the IME disappeared.
      guard !installed.isEmpty, !selectable.isEmpty else { return .unavailable }
      let ids = Set(InputMode.allCases.map { $0.rawValue }).union([SquirrelInstaller.bundleID])
      if installed.isDisjoint(with: ids) && selectable.isDisjoint(with: ids) { return .missing }
      return expected.allSatisfy { selectable.contains($0.rawValue) } ? .ready : .inactive
    }
  }

  // Never register, enable or select while taking a diagnostic snapshot.
  func sourceHealth() -> SourceHealth {
    let stored = persistedState()
    let installed = loadInputSources()
    let live = loadInputSources(includeAllInstalled: false)
    let selectable = live.filter {
      getBool(for: $0.value, key: kTISPropertyInputSourceIsEnabled) == true &&
      getBool(for: $0.value, key: kTISPropertyInputSourceIsSelectCapable) == true
    }
    return SourceHealth.assess(parent: stored.hasParent, expected: stored.modes,
                               installed: Set(installed.keys), selectable: Set(selectable.keys))
  }

  func register() {
    // Always re-register: on upgrade this makes TIS rebuild IntlDataCache and re-read Info.plist
    // (menu icon, localized names), avoiding stale caches until logout.
    let status = TISRegisterInputSource(SquirrelApp.appDir as CFURL)
    print("TISRegisterInputSource status=\(status)")
  }

  func enable(modes: [InputMode] = []) {
    TISRegisterInputSource(SquirrelApp.appDir as CFURL)
    let persisted = persistedState()
    let currentlyActive = Set(enabledModes())
    if modes.isEmpty && persisted.hasParent && !currentlyActive.isEmpty {
      print("User already enabled Squirrel method(s): \(currentlyActive.map(\.rawValue))")
      return
    }

    let modesToEnable: [InputMode]
    if !modes.isEmpty {
      modesToEnable = modes
    } else if !persisted.modes.isEmpty {
      modesToEnable = Array(persisted.modes)
    } else {
      modesToEnable = [.primary]
    }

    // Info.plist sets tsInputModeDefaultStateKey = true on .Hans, which causes HIToolbox's
    // in-memory IsEnabled property to read true even when Squirrel is absent from
    // com.apple.inputsources, making islSetInputSourceEnabled short-circuit without saving.
    // Disabling parent + target modes first forces an actual 0 -> 1 transition and preference write.
    var allSources = loadInputSources(includeAllInstalled: true)
    if !persisted.hasParent {
      for mode in InputMode.allCases {
        if let src = allSources[mode.rawValue] {
          _ = TISDisableInputSource(src)
        }
      }
      if let parent = allSources[Self.bundleID] {
        _ = TISDisableInputSource(parent)
      }
      allSources = loadInputSources(includeAllInstalled: true)
    }

    if let parent = allSources[Self.bundleID] {
      let err = TISEnableInputSourceWithOptions(parent, Self.directEnableOptions)
      print("Enable parent \(err == noErr ? "succeeds" : "fails (\(err))") for \(Self.bundleID)")
    }

    for mode in modesToEnable {
      allSources = loadInputSources(includeAllInstalled: true)
      guard let src = allSources[mode.rawValue] else { continue }
      if !persistedState().modes.contains(mode) &&
          getBool(for: src, key: kTISPropertyInputSourceIsEnabled) == true {
        _ = TISDisableInputSource(src)
      }
      if let refreshed = loadInputSources(includeAllInstalled: true)[mode.rawValue] {
        let err = TISEnableInputSourceWithOptions(refreshed, Self.directEnableOptions)
        print("Enable \(err == noErr ? "succeeds" : "fails (\(err))") for input source: \(mode.rawValue)")
      }
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.15))
  }

  func select(mode: InputMode? = nil) {
    let modeToSelect = mode ?? .primary
    if !enabledModes().contains(modeToSelect) {
      enable(modes: [modeToSelect])
    }
    let activeSources = loadInputSources(includeAllInstalled: false)
    let fallbackSources = activeSources[modeToSelect.rawValue] == nil ? loadInputSources(includeAllInstalled: true) : activeSources
    guard let inputSource = fallbackSources[modeToSelect.rawValue] else {
      print("Failed to find \(modeToSelect.rawValue) for selection")
      return
    }
    let enabled = getBool(for: inputSource, key: kTISPropertyInputSourceIsEnabled) ?? false
    let selectable = getBool(for: inputSource, key: kTISPropertyInputSourceIsSelectCapable) ?? false
    let selected = getBool(for: inputSource, key: kTISPropertyInputSourceIsSelected) ?? false
    if enabled && selectable {
      if !selected {
        let error = TISSelectInputSource(inputSource)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        print("Selection \(error == noErr ? "succeeds" : "fails (\(error))") for input source: \(modeToSelect.rawValue)")
      } else {
        print("Already selected: \(modeToSelect.rawValue)")
      }
    } else {
      print("Failed to select \(modeToSelect.rawValue) (enabled=\(enabled), selectable=\(selectable))")
    }
  }

  static func currentInputSourceID() -> String? {
    let source = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
    let idRef = TISGetInputSourceProperty(source, kTISPropertyInputSourceID)
    return unsafeBitCast(idRef, to: CFString?.self) as String?
  }

  func disable(modes: [InputMode] = []) {
    let modesToDisable = modes.isEmpty ? InputMode.allCases : modes
    for (mode, inputSource) in getInputSource(modes: modesToDisable) {
      if let enabled = getBool(for: inputSource, key: kTISPropertyInputSourceIsEnabled), enabled {
        let error = TISDisableInputSource(inputSource)
        print("Disable \(error == noErr ? "succeeds" : "fails") for input source: \(mode.rawValue)")
      }
    }
  }

  private func getInputSource(modes: [InputMode]) -> [InputMode: TISInputSource] {
    let currentSources = loadInputSources()
    var matchingSources = [InputMode: TISInputSource]()
    for mode in modes {
      if let inputSource = currentSources[mode.rawValue] {
        matchingSources[mode] = inputSource
      }
    }
    return matchingSources
  }

  private func getBool(for inputSource: TISInputSource, key: CFString!) -> Bool? {
    let enabledRef = TISGetInputSourceProperty(inputSource, key)
    guard let enabled = unsafeBitCast(enabledRef, to: CFBoolean?.self) else { return nil }
    return CFBooleanGetValue(enabled)
  }
}

// Main-thread, event-driven + ultra-lightweight 30s watchdog to self-heal macOS 26.x
// `com.apple.hiservices-xpcservice` silent restarts that drop third-party TIS registrations.
// Never re-enables Squirrel if the user intentionally removed it in System Settings.
final class InputSourceMonitor: NSObject {
  typealias Health = SquirrelInstaller.SourceHealth
  private var pending: DispatchWorkItem?
  private var watchdogTimer: DispatchSourceTimer?
  private var last: Health?
  private var lastRepairTime: TimeInterval = 0
  private static let repairCooldown: TimeInterval = 15

  static func shouldRecover(_ state: Health, autoHealEnabled: Bool, cooldownElapsed: Bool) -> Bool {
    autoHealEnabled && cooldownElapsed && (state == .missing || state == .inactive)
  }

  /// Manual or automatic repair: re-register bundle with TIS and re-enable persisted modes.
  /// Never re-adds Squirrel if the user intentionally removed it from System Settings.
  @discardableResult
  static func repairIfPersisted(force: Bool = false) -> Health {
    let installer = SquirrelInstaller()
    let before = installer.sourceHealth()
    if !force && before == .notConfigured {
      return before
    }
    installer.register()
    let mid = installer.sourceHealth()
    if mid != .ready && (before != .notConfigured || force) {
      installer.enable()
    }
    let after = installer.sourceHealth()
    NSLog("Yuanzi input source repair: %@ -> %@", before.rawValue, after.rawValue)
    return after
  }

  func start() {
    #if !SQUIRREL_SANDBOX
    guard Bundle.main.bundleIdentifier == SquirrelInstaller.bundleID,
          Bundle.main.bundleURL.path == SquirrelApp.appDir.path else { return }
    for key in [kTISNotifyEnabledKeyboardInputSourcesChanged as String,
                kTISNotifySelectedKeyboardInputSourceChanged as String] {
      DistributedNotificationCenter.default().addObserver(self, selector: #selector(changed(_:)),
        name: .init(key), object: nil, suspensionBehavior: .deliverImmediately)
    }
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wokeUp(_:)),
      name: NSWorkspace.didWakeNotification, object: nil)

    // Ultra-lightweight 30s watchdog (5s leeway, <0.2ms per check) catches silent
    // `com.apple.hiservices-xpcservice` restarts even when no sleep/wake event occurs.
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + 30, repeating: 30, leeway: .seconds(5))
    timer.setEventHandler { [weak self] in
      self?.checkAndHealIfNeeded()
    }
    timer.resume()
    watchdogTimer = timer

    schedule(delay: 0.5)
    #endif
  }

  @objc private func wokeUp(_ notification: Notification) {
    DispatchQueue.main.async { [weak self] in
      // Reset cooldown on system wake so macOS TIS/hiservices drops after sleep heal immediately.
      self?.lastRepairTime = 0
      self?.schedule(delay: 0.4)
    }
  }

  @objc private func changed(_ notification: Notification) {
    DispatchQueue.main.async { [weak self] in
      // Short 0.3s debounce so repeated switch attempts never starve recovery.
      self?.schedule(delay: 0.3)
    }
  }

  private func schedule(delay: TimeInterval) {
    pending?.cancel()
    let work = DispatchWorkItem { [weak self] in
      self?.checkAndHealIfNeeded()
    }
    pending = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  private func checkAndHealIfNeeded() {
    let state = SquirrelInstaller().sourceHealth()
    if last != state {
      NSLog("Yuanzi input source status: %@", state.rawValue)
      last = state
    }
    if state == .ready || state == .notConfigured || state == .unavailable {
      return
    }
    // Auto-heal is ON by default (opt-out via YuanziDisableAutoHealInputSource).
    let autoHeal = !UserDefaults.standard.bool(forKey: "YuanziDisableAutoHealInputSource")
    let now = Date().timeIntervalSince1970
    if Self.shouldRecover(state, autoHealEnabled: autoHeal,
                          cooldownElapsed: (now - lastRepairTime) >= Self.repairCooldown) {
      lastRepairTime = now
      let after = Self.repairIfPersisted(force: false)
      last = after
    }
  }

  deinit {
    pending?.cancel()
    watchdogTimer?.cancel()
    watchdogTimer = nil
    DistributedNotificationCenter.default().removeObserver(self)
    NSWorkspace.shared.notificationCenter.removeObserver(self)
  }
}
