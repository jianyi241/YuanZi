//
//  SquirrelLiveActorView.swift
//  Squirrel
//
//  On-demand transparent WKWebView host for real-time WebGL skeletal interactive skins
//  (e.g. Citlali dual-outfit live actor). Created lazily ONLY when a liveActor skin is
//  active and torn down immediately when switching back to YZA1 skins to reclaim memory.
//

import AppKit
import WebKit

final class SquirrelLiveActorHost: NSView, WKNavigationDelegate {
  private var webView: WKWebView?
  private var loadedURL: URL?
  private var isLoaded = false
  private var desiredVisible = false

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.backgroundColor = NSColor.clear.cgColor
    isHidden = true
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  // Pass all mouse events through to SquirrelPanel / candidates so the actor never blocks clicks.
  override func hitTest(_ point: NSPoint) -> NSView? {
    return nil
  }

  func load(htmlURL: URL) {
    if loadedURL == htmlURL, webView != nil {
      return
    }
    teardown()
    loadedURL = htmlURL
    isLoaded = false

    let config = WKWebViewConfiguration()
    config.suppressesIncrementalRendering = true
    config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")

    let wv = WKWebView(frame: bounds, configuration: config)
    wv.autoresizingMask = [.width, .height]
    wv.navigationDelegate = self
    wv.setValue(false, forKey: "drawsBackground")
    wv.wantsLayer = true
    wv.layer?.backgroundColor = NSColor.clear.cgColor
    addSubview(wv)
    webView = wv

    let dir = htmlURL.deletingLastPathComponent()
    wv.loadFileURL(htmlURL, allowingReadAccessTo: dir)
  }

  func teardown() {
    if let wv = webView {
      wv.stopLoading()
      wv.navigationDelegate = nil
      wv.removeFromSuperview()
    }
    webView = nil
    loadedURL = nil
    isLoaded = false
    desiredVisible = false
    isHidden = true
  }

  func setActorVisible(_ visible: Bool) {
    desiredVisible = visible
    isHidden = !visible || webView == nil
    guard isLoaded, let wv = webView else { return }
    let js = "window.citlali && window.citlali.setVisible(\(visible ? "true" : "false"));"
    wv.evaluateJavaScript(js, completionHandler: nil)
  }

  func triggerReaction(_ reaction: CharacterReaction) {
    guard isLoaded, desiredVisible, let wv = webView else { return }
    let js: String
    switch reaction {
    case .typing:
      js = "window.citlali && window.citlali.key && window.citlali.key();"
    case .commit:
      js = "window.citlali && window.citlali.select && window.citlali.select();"
    case .backspace:
      js = "window.citlali && window.citlali.erase && window.citlali.erase();"
    }
    wv.evaluateJavaScript(js, completionHandler: nil)
  }

  func notifyCandidateMove(column: Int, row: Int = 0) {
    guard isLoaded, desiredVisible, let wv = webView else { return }
    let c = max(0, min(4, column))
    let r = max(0, min(4, row))
    let js = "window.citlali && window.citlali.move && window.citlali.move(\(c), \(r));"
    wv.evaluateJavaScript(js, completionHandler: nil)
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard webView === self.webView else { return }
    isLoaded = true
    let js = "window.citlali && window.citlali.setVisible(\(desiredVisible ? "true" : "false"));"
    webView.evaluateJavaScript(js, completionHandler: nil)
  }

  deinit {
    teardown()
  }
}
