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
    if includeAllInstalled {
      TISRegisterInputSource(SquirrelApp.appDir as CFURL)
    }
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

  func register() {
    // Always re-register: on upgrade this makes TIS rebuild IntlDataCache and re-read Info.plist
    // (menu icon, localized names), avoiding stale caches until logout.
    TISRegisterInputSource(SquirrelApp.appDir as CFURL)
    print("Registered input source from \(SquirrelApp.appDir)")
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
