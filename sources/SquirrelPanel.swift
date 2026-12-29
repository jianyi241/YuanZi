//
//  SquirrelPanel.swift
//  Squirrel
//
//  Created by Leo Liu on 5/10/24.
//

import AppKit
import QuartzCore

final class SquirrelPanel: NSPanel {
  private let view: SquirrelView
  private let back: NSView
  private let liveActorHost = SquirrelLiveActorHost(frame: .zero)
  let gridView: SquirrelExpandedGridView = SquirrelExpandedGridView(frame: .zero)
  var inputController: SquirrelInputController?
  private let lookupInput = LookupInput()
  private var lookupOnly = false
  var lookupSession: RimeSessionId { lookupInput.session }
  var isLookingUp: Bool { isExpanded && gridView.isInInlineAIMode }
  #if SQUIRREL_SANDBOX
  var previewToggle: (() -> Void)?
  var previewExpandedSelect: ((ExpandedCandidateItem) -> Bool)?
  var previewSelect: ((Int) -> Void)?
  var previewPage: ((Bool) -> Void)?
  #endif
  private(set) var isExpanded: Bool = false
  private var expandChevronDown: Bool = false
  private var collapsedAnchorFrame: NSRect?
  private var wasExpandedOnLastShow: Bool = false

  var position: NSRect
  private var screenRect: NSRect = .zero
  private var maxHeight: CGFloat = 0

  private var statusMessage: String = ""
  private var statusTimer: Timer?

  private var preedit: String = ""
  private var selRange: NSRange = .empty
  private var caretPos: Int = 0
  private var candidates: [String] = .init()
  private var comments: [String] = .init()
  private var labels: [String] = .init()
  private var index: Int = 0
  private var cursorIndex: Int = 0
  private var scrollDirection: CGVector = .zero
  private var scrollTime: Date = .distantPast
  private var page: Int = 0
  private var lastPage: Bool = true
  private var pagingUp: Bool?
  private var isPanelVisible: Bool = false
  private var lastPetHugTime: CFTimeInterval = 0
  private var mouseInsideLiveActor: Bool = false

  init(position: NSRect) {
    self.position = position
    self.view = SquirrelView(frame: position)
    self.back = Self.makeBackgroundView()
    super.init(contentRect: position, styleMask: .nonactivatingPanel, backing: .buffered, defer: true)
    self.level = .init(Int(CGShieldingWindowLevel()))
    self.hasShadow = true
    self.isOpaque = false
    self.backgroundColor = .clear
    back.wantsLayer = true
    back.layer?.mask = view.shape
    let contentView = NSView()
    contentView.wantsLayer = true
    contentView.addSubview(back)
    contentView.addSubview(view)
    contentView.addSubview(view.textView)
    gridView.isHidden = true
    gridView.onOpenAISettings = { [weak self] in
      guard let self else { return }
      // Do not activate a settings window on top of a client's marked text.
      if !self.lookupOnly && self.inputController != nil {
        self.gridView.showLookupHint("请先完成正文输入，再从输入法菜单打开设置")
        return
      }
      self.exitExpandedMode()
      SquirrelAISettingsController.shared.showWindow()
    }
    gridView.onSelectAIComposingCandidate = { [weak self] idx in
      guard let self else { return }
      self.lookupInput.select(idx, grid: self.gridView)
      self.relayoutExpandedGrid()
    }
    gridView.onLeaveAI = { [weak self] in self?.lookupInput.finish() }
    contentView.addSubview(gridView)
    contentView.addSubview(liveActorHost)
    self.contentView = contentView
  }

  var linear: Bool {
    view.currentTheme.linear
  }
  var vertical: Bool {
    view.currentTheme.vertical
  }
  var inlinePreedit: Bool {
    view.currentTheme.inlinePreedit
  }
  var inlineCandidate: Bool {
    view.currentTheme.inlineCandidate
  }

  // swiftlint:disable:next cyclomatic_complexity
  override func sendEvent(_ event: NSEvent) {
    switch event.type {
    case .leftMouseDown:
      let pt = mousePosition()
      if !liveActorHost.isHidden, let contentView {
        let cvPt = contentView.convert(self.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        if liveActorHost.frame.contains(cvPt) {
          lastPetHugTime = CACurrentMediaTime()
          liveActorHost.triggerReaction(.commit)
          break
        }
      }
      if !isExpanded && view.isExpandToggleClick(at: pt) {
        expandChevronDown = true
        break
      }
      expandChevronDown = false
      if isExpanded {
        break
      }
      let (index, _, pagingUp) = view.click(at: pt)
      if let pagingUp {
        self.pagingUp = pagingUp
      } else {
        self.pagingUp = nil
      }
      if let index, index >= 0 && index < candidates.count {
        self.index = index
      }
    case .leftMouseUp:
      let pt = mousePosition()
      if expandChevronDown {
        expandChevronDown = false
        if view.isExpandToggleClick(at: pt) {
          #if SQUIRREL_SANDBOX
          previewToggle?()
          #else
          inputController?.toggleExpandedCandidates()
          #endif
        }
        break
      }
      if isExpanded {
        let gridPt = gridView.convert(self.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        let prevSize = gridView.preferredGridSize
        if let item = gridView.handleMouseClick(at: gridPt) {
          #if SQUIRREL_SANDBOX
          _ = previewExpandedSelect?(item)
          #else
          _ = inputController?.selectExpandedItem(item)
          #endif
        } else {
          if gridView.preferredGridSize != prevSize {
            show()
          }
        }
        break
      }
      let (index, preeditIndex, pagingUp) = view.click(at: pt)

      if let pagingUp, pagingUp == self.pagingUp {
        #if SQUIRREL_SANDBOX
        previewPage?(pagingUp)
        #else
        _ = inputController?.page(up: pagingUp)
        #endif
      } else {
        self.pagingUp = nil
      }
      if let preeditIndex, preeditIndex >= 0 && preeditIndex < preedit.utf16.count {
        if preeditIndex < caretPos {
          _ = inputController?.moveCaret(forward: true)
        } else if preeditIndex > caretPos {
          _ = inputController?.moveCaret(forward: false)
        }
      }
      if let index, index == self.index && index >= 0 && index < candidates.count {
        #if SQUIRREL_SANDBOX
        previewSelect?(index)
        #else
        _ = inputController?.selectCandidate(index)
        #endif
      }
    case .mouseEntered:
      acceptsMouseMovedEvents = true
    case .mouseExited:
      acceptsMouseMovedEvents = false
      mouseInsideLiveActor = false
      if isExpanded {
        gridView.updateHover(at: nil)
        break
      }
      if cursorIndex != index {
        update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels, highlighted: index, page: page, lastPage: lastPage, update: false)
      }
      pagingUp = nil
    case .mouseMoved:
      if !liveActorHost.isHidden, let contentView {
        let cvPt = contentView.convert(self.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        let inside = liveActorHost.frame.contains(cvPt)
        if inside {
          let now = CACurrentMediaTime()
          if !mouseInsideLiveActor || (now - lastPetHugTime > 1.8) {
            lastPetHugTime = now
            liveActorHost.triggerReaction(.commit)
          }
        }
        mouseInsideLiveActor = inside
      }
      if isExpanded {
        let gridPt = gridView.convert(self.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        gridView.updateHover(at: gridPt)
        break
      }
      let (index, _, _) = view.click(at: mousePosition())
      if let index = index, cursorIndex != index && index >= 0 && index < candidates.count {
        update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels, highlighted: index, page: page, lastPage: lastPage, update: false)
      }
    case .scrollWheel:
      if isExpanded {
        if abs(event.scrollingDeltaY) > 1 {
          gridView.scrollRows(delta: event.scrollingDeltaY > 0 ? -1 : 1)
        }
        break
      }
      if event.phase == .began {
        scrollDirection = .zero
      } else if event.phase == .ended || (event.phase == .init(rawValue: 0) && event.momentumPhase != .init(rawValue: 0)) {
        if abs(scrollDirection.dx) > abs(scrollDirection.dy) && abs(scrollDirection.dx) > 10 {
          _ = inputController?.page(up: (scrollDirection.dx < 0) == vertical)
        } else if abs(scrollDirection.dx) < abs(scrollDirection.dy) && abs(scrollDirection.dy) > 10 {
          _ = inputController?.page(up: scrollDirection.dy > 0)
        }
        scrollDirection = .zero
      } else if event.phase == .init(rawValue: 0) && event.momentumPhase == .init(rawValue: 0) {
        if scrollTime.timeIntervalSinceNow < -1 {
          scrollDirection = .zero
        }
        scrollTime = .now
        if (scrollDirection.dy >= 0 && event.scrollingDeltaY > 0) || (scrollDirection.dy <= 0 && event.scrollingDeltaY < 0) {
          scrollDirection.dy += event.scrollingDeltaY
        } else {
          scrollDirection = .zero
        }
        if abs(scrollDirection.dy) > 10 {
          _ = inputController?.page(up: scrollDirection.dy > 0)
          scrollDirection = .zero
        }
      } else {
        scrollDirection.dx += event.scrollingDeltaX
        scrollDirection.dy += event.scrollingDeltaY
      }
    default:
      break
    }
    super.sendEvent(event)
  }

  func hide() {
    if isLookingUp { gridView.endLookup() }
    lookupOnly = false
    statusTimer?.invalidate()
    statusTimer = nil
    isPanelVisible = false
    isExpanded = false
    collapsedAnchorFrame = nil
    wasExpandedOnLastShow = false
    gridView.isHidden = true
    view.textView.isHidden = false
    view.isExpandedGrid = false
    view.pauseSkinAnimations()
    liveActorHost.setActorVisible(false)
    orderOut(nil)
    maxHeight = 0
  }

  func enterExpandedMode(items: [ExpandedCandidateItem], initialGlobalIndex: Int) {
    guard !items.isEmpty || lookupOnly || isPanelVisible else { return }
    if isPanelVisible && !isExpanded {
      collapsedAnchorFrame = self.frame
    }
    isExpanded = true
    gridView.configure(
      preedit: preedit,
      items: items,
      highlightedGlobalIndex: initialGlobalIndex,
      theme: view.currentTheme
    )
    if items.isEmpty { gridView.switchTab(.aiLookup) }
    view.isExpandedGrid = true
    view.canExpandGrid = true
    view.textView.isHidden = true
    gridView.isHidden = false
    view.needsDisplay = true
    show()
  }

  func relayoutExpandedGrid() {
    guard isExpanded else { return }
    view.needsDisplay = true
    show()
  }

  func exitExpandedMode() {
    guard isExpanded else { return }
    if lookupOnly { hide(); return }
    if isLookingUp { gridView.endLookup() }
    isExpanded = false
    view.isExpandedGrid = false
    gridView.isHidden = true
    view.textView.isHidden = false
    update(
      preedit: preedit, selRange: selRange, caretPos: caretPos,
      candidates: candidates, comments: comments, labels: labels,
      highlighted: index, page: page, lastPage: lastPage, update: false
    )
  }

  func refreshSkin() {
    view.lightTheme.refreshSkin()
    view.darkTheme.refreshSkin()
    view.stopSkinAnimations()
    syncLiveActorIfNeeded(showNow: isPanelVisible)
    view.needsDisplay = true
  }

  private func syncLiveActorIfNeeded(showNow: Bool) {
    if let skin = view.currentTheme.skin, !vertical, let htmlURL = skin.liveActorHTMLURL {
      liveActorHost.load(htmlURL: htmlURL)
      if let contentSize = contentView?.bounds.size,
         let actorFrame = skin.liveActorFrame(in: contentSize, expanded: isExpanded) {
        liveActorHost.frame = actorFrame
      }
      liveActorHost.setActorVisible(showNow)
    } else {
      liveActorHost.teardown()
    }
  }

  func triggerCharacterReaction(_ reaction: CharacterReaction) {
    view.triggerCharacterReaction(reaction)
    liveActorHost.triggerReaction(reaction)
  }

  // swiftlint:disable:next cyclomatic_complexity function_parameter_count
  func update(preedit: String, selRange: NSRange, caretPos: Int, candidates: [String], comments: [String], labels: [String], highlighted index: Int, page: Int, lastPage: Bool, update: Bool) {
    if isLookingUp { gridView.endLookup(); lookupOnly = false }
    if update {
      self.preedit = preedit
      self.selRange = selRange
      self.caretPos = caretPos
      self.candidates = candidates
      self.comments = comments
      self.labels = labels
      self.index = index
      self.page = page
      self.lastPage = lastPage
    }
    cursorIndex = index

    if !candidates.isEmpty || !preedit.isEmpty {
      statusMessage = ""
      statusTimer?.invalidate()
      statusTimer = nil
    } else {
      if !statusMessage.isEmpty {
        show(status: statusMessage)
        statusMessage = ""
      } else if statusTimer == nil {
        hide()
      }
      return
    }

    let theme = view.currentTheme
    currentScreen()

    let text = NSMutableAttributedString()
    let preeditRange: NSRange
    let highlightedPreeditRange: NSRange

    if !preedit.isEmpty {
      preeditRange = NSRange(location: 0, length: preedit.utf16.count)
      highlightedPreeditRange = selRange

      let line = NSMutableAttributedString(string: preedit)
      line.addAttributes(theme.preeditAttrs, range: preeditRange)
      line.addAttributes(theme.preeditHighlightedAttrs, range: selRange)
      text.append(line)

      text.addAttribute(.paragraphStyle, value: theme.preeditParagraphStyle, range: NSRange(location: 0, length: text.length))
      if !candidates.isEmpty {
        text.append(NSAttributedString(string: "\n", attributes: theme.preeditAttrs))
      }
    } else {
      preeditRange = .empty
      highlightedPreeditRange = .empty
    }

    var candidateRanges = [NSRange]()
    for i in 0..<candidates.count {
      let attrs = i == index ? theme.highlightedAttrs : theme.attrs
      let labelAttrs = i == index ? theme.labelHighlightedAttrs : theme.labelAttrs
      var commentAttrs = i == index ? theme.commentHighlightedAttrs : theme.commentAttrs

      let label = if theme.candidateFormat.contains(/\[label\]/) {
        if labels.count > 1 && i < labels.count {
          labels[i]
        } else if labels.count == 1 && i < labels.first!.count {
          String(labels.first![labels.first!.index(labels.first!.startIndex, offsetBy: i)])
        } else {
          "\(i+1)"
        }
      } else {
        ""
      }

      let candidate = candidates[i].precomposedStringWithCanonicalMapping
      let comment = comments[i].precomposedStringWithCanonicalMapping

      let line = NSMutableAttributedString(string: theme.candidateFormat, attributes: labelAttrs)
      let candidateText = NSMutableAttributedString(string: candidate, attributes: attrs)
      if candidate.count <= 5 {
        preventLineBreaks(in: candidateText)
      }
      // Apply semantic accent/warning colors only for non-highlighted rows
      if let inputController, !inputController.specialCommentIndices.isEmpty && i != index {
        if let accent = inputController.specialCommentIndices[.commentHighlight], accent.contains(i) {
          commentAttrs[.foregroundColor] = theme.accentCommentTextColor
        } else if let warning = inputController.specialCommentIndices[.commentWarning], warning.contains(i) {
          commentAttrs[.foregroundColor] = theme.warningCommentTextColor
        }
      }
      let labelText = NSAttributedString(string: label, attributes: labelAttrs)
      let commentText = NSAttributedString(string: comment, attributes: commentAttrs)
      replace(placeholder: "[label]", in: line, with: labelText)
      let labeledLine = line.copy() as! NSAttributedString
      replace(placeholder: "[candidate]", in: line, with: candidateText)
      replace(placeholder: "[comment]", in: line, with: commentText)

      if line.length <= 10 {
        preventLineBreaks(in: line)
      }

      let lineSeparator = NSAttributedString(string: linear ? "  " : "\n", attributes: attrs)
      if i > 0 {
        text.append(lineSeparator)
      }
      let str = lineSeparator.mutableCopy() as! NSMutableAttributedString
      if vertical {
        str.addAttribute(.verticalGlyphForm, value: 1, range: NSRange(location: 0, length: str.length))
      }
      view.separatorWidth = str.boundingRect(with: .zero).width

      let paragraphStyleCandidate = (i == 0 ? theme.firstParagraphStyle : theme.paragraphStyle).mutableCopy() as! NSMutableParagraphStyle
      if linear {
        paragraphStyleCandidate.paragraphSpacingBefore -= theme.linespace
        paragraphStyleCandidate.lineSpacing = theme.linespace
      }
      if !linear, let labelEnd = labeledLine.string.firstMatch(of: /\[(candidate|comment)\]/)?.range.lowerBound {
        let labelString = labeledLine.attributedSubstring(from: NSRange(location: 0, length: labelEnd.utf16Offset(in: labeledLine.string)))
        let labelWidth = labelString.boundingRect(with: .zero, options: [.usesLineFragmentOrigin]).width
        paragraphStyleCandidate.headIndent = labelWidth
      }
      line.addAttribute(.paragraphStyle, value: paragraphStyleCandidate, range: NSRange(location: 0, length: line.length))

      candidateRanges.append(NSRange(location: text.length, length: line.length))
      text.append(line)
    }

    view.textView.textContentStorage?.attributedString = text
    view.textView.setLayoutOrientation(vertical ? .vertical : .horizontal)

    // Force TextKit 2 layout before measuring wrapped text and highlight bounds.
    let textWidth = maxTextWidth()
    let maxTextHeight = vertical ? screenRect.width - theme.edgeInset.width * 2 : screenRect.height - theme.edgeInset.height * 2
    view.textContainer.size = NSSize(width: textWidth, height: maxTextHeight)
    view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)

    // Keep very tall wrapped text from auto-scrolling past the first line.
    view.textView.scrollToBeginningOfDocument(nil)

    isExpanded = false
    gridView.isHidden = true
    view.textView.isHidden = false
    view.isExpandedGrid = false
    view.canExpandGrid = (!vertical && linear && (candidates.count > 1 || !lastPage))

    view.drawView(candidateRanges: candidateRanges, hilightedIndex: index, preeditRange: preeditRange, highlightedPreeditRange: highlightedPreeditRange, canPageUp: page > 0, canPageDown: !lastPage)
    liveActorHost.notifyCandidateMove(column: index, row: 0)
    show()
  }

  func updateStatus(long longMessage: String, short shortMessage: String) {
    let theme = view.currentTheme
    switch theme.statusMessageType {
    case .mix:
      statusMessage = shortMessage.isEmpty ? longMessage : shortMessage
    case .long:
      statusMessage = longMessage
    case .short:
      if !shortMessage.isEmpty {
        statusMessage = shortMessage
      } else if let initial = longMessage.first {
        statusMessage = String(initial)
      } else {
        statusMessage = ""
      }
    }
  }

  func load(config: SquirrelConfig, forDarkMode isDark: Bool) {
    if isDark {
      view.darkTheme = SquirrelTheme()
      view.darkTheme.load(config: config, dark: true)
    } else {
      view.lightTheme = SquirrelTheme()
      view.lightTheme.load(config: config, dark: isDark)
    }
  }
}

private extension SquirrelPanel {
  func mousePosition() -> NSPoint {
    var point = NSEvent.mouseLocation
    point = self.convertPoint(fromScreen: point)
    return view.convert(point, from: nil)
  }

  func currentScreen() {
    if let screen = NSScreen.main {
      screenRect = screen.visibleFrame
    }
    for screen in NSScreen.screens where screen.frame.contains(position.origin) {
      screenRect = screen.visibleFrame
      break
    }
  }

  func maxTextWidth() -> CGFloat {
    let theme = view.currentTheme
    let font: NSFont = theme.font
    let fontScale = font.pointSize / 12
    let textWidthRatio = min(1, 1 / (vertical ? 4 : 3) + fontScale / 12)
    if !vertical, let skinInsets = theme.skinInsets(hasPreedit: view.preeditRange.length > 0) {
      return max(120, screenRect.width * textWidthRatio - skinInsets.left - skinInsets.right)
    }
    let maxWidth = if vertical {
      screenRect.height * textWidthRatio - theme.edgeInset.height * 2
    } else {
      screenRect.width * textWidthRatio - theme.edgeInset.width * 2
    }
    return maxWidth
  }

  // swiftlint:disable:next cyclomatic_complexity
  func show() {
    let wasVisible = isPanelVisible
    let expansionChanged = (wasVisible && isExpanded != wasExpandedOnLastShow)

    if !wasVisible {
      if SquirrelSkinManager.shared.randomSkinEnabled {
        SquirrelSkinManager.shared.pickRandomSkin(
          userDir: SquirrelApp.userDir,
          sharedSupportURL: Bundle.main.sharedSupportURL
        )
        refreshSkin()
      } else if SquirrelSkinManager.shared.interactiveMoodEnabled &&
                SquirrelSkinManager.shared.applyPreloadedMoodSkinIfReady() {
        refreshSkin()
      }
    }
    currentScreen()
    let theme = view.currentTheme
    if theme.native || view.darkTheme.available {
      self.appearance = NSApp.effectiveAppearance
    } else {
      // user configured only a light theme, set window appearance to light.
      self.appearance = NSAppearance(named: .aqua)
    }

    let hasPreeditText = isExpanded ? !preedit.isEmpty : (view.preeditRange.length > 0)
    let reserveChevron = !isExpanded && view.canExpandGrid
    let skinInsets: SkinEdgeInsets? = vertical ? nil : theme.skinInsets(hasPreedit: hasPreeditText, expanded: isExpanded, reserveChevron: reserveChevron)
    let skinMinSize: NSSize? = vertical ? nil : theme.skinMinimumSize(expanded: isExpanded)
    if skinInsets != nil {
      view.textView.textContainerInset = .zero
      self.hasShadow = false
    } else {
      view.textView.textContainerInset = theme.edgeInset
      self.hasShadow = true
    }

    var textWidth = maxTextWidth()
    // Measure natural text height before constraining the panel.
    view.textContainer.size = NSSize(width: textWidth, height: .greatestFiniteMagnitude)

    // Do not let NSTextView shrink the container to the current view width; it can loop or hide text.
    view.textContainer.widthTracksTextView = false
    view.textContainer.heightTracksTextView = false

    view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)
    view.textView.bounds.origin = .zero

    var contentRect = isExpanded ? NSRect(origin: .zero, size: gridView.preferredGridSize) : view.contentRect

    // Compute the largest size possible for a giant panel
    var naturalPanelSize = NSSize.zero
    if let skinInsets {
      naturalPanelSize.width = max(skinMinSize?.width ?? 0, contentRect.width + skinInsets.left + skinInsets.right)
      naturalPanelSize.height = max(skinMinSize?.height ?? 0, contentRect.height + skinInsets.top + skinInsets.bottom)
    } else if vertical && !isExpanded {
      naturalPanelSize.width = contentRect.height + theme.edgeInset.height * 2
      naturalPanelSize.height = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
    } else {
      naturalPanelSize.width = contentRect.width + theme.edgeInset.width * 2 + (isExpanded ? 0 : theme.pagingOffset)
      naturalPanelSize.height = contentRect.height + theme.edgeInset.height * 2
    }

    let maxAllowedWidth = screenRect.width * 0.95
    let maxAllowedHeight = screenRect.height * 0.95

    let requiresFullScreen = naturalPanelSize.width > maxAllowedWidth || naturalPanelSize.height > maxAllowedHeight

    if requiresFullScreen {
      // Expand line length before fullscreen scaling to avoid wasting screen space on narrow text.
      let area = contentRect.width * contentRect.height
      let screenRatio = maxAllowedWidth / maxAllowedHeight

      let optimalTextWidth: CGFloat
      if vertical {
        // Width = screen height in vertical mode
        optimalTextWidth = sqrt(area / screenRatio)
      } else {
        optimalTextWidth = sqrt(area * screenRatio)
      }

      // If there's extra room for text, tighten the layout
      if optimalTextWidth > textWidth {
        textWidth = optimalTextWidth
        view.textContainer.size = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
        view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)

        contentRect = view.contentRect

        if vertical {
          naturalPanelSize.width = contentRect.height + theme.edgeInset.height * 2
          naturalPanelSize.height = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
        } else {
          naturalPanelSize.width = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
          naturalPanelSize.height = contentRect.height + theme.edgeInset.height * 2
        }
      }
    }

    var panelRect = NSRect.zero

    if requiresFullScreen {
      let scaleX = maxAllowedWidth / naturalPanelSize.width
      let scaleY = maxAllowedHeight / naturalPanelSize.height
      let scale = min(scaleX, scaleY)

      panelRect.size = NSSize(width: naturalPanelSize.width * scale, height: naturalPanelSize.height * scale)

      panelRect.origin = NSPoint(
        x: screenRect.minX + (screenRect.width - panelRect.width) / 2,
        y: screenRect.minY + (screenRect.height - panelRect.height) / 2
      )

      maxHeight = 0
    } else {
      if theme.memorizeSize && (vertical && position.midY / screenRect.height < 0.5) ||
          (vertical && position.minX + max(contentRect.width, maxHeight) + theme.edgeInset.width * 2 > screenRect.maxX) {
        if contentRect.width >= maxHeight {
          maxHeight = contentRect.width
        } else {
          contentRect.size.width = maxHeight
          if vertical {
            naturalPanelSize.height = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
          } else {
            naturalPanelSize.width = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
          }
        }
      }

      panelRect.size = naturalPanelSize

      if isExpanded, !vertical, let anchor = collapsedAnchorFrame {
        // Anchor-locked in-place expansion: keep position stable relative to the collapsed bar
        // so chat boxes near the bottom of the screen never jump wildly.
        panelRect.origin.x = anchor.minX
        let wasAboveCursor = (anchor.minY >= position.minY - 2)
        if wasAboveCursor {
          // Bottom edge stays locked; panel grows smoothly upward in-place
          panelRect.origin.y = anchor.minY
        } else {
          // Top edge stays locked; panel grows smoothly downward
          let downY = anchor.maxY - panelRect.height
          if downY >= screenRect.minY {
            panelRect.origin.y = downY
          } else if screenRect.minY + panelRect.height <= position.minY + 4 {
            panelRect.origin.y = screenRect.minY
          } else {
            // Not enough room below cursor without covering typed line; place cleanly above normalized line
            panelRect.origin.y = position.maxY + SquirrelTheme.offsetHeight
          }
        }
        if panelRect.maxX > screenRect.maxX { panelRect.origin.x = screenRect.maxX - panelRect.width }
        if panelRect.minX < screenRect.minX { panelRect.origin.x = screenRect.minX }
        if panelRect.maxY > screenRect.maxY { panelRect.origin.y = screenRect.maxY - panelRect.height }
        if panelRect.minY < screenRect.minY { panelRect.origin.y = screenRect.minY }
      } else {
        if vertical {
          // Anchor vertical panels on one side of the cursor to avoid jumping while typing.
          if position.midY / screenRect.height >= 0.5 {
            panelRect.origin.y = position.minY - SquirrelTheme.offsetHeight - panelRect.height + theme.pagingOffset
          } else {
            panelRect.origin.y = position.maxY + SquirrelTheme.offsetHeight
          }
          panelRect.origin.x = position.minX - panelRect.width - SquirrelTheme.offsetHeight
          if view.preeditRange.length > 0, let preeditTextRange = view.convert(range: view.preeditRange) {
            let preeditRect = view.contentRect(range: preeditTextRange)
            panelRect.origin.x += preeditRect.height + theme.edgeInset.width
          }
        } else {
          panelRect.origin = NSPoint(x: position.minX - theme.pagingOffset, y: position.minY - SquirrelTheme.offsetHeight - panelRect.height)
        }

        if panelRect.maxX > screenRect.maxX { panelRect.origin.x = screenRect.maxX - panelRect.width }
        if panelRect.minX < screenRect.minX { panelRect.origin.x = screenRect.minX }
        if panelRect.minY < screenRect.minY {
          if vertical { panelRect.origin.y = screenRect.minY } else { panelRect.origin.y = position.maxY + SquirrelTheme.offsetHeight }
        }
        if panelRect.maxY > screenRect.maxY { panelRect.origin.y = screenRect.maxY - panelRect.height }
        if panelRect.minY < screenRect.minY { panelRect.origin.y = screenRect.minY }
        collapsedAnchorFrame = panelRect
      }
    }

    self.setFrame(panelRect, display: true)

    // Keep the window frame at the scaled physical size while drawing in natural coordinates through bounds.
    contentView!.frame = NSRect(origin: .zero, size: panelRect.size)
    contentView!.bounds = NSRect(origin: .zero, size: naturalPanelSize)

    if vertical {
      contentView!.boundsRotation = -90
      contentView!.setBoundsOrigin(NSPoint(x: 0, y: naturalPanelSize.width))
    } else {
      contentView!.boundsRotation = 0
      contentView!.setBoundsOrigin(.zero)
    }

    view.textView.boundsRotation = 0
    view.textView.setBoundsOrigin(.zero)

    // Subviews must read the post-rotation bounds; Cocoa adjusts the origin and swaps dimensions in vertical mode.
    let subviewFrame = contentView!.bounds
    view.frame = subviewFrame

    var textFrame = subviewFrame
    if let skinInsets {
      textFrame.origin.x = skinInsets.left
      // contentView is not flipped (origin at bottom-left), so bottom inset is y-origin.
      textFrame.origin.y = skinInsets.bottom
      textFrame.size.width = max(1, subviewFrame.width - skinInsets.left - skinInsets.right)
      textFrame.size.height = max(1, subviewFrame.height - skinInsets.top - skinInsets.bottom)
    } else if isExpanded {
      textFrame = subviewFrame.insetBy(dx: theme.edgeInset.width, dy: theme.edgeInset.height)
    } else {
      textFrame.size.width -= theme.pagingOffset
      textFrame.origin.x += theme.pagingOffset
    }
    if isExpanded {
      gridView.frame = textFrame
    } else {
      view.textView.frame = textFrame
    }

    if theme.translucency && skinInsets == nil {
      var backFrame = subviewFrame
      backFrame.size.width += theme.pagingOffset
      back.frame = backFrame
      back.appearance = NSApp.effectiveAppearance
      back.isHidden = false
    } else {
      back.isHidden = true
    }

    invalidateShadow()
    isPanelVisible = true
    wasExpandedOnLastShow = isExpanded
    syncLiveActorIfNeeded(showNow: true)

    let placedAboveCursor = (panelRect.minY >= position.minY - 2)
    if !wasVisible {
      // Smooth GPU fade + micro-float entrance when candidate panel opens
      self.alphaValue = 0.0
      orderFront(nil)
      if let rootLayer = contentView?.layer {
        let slide = CABasicAnimation(keyPath: "transform.translation.y")
        slide.fromValue = placedAboveCursor ? -6.0 : 6.0
        slide.toValue = 0.0
        slide.duration = 0.14
        slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
        rootLayer.add(slide, forKey: "panelEntranceSlide")
      }
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.13
        ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
        self.animator().alphaValue = theme.alpha
      }
    } else if expansionChanged {
      // Smooth GPU spring-ease transition when expanding / collapsing multi-row grid
      self.alphaValue = theme.alpha
      orderFront(nil)
      if let rootLayer = contentView?.layer {
        let slide = CABasicAnimation(keyPath: "transform.translation.y")
        let offset: CGFloat = isExpanded ? (placedAboveCursor ? -10.0 : 10.0) : (placedAboveCursor ? 6.0 : -6.0)
        slide.fromValue = offset
        slide.toValue = 0.0
        slide.duration = 0.16
        slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.18, 0.95, 0.28, 1.0)
        rootLayer.add(slide, forKey: "panelExpandSlide")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.72
        fade.toValue = 1.0
        fade.duration = 0.14
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        rootLayer.add(fade, forKey: "panelExpandFade")
      }
    } else {
      self.alphaValue = theme.alpha
      orderFront(nil)
    }
    // voila!
  }

  func show(status message: String) {
    let theme = view.currentTheme
    let text = NSMutableAttributedString(string: message, attributes: theme.attrs)
    text.addAttribute(.paragraphStyle, value: theme.paragraphStyle, range: NSRange(location: 0, length: text.length))
    view.textContentStorage.attributedString = text
    view.textView.setLayoutOrientation(vertical ? .vertical : .horizontal)
    view.drawView(candidateRanges: [NSRange(location: 0, length: text.length)], hilightedIndex: -1,
                  preeditRange: .empty, highlightedPreeditRange: .empty, canPageUp: false, canPageDown: false)
    show()

    statusTimer?.invalidate()
    statusTimer = Timer.scheduledTimer(withTimeInterval: SquirrelTheme.showStatusDuration, repeats: false) { [weak self] _ in
      self?.hide()
    }
  }

  func replace(placeholder: String, in text: NSMutableAttributedString, with replacement: NSAttributedString) {
    let string = text.string
    for range in string.ranges(of: placeholder).reversed() {
      text.replaceCharacters(in: convert(range: range, in: string), with: replacement)
    }
  }

  func preventLineBreaks(in text: NSMutableAttributedString) {
    let string = text.string
    let range = convert(range: string.dropFirst().startIndex..<string.endIndex, in: string)
    text.addAttribute(.noBreak, value: true, range: range)
  }

  func convert(range: Range<String.Index>, in string: String) -> NSRange {
    let startPos = range.lowerBound.utf16Offset(in: string)
    let endPos = range.upperBound.utf16Offset(in: string)
    return NSRange(location: startPos, length: endPos - startPos)
  }

  static func makeBackgroundView() -> NSView {
    if #available(macOS 26.0, *) {
      let glassView = NSGlassEffectView()
      glassView.style = .regular
      return glassView
    } else {
      let visualEffectView = NSVisualEffectView()
      visualEffectView.blendingMode = .behindWindow
      visualEffectView.material = .hudWindow
      visualEffectView.state = .active
      return visualEffectView
    }
  }
}

extension SquirrelPanel {
  // Keep the standalone preview and IMK client on the same candidate indices.
  func expandCandidates(session: RimeSessionId) -> Bool {
    let rimeAPI = rime_get_api_stdbool().pointee
    guard session != 0 else { return false }
    var ctx = RimeContext_stdbool.rimeStructInit()
    guard rimeAPI.get_context(session, &ctx) else { return false }
    let numCands = Int(ctx.menu.num_candidates)
    let isLast = ctx.menu.is_last_page
    let globalHighlighted = Int(ctx.menu.page_no * ctx.menu.page_size + ctx.menu.highlighted_candidate_index)
    _ = rimeAPI.free_context(&ctx)

    guard numCands > 1 || !isLast else { return false }
    let allItems = fetchAllCandidates(session: session, maxCount: 120)
    guard allItems.count > 1 else { return false }
    enterExpandedMode(items: allItems, initialGlobalIndex: globalHighlighted)
    return true
  }

  private func fetchAllCandidates(session: RimeSessionId, maxCount: Int) -> [ExpandedCandidateItem] {
    let rimeAPI = rime_get_api_stdbool().pointee
    guard session != 0 else { return [] }
    var iter = RimeCandidateListIterator()
    guard rimeAPI.candidate_list_begin(session, &iter) else { return [] }
    let baseFont = gridView.font as CTFont
    var result: [ExpandedCandidateItem] = []
    result.reserveCapacity(min(maxCount, 40))
    var scanned = 0
    let maxScan = maxCount * 2
    while result.count < maxCount && scanned < maxScan && rimeAPI.candidate_list_next(&iter) {
      scanned += 1
      let text = iter.candidate.text.map { String(cString: $0) } ?? ""
      guard SquirrelInputController.hasRenderableGlyphs(for: text, baseFont: baseFont) else {
        continue
      }
      let comment = iter.candidate.comment.map { String(cString: $0) } ?? ""
      result.append(ExpandedCandidateItem(globalIndex: Int(iter.index), text: text, comment: comment))
    }
    rimeAPI.candidate_list_end(&iter)
    return result
  }

  func openLookup(session: RimeSessionId) {
    if isLookingUp { exitExpandedMode(); return }
    if !isExpanded && !expandCandidates(session: session) {
      lookupOnly = !isPanelVisible
      preedit = ""
      enterExpandedMode(items: [], initialGlobalIndex: 0)
    }
    gridView.switchTab(.aiLookup)
    relayoutExpandedGrid()
  }

  // Called by both hosts. Only the host-specific insertion and redraw differ.
  func insertLookupResult(_ item: ExpandedCandidateItem, session: RimeSessionId,
                          insert: (String) -> Void, refresh: () -> Void) -> Bool {
    guard isLookingUp, let text = item.directCommitText, let pinyin = item.aiPinyin else { return false }
    let api = rime_get_api_stdbool().pointee
    if session != 0 {
      api.clear_composition(session)
      api.set_property(session, "ice_boundary", UUID().uuidString)
    }
    hide()
    insert(text)
    SquirrelCustomPhraseStore.saveIfNeeded(char: text, pinyin: pinyin)
    refresh()
    return true
  }

  func pasteLookup(_ text: String) {
    guard isLookingUp else { return }
    guard gridView.aiComposingPreedit.isEmpty else {
      gridView.showLookupHint("先确认或取消拼音，再粘贴")
      return
    }
    let line = text.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
    gridView.appendAIQueryText(line)
    relayoutExpandedGrid()
  }

  func handleGridKey(_ event: NSEvent, select: (ExpandedCandidateItem) -> Bool) -> Bool {
    if event.keyCode == 48 && event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
      if gridView.lookupWithoutCandidates { exitExpandedMode(); return true }
      gridView.cycleTab(forward: !event.modifierFlags.contains(.shift))
      relayoutExpandedGrid()
      return true
    }
    if isLookingUp {
      let before = gridView.preferredGridSize
      if event.keyCode == 53 && gridView.aiComposingPreedit.isEmpty {
        exitExpandedMode()
      } else {
        lookupInput.handle(event, grid: gridView, select: select)
        if isExpanded && gridView.preferredGridSize != before { relayoutExpandedGrid() }
      }
      return true
    }
    let keyCode = event.keyCode
    let pureModifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if pureModifiers.isEmpty {
      switch keyCode {
      case 123: // Left arrow
        gridView.moveHorizontal(delta: -1)
        return true
      case 124: // Right arrow
        gridView.moveHorizontal(delta: 1)
        return true
      case 125: // Down arrow
        _ = gridView.moveVertical(deltaRow: 1)
        return true
      case 126: // Up arrow
        if !gridView.moveVertical(deltaRow: -1) {
          exitExpandedMode()
        }
        return true
      case 33: // '[' previous Radical/Stroke filter chip
        if gridView.filterChips.count > 1 {
          gridView.cycleFilterChip(forward: false)
          return true
        }
      case 30: // ']' next Radical/Stroke filter chip
        if gridView.filterChips.count > 1 {
          gridView.cycleFilterChip(forward: true)
          return true
        }
      case 49, 36, 76: // Space, Return, Keypad Enter
        if let item = gridView.selectedItem {
          _ = select(item)
        }
        return true
      case 53: // Escape collapses back to single-row bar
        exitExpandedMode()
        return true
      default:
        if let chars = event.charactersIgnoringModifiers,
           chars.count == 1,
           let num = Int(chars), (1...9).contains(num),
           let targetItem = gridView.itemForRowShortcut(num) {
          _ = select(targetItem)
          return true
        }
      }
    }
    // Any other typing key exits expanded grid and continues normal Rime input
    exitExpandedMode()
    return false
  }
}

// A lookup never drives the document's Rime session. Its marked text, caret,
// selected segments and candidate page stay intact until the user returns.
private final class LookupInput {
  private let api = rime_get_api_stdbool().pointee
  private(set) var session: RimeSessionId = 0

  func finish() {
    if session != 0 { _ = api.destroy_session(session) }
    session = 0
  }

  // select_schema also records a global preference. An internal editor must
  // not become the default schema of the next document.
  private func selectReadOnlySchema() -> Bool {
    var config = RimeConfig()
    guard api.user_config_open("user", &config) else { return false }
    defer { _ = api.config_close(&config) }
    let key = "var/previously_selected_schema"
    let previous = api.config_get_cstring(&config, key).map { String(cString: $0) }
    guard api.select_schema(session, "ice_lookup") else { return false }
    if let previous {
      _ = api.config_set_string(&config, key, previous)
    } else {
      _ = api.config_clear(&config, key)
    }
    _ = api.config_clear(&config, "var/schema_access_time/ice_lookup")
    return true
  }

  func select(_ index: Int, grid: SquirrelExpandedGridView) {
    guard session != 0, api.select_candidate_on_current_page(session, index) else { return }
    update(grid)
  }

  private func update(_ grid: SquirrelExpandedGridView) {
    var commit = RimeCommit.rimeStructInit()
    if api.get_commit(session, &commit) {
      if let text = commit.text { grid.appendAIQueryText(String(cString: text)) }
      _ = api.free_commit(&commit)
    }
    var ctx = RimeContext_stdbool.rimeStructInit()
    guard api.get_context(session, &ctx) else {
      grid.updateAIComposing(preedit: "", candidates: [], highlighted: 0)
      return
    }
    defer { _ = api.free_context(&ctx) }
    let words = (0..<min(5, Int(ctx.menu.num_candidates))).map {
      ctx.menu.candidates[$0].text.map { String(cString: $0) } ?? ""
    }
    grid.updateAIComposing(preedit: ctx.composition.preedit.map { String(cString: $0) } ?? "",
                           candidates: words, highlighted: Int(ctx.menu.highlighted_candidate_index))
  }

  func handle(_ event: NSEvent, grid: SquirrelExpandedGridView, select: (ExpandedCandidateItem) -> Bool) {
    let char = event.charactersIgnoringModifiers?.first
    if grid.aiComposingPreedit.isEmpty {
      switch event.keyCode {
      case 36, 76:
        if let item = grid.selectedItem { _ = select(item) }
        else { grid.triggerInlineAISearch() }
        return
      case 51: _ = grid.backspaceAIQuery(); return
      case 117: _ = grid.backspaceAIQuery(forward: true); return
      case 115: grid.moveQueryCaret(-grid.aiQuery.count); return
      case 119: grid.moveQueryCaret(grid.aiQuery.count); return
      case 123, 124:
        let step = event.keyCode == 123 ? -1 : 1
        if grid.selectedItem == nil { grid.moveQueryCaret(step) }
        else { grid.moveHorizontal(delta: step) }
        return
      case 125, 126: _ = grid.moveVertical(deltaRow: event.keyCode == 125 ? 1 : -1); return
      case 49:
        if let item = grid.selectedItem { _ = select(item) }
        else { grid.appendAIQueryText(" ") }
        return
      default:
        if let n = char?.wholeNumberValue, let item = grid.itemForRowShortcut(n) {
          _ = select(item)
          return
        }
      }
    }
    if event.keyCode == 53 {
      if session != 0 { api.clear_composition(session) }
      grid.updateAIComposing(preedit: "", candidates: [], highlighted: 0)
      return
    }
    if session == 0 || !api.find_session(session) {
      session = api.create_session()
      guard session != 0 else { return }
      guard selectReadOnlySchema() else {
        finish()
        grid.showLookupHint("找字方案未加载，请重新部署输入法")
        return
      }
      api.set_option(session, "incognito", true)
      api.set_option(session, "ascii_mode", false)
      api.set_option(session, "soft_cursor", false)
    }
    // Confirm the local spelling first. Only a subsequent Return sends the description.
    let confirm = (event.keyCode == 36 || event.keyCode == 76) && !grid.aiComposingCandidates.isEmpty
    let key: UInt32 = confirm ? 32 : SquirrelKeycode.osxKeycodeToRime(
      keycode: event.keyCode, keychar: char, shift: event.modifierFlags.contains(.shift), caps: false)
    if key != 0 && api.process_key(session, Int32(key), 0) {
      update(grid)
    } else if let char, char.isASCII && char >= " " {
      grid.appendAIQueryText(String(char))
    }
  }
}
