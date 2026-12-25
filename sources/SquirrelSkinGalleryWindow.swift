//
//  SquirrelSkinGalleryWindow.swift
//  Squirrel
//
//  Visual Skin Center with live 60 FPS animated candidate bar preview and multi-series card grid.
//

import AppKit
import QuartzCore

private final class FlippedStageView: NSView {
  override var isFlipped: Bool { true }
}

private enum SkinSeries: String, CaseIterable {
  case columbina, firefly, qingxiao, furina, other

  var title: String {
    switch self {
    case .columbina: return "哥伦比娅"
    case .firefly: return "流萤"
    case .qingxiao: return "清宵"
    case .furina: return "芙宁娜"
    case .other: return "其他皮肤"
    }
  }

  init(_ skin: SkinDescriptor) {
    let prefix = skin.id.prefix { $0 != "_" }
    self = SkinSeries(rawValue: String(prefix)) ?? .other
  }
}

private final class SeriesButton: NSButton {
  let series: SkinSeries
  private let countLabel = NSTextField(labelWithString: "")

  init(_ series: SkinSeries) {
    self.series = series
    super.init(frame: .zero)
    title = "  " + series.title
    identifier = NSUserInterfaceItemIdentifier("series." + series.rawValue)
    isBordered = false
    alignment = .left
    imagePosition = .imageLeading
    imageHugsTitle = true
    font = .systemFont(ofSize: 14, weight: .semibold)
    wantsLayer = true
    layer?.cornerRadius = 9
    countLabel.alignment = .right
    countLabel.font = .systemFont(ofSize: 12, weight: .medium)
    addSubview(countLabel)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layout() {
    super.layout()
    countLabel.frame = NSRect(x: bounds.width - 156, y: (bounds.height-18)/2, width: 142, height: 18)
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    super.hitTest(point) == nil ? nil : self
  }

  func update(expanded: Bool, current: Bool, count: Int) {
    image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
    let accent = NSColor(srgbRed: 0.99, green: 0.68, blue: 0.79, alpha: 1)
    contentTintColor = expanded ? accent : .white
    layer?.backgroundColor = (expanded
      ? NSColor(srgbRed: 0.26, green: 0.16, blue: 0.23, alpha: 1)
      : NSColor(srgbRed: 0.16, green: 0.15, blue: 0.21, alpha: 1)).cgColor
    countLabel.stringValue = (current ? "使用中    ·    " : "") + "\(count) 款"
    countLabel.textColor = current ? accent : NSColor(white: 0.78, alpha: 1)
    setAccessibilityLabel(series.title + "，" + countLabel.stringValue + (expanded ? "，已展开" : "，已收起"))
  }
}

private final class SkinLivePreviewStage: NSView {
  private let hostView = FlippedStageView(frame: .zero)
  private let sampleTextView = NSTextView(frame: .zero)
  private var currentSkinID: String?
  private var requestedSkinID: String?
  private var skinRootLayer: CALayer?
  private var pendingWork: DispatchWorkItem?
  private let decodeQueue = DispatchQueue(label: "im.rime.squirrel.skinPreview", qos: .userInitiated)

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.cornerRadius = 14
    layer?.masksToBounds = true
    layer?.backgroundColor = NSColor(srgbRed: 0.13, green: 0.11, blue: 0.16, alpha: 1.0).cgColor
    layer?.borderWidth = 1.0
    layer?.borderColor = NSColor(srgbRed: 0.32, green: 0.26, blue: 0.38, alpha: 0.7).cgColor

    hostView.wantsLayer = true
    addSubview(hostView)

    sampleTextView.drawsBackground = false
    sampleTextView.isEditable = false
    sampleTextView.isSelectable = false
    sampleTextView.textContainer?.lineFragmentPadding = 0
    hostView.addSubview(sampleTextView)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func layout() {
    super.layout()
    let previewSize = NSSize(width: min(562, bounds.width - 24), height: 172)
    let origin = NSPoint(
      x: round((bounds.width - previewSize.width) * 0.5),
      y: round((bounds.height - previewSize.height) * 0.5)
    )
    hostView.frame = NSRect(origin: origin, size: previewSize)
  }

  func displaySkin(_ descriptor: SkinDescriptor, debounced: Bool = false) {
    layoutSubtreeIfNeeded()
    if currentSkinID == descriptor.id, skinRootLayer != nil {
      requestedSkinID = descriptor.id
      pendingWork?.cancel()
      return
    }
    requestedSkinID = descriptor.id
    pendingWork?.cancel()

    let targetID = descriptor.id
    let dirURL = descriptor.directoryURL
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.decodeQueue.async { [weak self] in
        guard let self, let skin = SquirrelSkin(directoryURL: dirURL),
              let spec = skin.scheme(linear: true) else { return }
        // Pre-decode overlay assets off the main thread so hovering never stutters.
        for overlay in spec.overlays {
          _ = skin.asset(named: overlay.image)
        }
        DispatchQueue.main.async { [weak self] in
          guard let self, self.requestedSkinID == targetID else { return }
          self.applyDecodedSkin(skin, spec: spec, id: targetID)
        }
      }
    }
    pendingWork = work
    if debounced {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    } else {
      work.perform()
    }
  }

  private func applyDecodedSkin(_ skin: SquirrelSkin, spec: SkinSchemeSpec, id: String) {
    currentSkinID = id
    skinRootLayer?.removeFromSuperlayer()
    skinRootLayer = nil

    let previewBounds = hostView.bounds
    let insets = spec.textInsets(hasPreedit: false, isLinear: true)

    let fontName = skin.manifest.display?.fontName ?? "PingFang SC"
    let fontSize = skin.manifest.display?.fontSize ?? 16
    let font = NSFont(name: fontName, size: fontSize) ?? .systemFont(ofSize: fontSize)
    let candColor = NSColor(srgbRed: 0x49 / 255.0, green: 0x34 / 255.0, blue: 0x40 / 255.0, alpha: 1)
    let hiColor = NSColor(srgbRed: 0x96 / 255.0, green: 0x37 / 255.0, blue: 0x59 / 255.0, alpha: 1)

    let text = NSMutableAttributedString()
    let cands = ["1.你好", "2.月光", "3.晴天", "4.晚安"]
    for (idx, word) in cands.enumerated() {
      if idx > 0 {
        text.append(NSAttributedString(string: "  ", attributes: [.font: font]))
      }
      text.append(NSAttributedString(string: word, attributes: [
        .font: font,
        .foregroundColor: idx == 0 ? hiColor : candColor
      ]))
    }
    let textSize = text.size()
    let sampleAnchor = (maxX: insets.left + textSize.width, midY: insets.top + textSize.height * 0.5)

    let (rootLayer, _, _, _) = skin.buildLayers(
      for: previewBounds,
      linear: true,
      expanded: false,
      hasPreedit: false,
      showExpandChevron: true,
      candidateAnchor: sampleAnchor,
      canPageUp: false,
      canPageDown: true,
      flipped: false
    )
    hostView.layer?.sublayers?.removeAll(where: { $0 !== sampleTextView.layer })
    hostView.layer?.insertSublayer(rootLayer, at: 0)
    skinRootLayer = rootLayer

    sampleTextView.frame = NSRect(
      x: insets.left,
      y: insets.top,
      width: max(60, previewBounds.width - insets.left - insets.right - 18),
      height: max(30, previewBounds.height - insets.top - insets.bottom + 6)
    )
    sampleTextView.textStorage?.setAttributedString(text)
  }

  func stopPreviewAnimations() {
    pendingWork?.cancel()
    pendingWork = nil
    requestedSkinID = nil
    skinRootLayer?.removeFromSuperlayer()
    skinRootLayer = nil
    currentSkinID = nil
  }
}

private final class SkinCardView: NSView {
  let descriptor: SkinDescriptor
  var isSelectedSkin: Bool = false {
    didSet { updateAppearance() }
  }
  private var isHovered: Bool = false {
    didSet { updateAppearance() }
  }
  var onHover: ((SkinDescriptor?) -> Void)?
  var onSelect: ((SkinDescriptor) -> Void)?

  private let imageView = NSImageView(frame: .zero)
  private let titleLabel = NSTextField(labelWithString: "")
  private let badgeLabel = NSTextField(labelWithString: "✓ 当前")
  private var trackingAreaRef: NSTrackingArea?

  init(descriptor: SkinDescriptor) {
    self.descriptor = descriptor
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 12
    layer?.masksToBounds = true

    imageView.imageScaling = .scaleProportionallyUpOrDown
    // Decode one poster frame per card, never every frame of every skin.
    if let spec = SquirrelSkin(directoryURL: descriptor.directoryURL)?.scheme(linear: true) {
      let image = spec.overlays.first(where: { $0.image.contains("actor") || $0.image.contains("character") })?.image ?? spec.backgroundImage
      let url = descriptor.directoryURL.appendingPathComponent(image)
      let stem = url.deletingPathExtension().path + "@2x"
      if let first = SkinFrames.readAtlasPoster(URL(fileURLWithPath: stem + ".yza")) {
        imageView.image = NSImage(cgImage: first, size: .zero)
      }
      if imageView.image == nil,
         let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: stem + ".webp") as CFURL, nil),
         let first = CGImageSourceCreateImageAtIndex(source, 0, nil) {
        imageView.image = NSImage(cgImage: first, size: .zero)
      }
      if imageView.image == nil,
         let first = SkinFrames.read(URL(fileURLWithPath: stem + ".yzf"), posterOnly: true)?.first {
        imageView.image = NSImage(cgImage: first, size: .zero)
      }
      for file in [stem + ".png", url.path] where imageView.image == nil {
        if let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: file) as CFURL, nil),
           let first = CGImageSourceCreateImageAtIndex(source, 0, nil) {
          imageView.image = NSImage(cgImage: first, size: .zero)
          break
        }
      }
    }
    addSubview(imageView)

    let prefix = SkinSeries(descriptor).title + " · "
    titleLabel.stringValue = descriptor.name.hasPrefix(prefix) ? String(descriptor.name.dropFirst(prefix.count)) : descriptor.name
    titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
    titleLabel.textColor = NSColor(srgbRed: 0.94, green: 0.91, blue: 0.97, alpha: 1.0)
    titleLabel.alignment = .center
    titleLabel.lineBreakMode = .byTruncatingTail
    addSubview(titleLabel)

    badgeLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
    badgeLabel.textColor = .white
    badgeLabel.alignment = .center
    badgeLabel.wantsLayer = true
    badgeLabel.layer?.backgroundColor = NSColor(srgbRed: 0x96 / 255.0, green: 0x37 / 255.0, blue: 0x59 / 255.0, alpha: 1.0).cgColor
    badgeLabel.layer?.cornerRadius = 7
    badgeLabel.isHidden = true
    addSubview(badgeLabel)

    updateAppearance()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func layout() {
    super.layout()
    let imgSize: CGFloat = 86
    imageView.frame = NSRect(
      x: round((bounds.width - imgSize) * 0.5),
      y: 32,
      width: imgSize,
      height: imgSize
    )
    titleLabel.frame = NSRect(x: 6, y: 8, width: bounds.width - 12, height: 18)
    badgeLabel.frame = NSRect(x: bounds.width - 52, y: bounds.height - 24, width: 46, height: 18)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let existing = trackingAreaRef {
      removeTrackingArea(existing)
    }
    let area = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(area)
    trackingAreaRef = area
  }

  override func mouseEntered(with event: NSEvent) {
    isHovered = true
    onHover?(descriptor)
  }

  override func mouseExited(with event: NSEvent) {
    isHovered = false
    onHover?(nil)
  }

  override func mouseDown(with event: NSEvent) {
    onSelect?(descriptor)
  }

  private func updateAppearance() {
    let accentBorder = NSColor(srgbRed: 0xD4 / 255.0, green: 0x62 / 255.0, blue: 0x8A / 255.0, alpha: 1.0)
    badgeLabel.isHidden = !isSelectedSkin
    if isSelectedSkin {
      layer?.borderWidth = 2.0
      layer?.borderColor = accentBorder.cgColor
      layer?.backgroundColor = NSColor(srgbRed: 0.27, green: 0.16, blue: 0.25, alpha: 1.0).cgColor
    } else if isHovered {
      layer?.borderWidth = 1.5
      layer?.borderColor = accentBorder.withAlphaComponent(0.75).cgColor
      layer?.backgroundColor = NSColor(srgbRed: 0.21, green: 0.17, blue: 0.26, alpha: 1.0).cgColor
    } else {
      layer?.borderWidth = 1.0
      layer?.borderColor = NSColor(srgbRed: 0.28, green: 0.24, blue: 0.34, alpha: 0.85).cgColor
      layer?.backgroundColor = NSColor(srgbRed: 0.16, green: 0.14, blue: 0.21, alpha: 1.0).cgColor
    }
  }
}

final class SquirrelSkinGalleryController: NSObject, NSWindowDelegate {
  static let shared = SquirrelSkinGalleryController()

  private var window: NSWindow?
  private var previewStage: SkinLivePreviewStage?
  private var statusLabel: NSTextField?
  private var randomCheckbox: NSButton?
  private var cardViews: [SkinCardView] = []
  private var skins: [SkinDescriptor] = []
  private var sections: [SkinSeries: [SkinDescriptor]] = [:]
  private var headers: [SeriesButton] = []
  private var expanded: SkinSeries?
  private let browser = FlippedStageView(frame: .zero)
  private let scroll = NSScrollView(frame: .zero)
  var previewRefresh: (() -> Void)?

  func showWindow() {
    skins = SquirrelSkinManager.shared.availableSkins(userDir: SquirrelApp.userDir, sharedSupportURL: Bundle.main.sharedSupportURL)
    if window == nil { buildWindow() }
    sections = Dictionary(grouping: skins, by: SkinSeries.init)
    headers.forEach { $0.removeFromSuperview() }
    headers = SkinSeries.allCases.filter { sections[$0] != nil }.map { series in
      let button = SeriesButton(series)
      button.target = self
      button.action = #selector(toggleSeries(_:))
      browser.addSubview(button)
      return button
    }
    expanded = activeDescriptor().map(SkinSeries.init)
    rebuildCards()
    syncSelectionState()
    guard let window else { return }
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
  }

  func windowWillClose(_ notification: Notification) {
    previewStage?.stopPreviewAnimations()
  }

  private func buildWindow() {
    let rect = NSRect(x: 0, y: 0, width: 640, height: min(712, (NSScreen.main?.visibleFrame.height ?? 800) - 54))
    let win = NSPanel(
      contentRect: rect,
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    win.title = "原字 · 动态皮肤"
    win.appearance = NSAppearance(named: .darkAqua)
    win.backgroundColor = NSColor(srgbRed: 0.10, green: 0.09, blue: 0.14, alpha: 1.0)
    win.isFloatingPanel = true
    win.level = .floating
    win.hidesOnDeactivate = false
    win.isReleasedWhenClosed = false
    win.delegate = self
    win.center()

    let root = NSView(frame: rect)
    root.wantsLayer = true
    root.layer?.backgroundColor = NSColor(srgbRed: 0.10, green: 0.09, blue: 0.14, alpha: 1.0).cgColor
    win.contentView = root

    // 1. Live 60 FPS Animated Preview Stage
    let stage = SkinLivePreviewStage(frame: NSRect(x: 20, y: rect.height - 190, width: rect.width - 40, height: 174))
    stage.autoresizingMask = [.width, .minYMargin]
    root.addSubview(stage)
    self.previewStage = stage

    // 2. Controls Bar
    let label = NSTextField(labelWithString: "")
    label.font = .systemFont(ofSize: 13, weight: .medium)
    label.textColor = NSColor(srgbRed: 0.90, green: 0.86, blue: 0.95, alpha: 1.0)
    label.frame = NSRect(x: 22, y: rect.height - 226, width: 320, height: 22)
    label.autoresizingMask = [.minYMargin]
    root.addSubview(label)
    self.statusLabel = label

    let checkbox = NSButton(checkboxWithTitle: "每次输入随机换肤", target: self, action: #selector(onToggleRandom(_:)))
    checkbox.font = .systemFont(ofSize: 13)
    checkbox.frame = NSRect(x: rect.width - 280, y: rect.height - 227, width: 138, height: 24)
    checkbox.autoresizingMask = [.minXMargin, .minYMargin]
    root.addSubview(checkbox)
    self.randomCheckbox = checkbox

    let randomBtn = NSButton(title: "立即随机换一套", target: self, action: #selector(onRandomNow(_:)))
    randomBtn.bezelStyle = .rounded
    randomBtn.frame = NSRect(x: rect.width - 136, y: rect.height - 230, width: 118, height: 28)
    randomBtn.autoresizingMask = [.minXMargin, .minYMargin]
    root.addSubview(randomBtn)

    // Keep all series reachable while scrolling the expanded section.
    browser.frame = NSRect(x: 20, y: 16, width: rect.width - 40, height: rect.height - 254)
    root.addSubview(browser)
    scroll.hasVerticalScroller = true
    scroll.drawsBackground = false
    browser.addSubview(scroll)
    self.window = win
  }

  @objc private func toggleSeries(_ sender: SeriesButton) {
    expanded = expanded == sender.series ? nil : sender.series
    rebuildCards()
    syncSelectionState()
  }

  private func rebuildCards() {
    cardViews.removeAll()
    scroll.documentView = nil
    scroll.isHidden = expanded == nil
    let pitch: CGFloat = 44
    let gridHeight = max(0, browser.bounds.height - CGFloat(headers.count) * pitch)
    var y: CGFloat = 0
    for header in headers {
      header.frame = NSRect(x: 0, y: y, width: browser.bounds.width, height: pitch - 6)
      y += pitch
      if header.series == expanded {
        scroll.frame = NSRect(x: 0, y: y, width: browser.bounds.width, height: gridHeight - 6)
        y += gridHeight
      }
    }
    guard let expanded, let members = sections[expanded] else { return }
    scroll.layoutSubtreeIfNeeded()
    let cols = 4
    let gap: CGFloat = 12
    let contentW = scroll.contentSize.width
    let cardW = floor((contentW - gap * CGFloat(cols - 1)) / CGFloat(cols))
    let cardH: CGFloat = 128
    let rowCount = max(1, Int(ceil(Double(members.count) / Double(cols))))
    let docH = max(scroll.contentSize.height, CGFloat(rowCount) * (cardH + gap) - gap + 8)

    let docView = FlippedStageView(frame: NSRect(x: 0, y: 0, width: contentW, height: docH))
    for (idx, skin) in members.enumerated() {
      let r = idx / cols
      let c = idx % cols
      let card = SkinCardView(descriptor: skin)
      // SkinCardView itself uses standard unflipped AppKit internal layout, placed in flipped grid
      card.frame = NSRect(
        x: CGFloat(c) * (cardW + gap),
        y: 4 + CGFloat(r) * (cardH + gap),
        width: cardW,
        height: cardH
      )
      card.identifier = NSUserInterfaceItemIdentifier("skin." + skin.id)
      card.onHover = { [weak self] hovered in
        self?.handleHover(hovered)
      }
      card.onSelect = { [weak self] chosen in
        self?.handleSelect(chosen)
      }
      docView.addSubview(card)
      cardViews.append(card)
    }
    scroll.documentView = docView
    scroll.contentView.scroll(to: .zero)
    revealCurrent()
  }

  private func revealCurrent() {
    let id = activeDescriptor()?.id
    if let card = cardViews.first(where: { $0.descriptor.id == id }) {
      card.scrollToVisible(card.bounds)
    }
  }

  private func activeDescriptor() -> SkinDescriptor? {
    let activeID = SquirrelSkinManager.shared.selectedSkinID ?? skins.first?.id
    return skins.first(where: { $0.id == activeID }) ?? skins.first
  }

  private func syncSelectionState() {
    let active = activeDescriptor()
    for header in headers {
      header.update(expanded: expanded == header.series, current: active.map(SkinSeries.init) == header.series,
                    count: sections[header.series]?.count ?? 0)
    }
    for card in cardViews {
      card.isSelectedSkin = (card.descriptor.id == active?.id)
    }
    randomCheckbox?.state = SquirrelSkinManager.shared.randomSkinEnabled ? .on : .off
    if let active {
      statusLabel?.stringValue = "当前皮肤  ·  \(active.name)"
      previewStage?.displaySkin(active)
    }
  }

  private func handleHover(_ hovered: SkinDescriptor?) {
    if let hovered {
      statusLabel?.stringValue = "正在预览  ·  \(hovered.name)    点击应用"
      previewStage?.displaySkin(hovered, debounced: true)
    } else if let active = activeDescriptor() {
      statusLabel?.stringValue = "当前皮肤  ·  \(active.name)"
      previewStage?.displaySkin(active, debounced: true)
    }
  }

  private func handleSelect(_ chosen: SkinDescriptor) {
    #if SQUIRREL_SANDBOX
    SquirrelSkinManager.shared.selectSkin(id: chosen.id)
    previewRefresh?()
    #else
    NSApp.squirrelAppDelegate.selectSkin(id: chosen.id)
    #endif
    syncSelectionState()
  }

  @objc private func onRandomNow(_ sender: Any?) {
    #if SQUIRREL_SANDBOX
    SquirrelSkinManager.shared.pickRandomSkin(userDir: SquirrelApp.userDir, sharedSupportURL: Bundle.main.sharedSupportURL)
    previewRefresh?()
    #else
    NSApp.squirrelAppDelegate.randomizeSkin()
    #endif
    let chosen = activeDescriptor().map(SkinSeries.init)
    if expanded != chosen {
      expanded = chosen
      rebuildCards()
    } else {
      revealCurrent()
    }
    syncSelectionState()
  }

  @objc private func onToggleRandom(_ sender: NSButton) {
    let enabled = (sender.state == .on)
    SquirrelSkinManager.shared.randomSkinEnabled = enabled
    syncSelectionState()
  }
}
