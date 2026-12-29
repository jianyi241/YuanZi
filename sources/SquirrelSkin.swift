//
//  SquirrelSkin.swift
//  Squirrel
//
//  Dynamic image & APNG skin engine for Squirrel (supports ssfconv -t squirrel bundles).
//

import AppKit
import ImageIO
import QuartzCore

struct SkinEdgeInsets: Equatable {
  let top: CGFloat
  let bottom: CGFloat
  let left: CGFloat
  let right: CGFloat

  static let zero = SkinEdgeInsets(top: 0, bottom: 0, left: 0, right: 0)
}

struct SkinOverlaySpec: Decodable {
  let image: String
  let width: CGFloat
  let height: CGFloat
  let top: CGFloat
  let bottom: CGFloat
  let left: CGFloat
  let right: CGFloat
  let topAnchor: Int
  let bottomAnchor: Int
  let leftAnchor: Int
  let rightAnchor: Int

  func frame(in panelSize: NSSize) -> NSRect {
    let x: CGFloat
    if rightAnchor == 2 || (leftAnchor == 0 && rightAnchor > 0 && left == 0) {
      x = panelSize.width - right - width
    } else if leftAnchor == 3 {
      x = (panelSize.width - width) / 2 + left - right
    } else {
      x = left
    }

    let y: CGFloat
    if bottomAnchor == 2 || (topAnchor == 0 && bottomAnchor > 0) {
      y = panelSize.height - bottom - height
    } else if topAnchor == 3 {
      y = (panelSize.height - height) / 2 + top - bottom
    } else {
      y = top
    }

    return NSRect(x: x, y: y, width: width, height: height)
  }
}

struct SkinPagingButtonSpec: Decodable {
  let normalImage: String
  let disabledImage: String
  let width: CGFloat
  let height: CGFloat
  let top: CGFloat
  let bottom: CGFloat
  let left: CGFloat
  let right: CGFloat
  let topAnchor: Int
  let bottomAnchor: Int
  let leftAnchor: Int
  let rightAnchor: Int

  func frame(in panelSize: NSSize) -> NSRect {
    let overlay = SkinOverlaySpec(
      image: normalImage, width: width, height: height,
      top: top, bottom: bottom, left: left, right: right,
      topAnchor: topAnchor, bottomAnchor: bottomAnchor,
      leftAnchor: leftAnchor, rightAnchor: rightAnchor
    )
    return overlay.frame(in: panelSize)
  }
}

struct SkinMarginSpec: Decodable {
  let top: CGFloat
  let bottom: CGFloat
  let left: CGFloat
  let right: CGFloat
}

struct SkinSchemeSpec: Decodable {
  let backgroundImage: String
  let imageWidth: CGFloat
  let imageHeight: CGFloat
  let stretchModeH: Int
  let stretchLeft: CGFloat
  let stretchRight: CGFloat
  let stretchModeV: Int
  let stretchTop: CGFloat
  let stretchBottom: CGFloat
  let pinyinMargin: SkinMarginSpec
  let candidateMargin: SkinMarginSpec
  let overlays: [SkinOverlaySpec]
  let pageUp: SkinPagingButtonSpec?
  let pageDown: SkinPagingButtonSpec?

  func textInsets(hasPreedit: Bool, isLinear: Bool = true) -> SkinEdgeInsets {
    let bottomInset = max(0, candidateMargin.bottom)
    let leftInset = max(0, max(pinyinMargin.left, candidateMargin.left))
    let rightInset = max(0, max(pinyinMargin.right, candidateMargin.right))
    let topInset: CGFloat
    if hasPreedit {
      topInset = max(0, pinyinMargin.top)
    } else if isLinear {
      // Single-row inline-preedit mode: vertically center the single candidate row inside the sleek capsule!
      topInset = max(0, pinyinMargin.top + 17.5)
    } else {
      // Expanded grid without preedit header: start neatly near top of vertical bubble
      topInset = max(0, pinyinMargin.top + 2.0)
    }
    return SkinEdgeInsets(top: topInset, bottom: bottomInset, left: leftInset, right: rightInset)
  }

  var minimumPanelSize: NSSize {
    let minW = max(stretchLeft + stretchRight + 16, imageWidth * 0.55)
    let minH = max(imageHeight, stretchTop + stretchBottom + 4)
    return NSSize(width: minW, height: minH)
  }

  /// Normalized contentsCenter rect for 9-patch CALayer stretching (in unit coordinates).
  func contentsCenter(flipped: Bool) -> CGRect {
    guard imageWidth > 0, imageHeight > 0 else {
      return CGRect(x: 0, y: 0, width: 1, height: 1)
    }
    let centerW = max(1, imageWidth - stretchLeft - stretchRight)
    let centerH = max(1, imageHeight - stretchTop - stretchBottom)
    let x = min(max(0, stretchLeft / imageWidth), 1)
    let w = min(max(0.001, centerW / imageWidth), 1 - x)
    let y: CGFloat
    if flipped {
      y = min(max(0, stretchTop / imageHeight), 1)
    } else {
      y = min(max(0, stretchBottom / imageHeight), 1)
    }
    let h = min(max(0.001, centerH / imageHeight), 1 - y)
    return CGRect(x: x, y: y, width: w, height: h)
  }
}

struct SkinDisplaySpec: Decodable {
  let fontName: String?
  let fontSize: CGFloat?
  let pinyinColor: String?
  let candidateColor: String?
  let highlightedCandidateColor: String?
  let commentColor: String?
}

struct SkinLiveActorSpec: Decodable {
  let html: String
  let poster: String
  let side: String // "left" or "right"
  let size: CGFloat
  let expandedSize: CGFloat?
  let offsetX: CGFloat?
  let offsetY: CGFloat?
}

struct SkinManifest: Decodable {
  let name: String
  let version: String?
  let author: String?
  let liveActor: SkinLiveActorSpec?
  let display: SkinDisplaySpec?
  let horizontal: SkinSchemeSpec?
  let vertical: SkinSchemeSpec?
}

final class SkinImageAsset {
  let frames: [CGImage]
  let atlasSheet: SkinFrames.AtlasSheet?
  let delays: [CFTimeInterval]
  let scale: CGFloat
  let totalDuration: CFTimeInterval

  var isAnimated: Bool {
    if let sheet = atlasSheet { return sheet.rects.count > 1 }
    return frames.count > 1
  }

  var firstFrame: CGImage? {
    if let sheet = atlasSheet { return sheet.poster ?? sheet.atlas }
    return frames.first
  }

  init?(url: URL, scale: CGFloat) {
    if url.pathExtension == "yza" {
      guard let sheet = SkinFrames.readAtlasSheet(url) else { return nil }
      self.atlasSheet = sheet
      self.frames = []
      self.delays = Array(repeating: sheet.delay, count: sheet.rects.count)
      self.totalDuration = max(0.05, Double(sheet.rects.count) * sheet.delay)
      self.scale = scale
      return
    }
    self.atlasSheet = nil
    if url.pathExtension == "yzf" {
      guard let decoded = SkinFrames.read(url) else { return nil }
      frames = decoded
      delays = Array(repeating: 1.0/60, count: decoded.count)
      totalDuration = Double(decoded.count)/60
      self.scale = scale
      return
    }
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
      return nil
    }
    let count = CGImageSourceGetCount(source)
    guard count > 0 else { return nil }

    var decodedFrames: [CGImage] = []
    var decodedDelays: [CFTimeInterval] = []
    decodedFrames.reserveCapacity(count)
    decodedDelays.reserveCapacity(count)

    for idx in 0..<count {
      guard let image = CGImageSourceCreateImageAtIndex(source, idx, nil) else {
        continue
      }
      decodedFrames.append(image)

      var delay: CFTimeInterval = 1.0 / 24.0
      if let props = CGImageSourceCopyPropertiesAtIndex(source, idx, nil) as? [CFString: Any] {
        if let webpProps = props[kCGImagePropertyWebPDictionary] as? [CFString: Any] {
          if let unclamped = webpProps[kCGImagePropertyWebPUnclampedDelayTime] as? Double, unclamped > 0.005 {
            delay = unclamped
          } else if let clamped = webpProps[kCGImagePropertyWebPDelayTime] as? Double, clamped > 0.005 {
            delay = clamped
          }
        } else if let pngProps = props[kCGImagePropertyPNGDictionary] as? [CFString: Any] {
          if let unclamped = pngProps[kCGImagePropertyAPNGUnclampedDelayTime] as? Double, unclamped > 0.005 {
            delay = unclamped
          } else if let clamped = pngProps[kCGImagePropertyAPNGDelayTime] as? Double, clamped > 0.005 {
            delay = clamped
          }
        } else if let gifProps = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
          if let unclamped = gifProps[kCGImagePropertyGIFUnclampedDelayTime] as? Double, unclamped > 0.005 {
            delay = unclamped
          } else if let clamped = gifProps[kCGImagePropertyGIFDelayTime] as? Double, clamped > 0.005 {
            delay = clamped
          }
        }
      }
      decodedDelays.append(delay)
    }

    guard !decodedFrames.isEmpty else { return nil }
    // Earlier exports quantized 1/60 s to 16 ms. User-installed copies
    // take priority over bundled skins, so restore their two-second loop in memory.
    if decodedDelays.count == 120, url.deletingLastPathComponent().lastPathComponent.hasPrefix("columbina_"),
       ["columbina_actor_h_double@2x.png", "columbina_actor_vertical@2x.png", "singing_notes@2x.png"].contains(url.lastPathComponent),
       decodedDelays.allSatisfy({ abs($0 - 0.016) < 0.000001 }) {
      decodedDelays = Array(repeating: 1.0 / 60, count: decodedDelays.count)
    }
    self.frames = decodedFrames
    self.delays = decodedDelays
    self.scale = scale
    self.totalDuration = max(0.05, decodedDelays.reduce(0, +))
  }

  func apply(to layer: CALayer) {
    layer.contentsScale = scale
    layer.contentsGravity = .resize
    if let sheet = atlasSheet {
      layer.contents = sheet.atlas
      layer.contentsRect = sheet.rects.first ?? CGRect(x: 0, y: 0, width: 1, height: 1)
      if let anim = makeAnimation() {
        layer.add(anim, forKey: "apng")
      }
    } else {
      layer.contents = frames.first
      layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
      if let anim = makeAnimation() {
        layer.add(anim, forKey: "apng")
      }
    }
  }

  func makeAnimation() -> CAKeyframeAnimation? {
    guard isAnimated else { return nil }
    var keyTimes: [NSNumber] = []
    keyTimes.reserveCapacity(delays.count + 1)
    var elapsed: CFTimeInterval = 0
    for delay in delays {
      keyTimes.append(NSNumber(value: elapsed / totalDuration))
      elapsed += delay
    }
    keyTimes.append(NSNumber(value: 1.0))

    if let sheet = atlasSheet {
      var values: [NSValue] = sheet.rects.map { NSValue(rect: $0) }
      if let first = sheet.rects.first {
        values.append(NSValue(rect: first))
      }
      let anim = CAKeyframeAnimation(keyPath: "contentsRect")
      anim.values = values
      anim.keyTimes = keyTimes
      anim.duration = totalDuration
      anim.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 24)
      anim.calculationMode = .discrete
      anim.repeatCount = .infinity
      anim.isRemovedOnCompletion = false
      return anim
    }

    var values: [Any] = frames
    if let first = frames.first {
      values.append(first)
    }

    let anim = CAKeyframeAnimation(keyPath: "contents")
    anim.values = values
    anim.keyTimes = keyTimes
    anim.duration = totalDuration
    anim.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 24)
    anim.calculationMode = .discrete
    anim.repeatCount = .infinity
    anim.isRemovedOnCompletion = false
    return anim
  }
}

final class SquirrelSkin {
  let directoryURL: URL
  let manifest: SkinManifest
  private var assetCache: [String: SkinImageAsset] = [:]
  private var bubbleInsetCache: [String: SkinEdgeInsets] = [:]

  static func directoryHasAtlas(_ dir: URL) -> Bool {
    guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return false }
    return items.contains { $0.hasSuffix(".yza") }
  }

  init?(directoryURL: URL) {
    let manifestURL = directoryURL.appendingPathComponent("skin.json")
    guard let data = try? Data(contentsOf: manifestURL),
          let manifest = try? JSONDecoder().decode(SkinManifest.self, from: data) else {
      return nil
    }
    self.directoryURL = directoryURL
    self.manifest = manifest
  }

  static func resolve(named skinName: String, userDir: URL, sharedSupportURL: URL?) -> SquirrelSkin? {
    let fm = FileManager.default
    var candidates: [URL] = []

    if skinName.hasPrefix("/") || skinName.hasPrefix("~") {
      let expanded = (skinName as NSString).expandingTildeInPath
      candidates.append(URL(fileURLWithPath: expanded, isDirectory: true))
    } else {
      let userSkinDir = userDir.appendingPathComponent("skins", isDirectory: true).appendingPathComponent(skinName, isDirectory: true)
      let sharedSkinDir = sharedSupportURL?.appendingPathComponent("skins", isDirectory: true).appendingPathComponent(skinName, isDirectory: true)
      // Prefer bundled .yza sprite-sheet skin over stale legacy raw-APNG copies in ~/Library/Rime/skins
      if let sharedSkinDir, directoryHasAtlas(sharedSkinDir), !directoryHasAtlas(userSkinDir) {
        candidates.append(sharedSkinDir)
        candidates.append(userSkinDir)
      } else {
        candidates.append(userSkinDir)
        if let sharedSkinDir {
          candidates.append(sharedSkinDir)
        }
      }
      if let res = Bundle.main.resourceURL {
        candidates.append(res.appendingPathComponent("skins", isDirectory: true).appendingPathComponent(skinName, isDirectory: true))
      }
    }

    for dir in candidates {
      var isDir: ObjCBool = false
      if fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
        if let skin = SquirrelSkin(directoryURL: dir) {
          return skin
        }
      }
    }
    return nil
  }

  func scheme(linear: Bool) -> SkinSchemeSpec? {
    if linear {
      return manifest.horizontal ?? manifest.vertical
    } else {
      return manifest.vertical ?? manifest.horizontal
    }
  }

  func asset(named filename: String) -> SkinImageAsset? {
    if let cached = assetCache[filename] {
      return cached
    }
    let nsName = filename as NSString
    let ext = nsName.pathExtension
    let stem = nsName.deletingPathExtension
    let retinaName = ext.isEmpty ? "\(stem)@2x" : "\(stem)@2x.\(ext)"
    let retinaURL = directoryURL.appendingPathComponent(retinaName)
    let normalURL = directoryURL.appendingPathComponent(filename)

    let loaded: SkinImageAsset?
    let atlas = retinaURL.deletingPathExtension().appendingPathExtension("yza")
    let webp = retinaURL.deletingPathExtension().appendingPathExtension("webp")
    let packed = retinaURL.deletingPathExtension().appendingPathExtension("yzf")
    if FileManager.default.fileExists(atPath: atlas.path),
       let asset = SkinImageAsset(url: atlas, scale: 2.0) {
      loaded = asset
    } else if FileManager.default.fileExists(atPath: webp.path),
       let asset = SkinImageAsset(url: webp, scale: 2.0) {
      loaded = asset
    } else if FileManager.default.fileExists(atPath: packed.path),
       let asset = SkinImageAsset(url: packed, scale: 2.0) {
      loaded = asset
    } else if FileManager.default.fileExists(atPath: retinaURL.path),
       let asset = SkinImageAsset(url: retinaURL, scale: 2.0) {
      loaded = asset
    } else if FileManager.default.fileExists(atPath: normalURL.path),
              let asset = SkinImageAsset(url: normalURL, scale: 1.0) {
      loaded = asset
    } else {
      loaded = nil
    }

    if let loaded {
      assetCache[filename] = loaded
    }
    return loaded
  }

  /// Measure transparent padding around the bubble artwork so the pure vector border
  /// aligns sub-pixel accurately with protruding character/note overlays.
  func bubbleInsets(for spec: SkinSchemeSpec, linear: Bool) -> SkinEdgeInsets {
    if let cached = bubbleInsetCache[spec.backgroundImage] {
      return cached
    }
    let fallback = linear
      ? SkinEdgeInsets(top: 40.5, bottom: 29.5, left: 9.5, right: 21.5)
      : SkinEdgeInsets(top: 33.5, bottom: 28.5, left: 10.5, right: 22.5)

    guard let bgAsset = asset(named: spec.backgroundImage),
          let img = bgAsset.firstFrame else {
      bubbleInsetCache[spec.backgroundImage] = fallback
      return fallback
    }

    let w = img.width
    let h = img.height
    guard w > 4, h > 4 else {
      bubbleInsetCache[spec.backgroundImage] = fallback
      return fallback
    }

    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let ctx = CGContext(
      data: &buf, width: w, height: h,
      bitsPerComponent: 8, bytesPerRow: w * 4,
      space: colorSpace, bitmapInfo: bitmapInfo
    ) else {
      bubbleInsetCache[spec.backgroundImage] = fallback
      return fallback
    }
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))

    var minX = w, maxX = 0, minY = h, maxY = 0
    for y in 0..<h {
      let rowOffset = y * w * 4
      for x in 0..<w {
        if buf[rowOffset + x * 4 + 3] > 32 {
          if x < minX { minX = x }
          if x > maxX { maxX = x }
          if y < minY { minY = y }
          if y > maxY { maxY = y }
        }
      }
    }

    guard minX < maxX, minY < maxY else {
      bubbleInsetCache[spec.backgroundImage] = fallback
      return fallback
    }

    let scale = max(1.0, bgAsset.scale)
    let measured = SkinEdgeInsets(
      top: CGFloat(minY) / scale,
      bottom: CGFloat(h - 1 - maxY) / scale,
      left: CGFloat(minX) / scale,
      right: CGFloat(w - 1 - maxX) / scale
    )
    bubbleInsetCache[spec.backgroundImage] = measured
    return measured
  }

  private func accentBorderColor() -> NSColor {
    if skinFolderID == "citlali_01" {
      return NSColor(srgbRed: 0.29, green: 0.26, blue: 0.51, alpha: 1) // Obsidian violet (#4B4382)
    }
    if skinFolderID == "citlali_02" {
      return NSColor(srgbRed: 0.48, green: 0.35, blue: 0.65, alpha: 1) // Dreamy lavender (#7B5AA6)
    }
    switch skinFolderID.split(separator: "_").first {
    case "firefly": return NSColor(srgbRed: 0.22, green: 0.43, blue: 0.37, alpha: 1)
    case "qingxiao": return NSColor(srgbRed: 0.13, green: 0.27, blue: 0.44, alpha: 1)
    case "furina": return NSColor(srgbRed: 0.20, green: 0.26, blue: 0.51, alpha: 1)
    default: return NSColor(srgbRed: 101/255, green: 69/255, blue: 105/255, alpha: 1)
    }
  }

  private func innerRingColor() -> NSColor {
    if skinFolderID == "citlali_01" {
      return NSColor(srgbRed: 0.51, green: 0.87, blue: 1.0, alpha: 0.48) // Icy cyan obsidian glow (#83DEFF)
    }
    if skinFolderID == "citlali_02" {
      return NSColor(srgbRed: 0.79, green: 0.69, blue: 0.91, alpha: 0.42) // Soft pajama lace tint
    }
    return accentBorderColor().withAlphaComponent(0.22)
  }

  /// Frame in non-flipped AppKit coordinates (origin at bottom-left of contentView) for live WKWebView actor.
  func liveActorFrame(in contentSize: NSSize, expanded: Bool) -> NSRect? {
    guard let actor = manifest.liveActor else { return nil }
    let sideLen = expanded ? (actor.expandedSize ?? actor.size) : actor.size
    let ox = actor.offsetX ?? 0
    let oy = actor.offsetY ?? 0
    let x: CGFloat = (actor.side == "left") ? ox : (contentSize.width - sideLen - ox)
    let y: CGFloat = oy
    return NSRect(x: x, y: y, width: sideLen, height: sideLen)
  }

  var liveActorHTMLURL: URL? {
    guard let html = manifest.liveActor?.html else { return nil }
    let url = directoryURL.appendingPathComponent(html)
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  private func configureVectorBubble(
    outerLayer: CAShapeLayer,
    innerLayer: CAShapeLayer,
    in bounds: NSRect,
    insets: SkinEdgeInsets
  ) {
    let bubbleRect = NSRect(
      x: insets.left + 1.0,
      y: insets.top + 1.0,
      width: max(24, bounds.width - insets.left - insets.right - 2.0),
      height: max(24, bounds.height - insets.top - insets.bottom - 2.0)
    )
    let radius = min(22.0, min(bubbleRect.width, bubbleRect.height) * 0.36)
    let outerPath = CGPath(roundedRect: bubbleRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    let border = accentBorderColor()
    outerLayer.frame = bounds
    outerLayer.path = outerPath
    outerLayer.fillColor = NSColor(srgbRed: 250.0 / 255.0, green: 249.0 / 255.0, blue: 252.0 / 255.0, alpha: 0.99).cgColor
    outerLayer.strokeColor = border.cgColor
    outerLayer.lineWidth = 2.0
    outerLayer.shadowColor = NSColor(srgbRed: 0.22, green: 0.14, blue: 0.26, alpha: 1.0).cgColor
    outerLayer.shadowOpacity = 0.16
    outerLayer.shadowRadius = 4.0
    outerLayer.shadowOffset = CGSize(width: 0, height: 1.5)
    outerLayer.shadowPath = outerPath

    let innerRect = bubbleRect.insetBy(dx: 2.1, dy: 2.1)
    let innerRadius = max(4.0, radius - 2.1)
    let innerPath = CGPath(roundedRect: innerRect, cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil)
    innerLayer.frame = bounds
    innerLayer.path = innerPath
    innerLayer.fillColor = nil
    innerLayer.strokeColor = innerRingColor().cgColor
    innerLayer.lineWidth = 2.2
  }

  private func citlaliChamferPath(rect: NSRect, leftRadius: CGFloat, chamfer: CGFloat) -> CGPath {
    let r = min(leftRadius, rect.height * 0.48, rect.width * 0.25)
    let c = min(chamfer, rect.height * 0.42, rect.width * 0.25)
    let p = CGMutablePath()
    p.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
    p.addLine(to: CGPoint(x: rect.maxX - c, y: rect.minY))
    p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + c))
    p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - c))
    p.addLine(to: CGPoint(x: rect.maxX - c, y: rect.maxY))
    p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
    p.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY - r), radius: r)
    p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
    p.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.minX + r, y: rect.minY), radius: r)
    p.closeSubpath()
    return p
  }

  /// Build / update 1:1 custom borders & ornaments for Citlali Day (obsidian chamfer + iridescent ring + zigzag + trim/seal)
  /// and Citlali Night (lavender dashed stitch + scalloped lace wave + floating shark pet).
  private func configureCitlaliDecor(in decorRoot: CALayer, bounds: NSRect, insets: SkinEdgeInsets) {
    decorRoot.frame = bounds
    decorRoot.sublayers = nil

    let bubbleRect = NSRect(
      x: insets.left + 1.0,
      y: insets.top + 1.0,
      width: max(48, bounds.width - insets.left - insets.right - 2.0),
      height: max(30, bounds.height - insets.top - insets.bottom - 2.0)
    )

    if skinFolderID == "citlali_01" {
      // --- Citlali Day (普通版): Obsidian chamfered triple-gradient frame + zigzag + trim & seal ---
      let leftR = min(26.0, bubbleRect.height * 0.44)
      let chamfer = min(18.0, bubbleRect.height * 0.34)
      let outerPath = citlaliChamferPath(rect: bubbleRect, leftRadius: leftR, chamfer: chamfer)

      let shadowLayer = CAShapeLayer()
      shadowLayer.frame = bounds
      shadowLayer.path = outerPath
      shadowLayer.fillColor = NSColor(srgbRed: 0.22, green: 0.20, blue: 0.37, alpha: 1.0).cgColor
      shadowLayer.shadowColor = NSColor(srgbRed: 0.18, green: 0.15, blue: 0.34, alpha: 1.0).cgColor
      shadowLayer.shadowOpacity = 0.20
      shadowLayer.shadowRadius = 5.0
      shadowLayer.shadowOffset = CGSize(width: 0, height: 2.0)
      shadowLayer.shadowPath = outerPath
      decorRoot.addSublayer(shadowLayer)

      // 1. Outer obsidian gradient border (3pt)
      let outerGrad = CAGradientLayer()
      outerGrad.frame = bounds
      outerGrad.colors = [
        NSColor(srgbRed: 0x39/255.0, green: 0x34/255.0, blue: 0x5E/255.0, alpha: 1).cgColor,
        NSColor(srgbRed: 0x75/255.0, green: 0x6A/255.0, blue: 0xBE/255.0, alpha: 1).cgColor,
        NSColor(srgbRed: 0x39/255.0, green: 0x31/255.0, blue: 0x69/255.0, alpha: 1).cgColor
      ]
      outerGrad.startPoint = CGPoint(x: 0.0, y: 0.0)
      outerGrad.endPoint = CGPoint(x: 1.0, y: 0.85)
      let outerMask = CAShapeLayer()
      outerMask.frame = bounds
      outerMask.path = outerPath
      outerGrad.mask = outerMask
      decorRoot.addSublayer(outerGrad)

      // 2. Middle iridescent cyan-violet-gold ring (inset 3pt)
      let midRect = bubbleRect.insetBy(dx: 3.0, dy: 3.0)
      let midPath = citlaliChamferPath(rect: midRect, leftRadius: max(8, leftR - 3.0), chamfer: max(6, chamfer - 2.0))
      let midGrad = CAGradientLayer()
      midGrad.frame = bounds
      midGrad.colors = [
        NSColor(srgbRed: 0x83/255.0, green: 0xDE/255.0, blue: 0xFF/255.0, alpha: 1).cgColor,
        NSColor(srgbRed: 0xAF/255.0, green: 0xA0/255.0, blue: 0xE0/255.0, alpha: 1).cgColor,
        NSColor(srgbRed: 0xFF/255.0, green: 0xE1/255.0, blue: 0xA6/255.0, alpha: 1).cgColor,
        NSColor(srgbRed: 0x99/255.0, green: 0xF7/255.0, blue: 0xFF/255.0, alpha: 1).cgColor
      ]
      midGrad.locations = [0.0, 0.31, 0.74, 1.0]
      midGrad.startPoint = CGPoint(x: 0.0, y: 0.5)
      midGrad.endPoint = CGPoint(x: 1.0, y: 0.5)
      let midMask = CAShapeLayer()
      midMask.frame = bounds
      midMask.path = midPath
      midGrad.mask = midMask
      decorRoot.addSublayer(midGrad)

      // 3. Inner light lavender-white panel fill (inset 5pt)
      let fillRect = bubbleRect.insetBy(dx: 5.0, dy: 5.0)
      let fillPath = citlaliChamferPath(rect: fillRect, leftRadius: max(6, leftR - 5.0), chamfer: max(4, chamfer - 3.5))
      let fillGrad = CAGradientLayer()
      fillGrad.frame = bounds
      fillGrad.colors = [
        NSColor(srgbRed: 0xEF/255.0, green: 0xEE/255.0, blue: 0xFF/255.0, alpha: 0.99).cgColor,
        NSColor(srgbRed: 0xFC/255.0, green: 0xFA/255.0, blue: 0xFF/255.0, alpha: 0.99).cgColor,
        NSColor(srgbRed: 0xF4/255.0, green: 0xF4/255.0, blue: 0xFF/255.0, alpha: 0.99).cgColor
      ]
      fillGrad.startPoint = CGPoint(x: 0.5, y: 0.0)
      fillGrad.endPoint = CGPoint(x: 0.5, y: 1.0)
      let fillMask = CAShapeLayer()
      fillMask.frame = bounds
      fillMask.path = fillPath
      fillGrad.mask = fillMask
      decorRoot.addSublayer(fillGrad)

      // 4. Bottom alternating obsidian zigzag pattern (#776CBD)
      let zzPath = CGMutablePath()
      let zzStartX = bubbleRect.minX + 128.0
      let zzEndX = bubbleRect.maxX - 24.0
      let zzY = bubbleRect.maxY - 6.0
      var x = zzStartX
      while x + 28.0 <= zzEndX {
        // Downward triangle
        zzPath.move(to: CGPoint(x: x + 1, y: zzY))
        zzPath.addLine(to: CGPoint(x: x + 11, y: zzY))
        zzPath.addLine(to: CGPoint(x: x + 6, y: zzY + 4.8))
        zzPath.closeSubpath()
        // Upward triangle
        zzPath.move(to: CGPoint(x: x + 16, y: zzY + 5.2))
        zzPath.addLine(to: CGPoint(x: x + 26, y: zzY + 5.2))
        zzPath.addLine(to: CGPoint(x: x + 21, y: zzY + 0.5))
        zzPath.closeSubpath()
        x += 30.0
      }
      let zzLayer = CAShapeLayer()
      zzLayer.frame = bounds
      zzLayer.path = zzPath
      zzLayer.fillColor = NSColor(srgbRed: 0x77/255.0, green: 0x6C/255.0, blue: 0xBD/255.0, alpha: 0.88).cgColor
      decorRoot.addSublayer(zzLayer)

      // 5. Top-right diamond star trim (trim@2x.png)
      if let trimAsset = asset(named: "trim.png"), let img = trimAsset.firstFrame {
        let trimLayer = CALayer()
        trimLayer.contents = img
        trimLayer.contentsScale = trimAsset.scale
        trimLayer.contentsGravity = .resizeAspect
        trimLayer.frame = NSRect(x: bubbleRect.maxX - 134, y: bubbleRect.minY - 10, width: 112, height: 22)
        decorRoot.addSublayer(trimLayer)
      }

      // 6. Right-edge diamond seal (seal@2x.png)
      if let sealAsset = asset(named: "seal.png"), let img = sealAsset.firstFrame {
        let sealLayer = CALayer()
        sealLayer.contents = img
        sealLayer.contentsScale = sealAsset.scale
        sealLayer.contentsGravity = .resizeAspect
        sealLayer.frame = NSRect(x: bubbleRect.maxX - 10, y: bubbleRect.minY + 3, width: 22, height: 34)
        decorRoot.addSublayer(sealLayer)
      }
    } else if skinFolderID == "citlali_02" {
      // --- Citlali Night (睡衣版): Lavender double frame + dashed stitch + scalloped lace + floating pet ---
      let radius = min(25.0, min(bubbleRect.width, bubbleRect.height) * 0.44)
      let outerPath = CGPath(roundedRect: bubbleRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

      // 1. Bottom scalloped lace wave (rendered right below the bottom edge)
      let laceFill = CGMutablePath()
      let laceInner = CGMutablePath()
      let laceStartX = bubbleRect.minX + 20.0
      let laceEndX = bubbleRect.maxX - 20.0
      let laceY = bubbleRect.maxY - 1.5
      let step: CGFloat = 17.0
      var lx = laceStartX
      while lx + step <= laceEndX {
        let cx = lx + step * 0.5
        let rOut = step * 0.5
        laceFill.move(to: CGPoint(x: lx, y: laceY))
        laceFill.addArc(center: CGPoint(x: cx, y: laceY), radius: rOut, startAngle: .pi, endAngle: 0, clockwise: true)
        laceFill.closeSubpath()

        let rIn = step * 0.30
        laceInner.move(to: CGPoint(x: cx - rIn, y: laceY))
        laceInner.addArc(center: CGPoint(x: cx, y: laceY), radius: rIn, startAngle: .pi, endAngle: 0, clockwise: true)
        lx += step
      }
      let laceLayer = CAShapeLayer()
      laceLayer.frame = bounds
      laceLayer.path = laceFill
      laceLayer.fillColor = NSColor(srgbRed: 0xFC/255.0, green: 0xF8/255.0, blue: 0xFF/255.0, alpha: 0.99).cgColor
      laceLayer.strokeColor = NSColor(srgbRed: 0xA8/255.0, green: 0x8A/255.0, blue: 0xCA/255.0, alpha: 0.95).cgColor
      laceLayer.lineWidth = 1.5
      decorRoot.addSublayer(laceLayer)

      let laceInnerLayer = CAShapeLayer()
      laceInnerLayer.frame = bounds
      laceInnerLayer.path = laceInner
      laceInnerLayer.fillColor = nil
      laceInnerLayer.strokeColor = NSColor(srgbRed: 0xD6/255.0, green: 0xC1/255.0, blue: 0xED/255.0, alpha: 0.92).cgColor
      laceInnerLayer.lineWidth = 1.3
      decorRoot.addSublayer(laceInnerLayer)

      // 2. Main lavender rounded frame
      let mainLayer = CAShapeLayer()
      mainLayer.frame = bounds
      mainLayer.path = outerPath
      mainLayer.fillColor = NSColor(srgbRed: 0xFC/255.0, green: 0xF7/255.0, blue: 0xFF/255.0, alpha: 0.99).cgColor
      mainLayer.strokeColor = NSColor(srgbRed: 0x92/255.0, green: 0x75/255.0, blue: 0xB4/255.0, alpha: 1.0).cgColor
      mainLayer.lineWidth = 2.8
      mainLayer.shadowColor = NSColor(srgbRed: 0x40/255.0, green: 0x30/255.0, blue: 0x54/255.0, alpha: 1.0).cgColor
      mainLayer.shadowOpacity = 0.16
      mainLayer.shadowRadius = 5.0
      mainLayer.shadowOffset = CGSize(width: 0, height: 2.0)
      mainLayer.shadowPath = outerPath
      decorRoot.addSublayer(mainLayer)

      // 3. Soft inner lavender rim (inset 2.8pt)
      let rimRect = bubbleRect.insetBy(dx: 2.8, dy: 2.8)
      let rimLayer = CAShapeLayer()
      rimLayer.frame = bounds
      rimLayer.path = CGPath(roundedRect: rimRect, cornerWidth: max(6, radius - 2.8), cornerHeight: max(6, radius - 2.8), transform: nil)
      rimLayer.fillColor = nil
      rimLayer.strokeColor = NSColor(srgbRed: 0xE2/255.0, green: 0xD1/255.0, blue: 0xF4/255.0, alpha: 0.95).cgColor
      rimLayer.lineWidth = 2.5
      decorRoot.addSublayer(rimLayer)

      // 4. Inner dashed stitch border (inset 6pt)
      let dashRect = bubbleRect.insetBy(dx: 6.0, dy: 6.0)
      let dashLayer = CAShapeLayer()
      dashLayer.frame = bounds
      dashLayer.path = CGPath(roundedRect: dashRect, cornerWidth: max(5, radius - 6.0), cornerHeight: max(5, radius - 6.0), transform: nil)
      dashLayer.fillColor = nil
      dashLayer.strokeColor = NSColor(srgbRed: 0xC1/255.0, green: 0xA8/255.0, blue: 0xDB/255.0, alpha: 0.95).cgColor
      dashLayer.lineWidth = 1.35
      dashLayer.lineDashPattern = [4.0, 3.5]
      decorRoot.addSublayer(dashLayer)

      // 5. Top-left floating plush shark ornament (pet@2x.png)
      if let petAsset = asset(named: "pet.png"), let img = petAsset.firstFrame {
        let petLayer = CALayer()
        petLayer.contents = img
        petLayer.contentsScale = petAsset.scale
        petLayer.contentsGravity = .resizeAspect
        petLayer.frame = NSRect(x: bubbleRect.minX - 8, y: bubbleRect.minY - 34, width: 64, height: 54)
        let bob = CABasicAnimation(keyPath: "transform.translation.y")
        bob.fromValue = -1.5
        bob.toValue = 2.0
        bob.duration = 2.1
        bob.autoreverses = true
        bob.repeatCount = .infinity
        bob.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        bob.isRemovedOnCompletion = false
        petLayer.add(bob, forKey: "petBob")
        decorRoot.addSublayer(petLayer)
      }
    }
  }

  private func effectiveBubbleInsets(for spec: SkinSchemeSpec, linear: Bool, hasPreedit: Bool) -> SkinEdgeInsets {
    if manifest.liveActor != nil {
      let rightPad: CGFloat = (skinFolderID == "citlali_01") ? 18.0 : 10.0
      let bottomPad: CGFloat = (skinFolderID == "citlali_02") ? 14.0 : 8.0
      // Sleek capsule leaving generous top headroom for Citlali's halo/hair & ornaments to protrude above the border.
      if linear && !hasPreedit {
        return SkinEdgeInsets(top: 66.0, bottom: bottomPad, left: 10.0, right: rightPad)
      } else if linear {
        return SkinEdgeInsets(top: 48.0, bottom: bottomPad, left: 10.0, right: rightPad)
      } else {
        return SkinEdgeInsets(top: 26.0, bottom: bottomPad + 2.0, left: 10.0, right: rightPad)
      }
    }
    let base = bubbleInsets(for: spec, linear: linear)
    if linear && !hasPreedit {
      // Unify all 4 character series to a sleek ~50pt single-row capsule matching Columbina & Qingxiao.
      switch skinFolderID.split(separator: "_").first {
      case "firefly":
        return SkinEdgeInsets(top: base.top + 30.5, bottom: base.bottom + 1.5, left: base.left, right: base.right)
      case "furina":
        return SkinEdgeInsets(top: base.top + 54.5, bottom: base.bottom + 1.0, left: base.left, right: base.right)
      default:
        return SkinEdgeInsets(top: base.top + 13.5, bottom: base.bottom, left: base.left, right: base.right)
      }
    }
    return base
  }

  func effectiveTextInsets(for spec: SkinSchemeSpec, hasPreedit: Bool, isLinear: Bool) -> SkinEdgeInsets {
    if manifest.liveActor != nil {
      let base = spec.textInsets(hasPreedit: hasPreedit, isLinear: isLinear)
      if isLinear && !hasPreedit {
        return SkinEdgeInsets(top: 84.0, bottom: 20.0, left: base.left, right: base.right)
      }
      return base
    }
    let base = spec.textInsets(hasPreedit: hasPreedit, isLinear: isLinear)
    if isLinear && !hasPreedit {
      switch skinFolderID.split(separator: "_").first {
      case "firefly":
        return SkinEdgeInsets(top: 79.5, bottom: base.bottom, left: base.left, right: base.right)
      case "furina":
        return SkinEdgeInsets(top: 105.0, bottom: base.bottom, left: base.left, right: base.right)
      default:
        break
      }
    } else if !isLinear && skinFolderID.hasPrefix("furina_") {
      // Match Columbina's tight, crisp expanded-panel padding inside Furina's vertical bubble
      return SkinEdgeInsets(top: 46.0, bottom: 34.0, left: 28.0, right: 142.0)
    }
    return base
  }

  private func configureExpandChevron(
    layer: CAShapeLayer,
    in bounds: NSRect,
    spec: SkinSchemeSpec,
    expanded: Bool,
    hasPreedit: Bool,
    candidateAnchor: (maxX: CGFloat, midY: CGFloat)? = nil
  ) -> NSRect {
    let btnSize: CGFloat = 18.0
    let rightMargin = max(spec.pinyinMargin.right, spec.candidateMargin.right)
    let x: CGFloat
    let y: CGFloat
    if expanded {
      let expInsets = effectiveTextInsets(for: spec, hasPreedit: hasPreedit, isLinear: false)
      x = max(8, bounds.width - expInsets.right + 8)
      y = max(8, expInsets.top)
    } else {
      let maxSafeX = max(8, bounds.width - rightMargin - btnSize + 10)
      if let anchor = candidateAnchor {
        // Align chevron horizontally right after the last candidate and vertically dead-center on the candidate row
        x = min(maxSafeX, max(8, anchor.maxX + 6))
        y = anchor.midY - btnSize * 0.5
      } else {
        x = maxSafeX
        let bInsets = effectiveBubbleInsets(for: spec, linear: true, hasPreedit: hasPreedit)
        if hasPreedit {
          let bubbleBottom = bounds.height - bInsets.bottom
          y = bubbleBottom - btnSize - 11
        } else {
          let textInsets = spec.textInsets(hasPreedit: false, isLinear: true)
          let rowCenterY = textInsets.top + 11.0
          y = rowCenterY - btnSize * 0.5
        }
      }
    }
    let hitRect = NSRect(x: x, y: y, width: btnSize, height: btnSize)

    let path = CGMutablePath()
    let cx = hitRect.midX
    let cy = hitRect.midY
    let dx: CGFloat = 4.5
    let dy: CGFloat = 2.5
    if expanded {
      // Upward chevron ⌃ (collapse)
      path.move(to: CGPoint(x: cx - dx, y: cy + dy * 0.6))
      path.addLine(to: CGPoint(x: cx, y: cy - dy))
      path.addLine(to: CGPoint(x: cx + dx, y: cy + dy * 0.6))
    } else {
      // Downward chevron ⌄ (expand)
      path.move(to: CGPoint(x: cx - dx, y: cy - dy * 0.6))
      path.addLine(to: CGPoint(x: cx, y: cy + dy))
      path.addLine(to: CGPoint(x: cx + dx, y: cy - dy * 0.6))
    }

    layer.frame = bounds
    layer.path = path
    layer.fillColor = nil
    layer.strokeColor = accentBorderColor().withAlphaComponent(0.85).cgColor
    layer.lineWidth = 1.7
    layer.lineCap = .round
    layer.lineJoin = .round
    return hitRect
  }

  private func effectiveOverlayFrame(
    _ overlay: SkinOverlaySpec,
    in panelSize: NSSize,
    linear: Bool,
    hasPreedit: Bool
  ) -> NSRect {
    var rect = overlay.frame(in: panelSize)
    guard let spec = scheme(linear: linear) else { return rect }
    if overlay.image.hasSuffix("_sword.png") {
      let top = effectiveBubbleInsets(for: spec, linear: linear, hasPreedit: hasPreedit).top
      rect.origin.y = max(0, top - rect.height * 0.52)
    }
    if overlay.image.hasSuffix("_bag.png") { rect.origin.x = max(0, spec.candidateMargin.left - rect.width - 5) }
    if linear && !hasPreedit && overlay.topAnchor == 1 && overlay.image.contains("singing_notes") {
      // Keep top-right purple singing_notes perched on the lowered single-row vector bubble corner
      rect.origin.y += 11.5
    }
    if linear && !hasPreedit && skinFolderID.hasPrefix("firefly_") && overlay.topAnchor == 1 {
      // Keep Firefly's bow & sparkles perched on the tightened 50pt capsule corners
      rect.origin.y += 17.0
    }
    return rect
  }

  /// Build vector crimson side music notes (♫ left, ♪ right) matching 01 闭目轻哼 for skins
  /// whose character sprite doesn't already include hair-side music notes.
  private func makeSideNoteLayer(isLeft: Bool) -> CALayer {
    let container = CALayer()
    container.bounds = CGRect(x: 0, y: 0, width: 18, height: 18)

    let noteColor = NSColor(srgbRed: 196.0 / 255.0, green: 56.0 / 255.0, blue: 98.0 / 255.0, alpha: 0.94).cgColor
    let shape = CAShapeLayer()
    shape.frame = container.bounds
    shape.fillColor = noteColor
    shape.strokeColor = noteColor
    shape.lineCap = .round
    shape.lineJoin = .round

    let fillPath = CGMutablePath()
    let strokePath = CGMutablePath()

    if isLeft {
      // Beamed double eighth-note ♫ + two tiny rhythm ticks ,, on lower-left
      fillPath.addEllipse(in: CGRect(x: 4.5, y: 8.6, width: 3.6, height: 2.8))
      fillPath.addEllipse(in: CGRect(x: 10.6, y: 7.4, width: 3.6, height: 2.8))
      // Stems + slanted beam
      strokePath.move(to: CGPoint(x: 7.7, y: 9.8))
      strokePath.addLine(to: CGPoint(x: 7.7, y: 3.0))
      strokePath.addLine(to: CGPoint(x: 13.8, y: 1.8))
      strokePath.addLine(to: CGPoint(x: 13.8, y: 8.6))
      // Two tiny rhythm ticks ,,
      strokePath.move(to: CGPoint(x: 2.0, y: 13.4))
      strokePath.addQuadCurve(to: CGPoint(x: 3.2, y: 15.8), control: CGPoint(x: 1.8, y: 14.9))
      strokePath.move(to: CGPoint(x: 4.2, y: 13.8))
      strokePath.addQuadCurve(to: CGPoint(x: 5.4, y: 15.9), control: CGPoint(x: 4.0, y: 15.1))
    } else {
      // Single eighth-note ♪ + two tiny rhythm ticks ,, on lower-right
      fillPath.addEllipse(in: CGRect(x: 3.6, y: 8.2, width: 3.8, height: 2.9))
      // Stem + curved flag
      strokePath.move(to: CGPoint(x: 7.0, y: 9.5))
      strokePath.addLine(to: CGPoint(x: 7.0, y: 2.4))
      strokePath.addQuadCurve(to: CGPoint(x: 11.4, y: 5.6), control: CGPoint(x: 10.6, y: 2.8))
      // Two tiny rhythm ticks ,,
      strokePath.move(to: CGPoint(x: 11.2, y: 11.8))
      strokePath.addQuadCurve(to: CGPoint(x: 9.8, y: 14.2), control: CGPoint(x: 11.2, y: 13.3))
      strokePath.move(to: CGPoint(x: 13.4, y: 12.6))
      strokePath.addQuadCurve(to: CGPoint(x: 12.0, y: 14.9), control: CGPoint(x: 13.4, y: 14.0))
    }

    let fillLayer = CAShapeLayer()
    fillLayer.frame = container.bounds
    fillLayer.path = fillPath
    fillLayer.fillColor = noteColor

    shape.path = strokePath
    shape.fillColor = nil
    shape.lineWidth = 1.45

    container.addSublayer(fillLayer)
    container.addSublayer(shape)

    // Smooth native 60 FPS gentle floating + rocking motion
    let bob = CABasicAnimation(keyPath: "transform.translation.y")
    bob.fromValue = isLeft ? -1.4 : 1.4
    bob.toValue = isLeft ? 1.8 : -1.8
    bob.duration = isLeft ? 1.55 : 1.75
    bob.autoreverses = true
    bob.repeatCount = .infinity
    bob.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    bob.isRemovedOnCompletion = false
    container.add(bob, forKey: "noteBob")

    let rock = CABasicAnimation(keyPath: "transform.rotation.z")
    rock.fromValue = isLeft ? -0.14 : 0.04
    rock.toValue = isLeft ? 0.04 : 0.18
    rock.duration = isLeft ? 1.85 : 2.0
    rock.autoreverses = true
    rock.repeatCount = .infinity
    rock.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    rock.isRemovedOnCompletion = false
    container.add(rock, forKey: "noteRock")

    return container
  }

  private func sideNoteFrames(for actorFrame: NSRect) -> (left: CGRect, right: CGRect) {
    let leftFrame = CGRect(
      x: actorFrame.minX + actorFrame.width * 0.02,
      y: actorFrame.minY + actorFrame.height * 0.44,
      width: 18,
      height: 18
    )
    let rightFrame = CGRect(
      x: actorFrame.maxX - actorFrame.width * 0.15,
      y: actorFrame.minY + actorFrame.height * 0.56,
      width: 18,
      height: 18
    )
    return (leftFrame, rightFrame)
  }

  private var skinFolderID: String {
    directoryURL.lastPathComponent
  }

  private var shouldAddLeftSideNote: Bool {
    skinFolderID.hasPrefix("columbina_") && skinFolderID != "columbina_01" && skinFolderID != "columbina_15"
  }

  private var shouldAddRightSideNote: Bool {
    skinFolderID.hasPrefix("columbina_") && skinFolderID != "columbina_01" && skinFolderID != "columbina_02"
  }

  /// Compute exact 1:1 geometry for the browser live preview using the exact same inset/overlay math as buildLayers().
  func webPreviewLayout(contentWidth: CGFloat = 250, contentHeight: CGFloat = 22.5) -> [String: Any]? {
    guard let spec = scheme(linear: true) else { return nil }
    let tInsets = effectiveTextInsets(for: spec, hasPreedit: false, isLinear: true)
    let rightWithChevron = tInsets.right + 18.0
    let minSz = spec.minimumPanelSize
    let panelW = max(minSz.width, contentWidth + tInsets.left + rightWithChevron)
    let panelH = max(minSz.height, contentHeight + tInsets.top + tInsets.bottom)
    let size = NSSize(width: panelW, height: panelH)

    let bInsets = effectiveBubbleInsets(for: spec, linear: true, hasPreedit: false)
    let bubbleX = bInsets.left + 1.0
    let bubbleY = bInsets.top + 1.0
    let bubbleW = max(24, panelW - bInsets.left - bInsets.right - 2.0)
    let bubbleH = max(24, panelH - bInsets.top - bInsets.bottom - 2.0)
    let radius = min(22.0, min(bubbleW, bubbleH) * 0.36)

    var overlaysOut: [[String: Any]] = []
    var actorFrame: NSRect?
    if skinFolderID == "citlali_01" {
      overlaysOut.append([
        "image": "trim.png",
        "x": Double(bubbleX + bubbleW - 134),
        "y": Double(bubbleY - 10),
        "w": 112.0,
        "h": 22.0,
        "isAtlas": false,
        "frameW": 268,
        "frameH": 52,
        "cols": 1,
        "count": 1,
        "delayMs": 42
      ])
      overlaysOut.append([
        "image": "seal.png",
        "x": Double(bubbleX + bubbleW - 10),
        "y": Double(bubbleY + 3),
        "w": 22.0,
        "h": 34.0,
        "isAtlas": false,
        "frameW": 72,
        "frameH": 112,
        "cols": 1,
        "count": 1,
        "delayMs": 42
      ])
    } else if skinFolderID == "citlali_02" {
      overlaysOut.append([
        "image": "pet.png",
        "x": Double(bubbleX - 8),
        "y": Double(bubbleY - 34),
        "w": 64.0,
        "h": 54.0,
        "isAtlas": false,
        "frameW": 220,
        "frameH": 188,
        "cols": 1,
        "count": 1,
        "delayMs": 42
      ])
    }
    if let live = manifest.liveActor {
      let sz = Double(live.size)
      let ox = Double(live.offsetX ?? 0)
      let oy = Double(live.offsetY ?? 0)
      let x = (live.side == "left") ? ox : (Double(panelW) - sz - ox)
      let y = Double(panelH) - sz - oy
      overlaysOut.append([
        "image": live.poster,
        "x": x,
        "y": y,
        "w": sz,
        "h": sz,
        "isAtlas": false,
        "frameW": Int(sz * 2),
        "frameH": Int(sz * 2),
        "cols": 1,
        "count": 1,
        "delayMs": 42
      ])
    }
    for overlay in spec.overlays {
      let f = effectiveOverlayFrame(overlay, in: size, linear: true, hasPreedit: false)
      if overlay.image.contains("actor") {
        actorFrame = f
      }
      let nsName = overlay.image as NSString
      let ext = nsName.pathExtension
      let stem = nsName.deletingPathExtension
      let retinaName = ext.isEmpty ? "\(stem)@2x" : "\(stem)@2x.\(ext)"
      let yzaURL = directoryURL.appendingPathComponent(retinaName).deletingPathExtension().appendingPathExtension("yza")
      var isAtlas = false
      var frameW = Int(f.width * 2), frameH = Int(f.height * 2), cols = 1, count = 1, delayMs = 42
      if FileManager.default.fileExists(atPath: yzaURL.path),
         let fh = try? FileHandle(forReadingFrom: yzaURL),
         let hdr = try? fh.read(upToCount: 28), hdr.count == 28 {
        try? fh.close()
        let ok = hdr.withUnsafeBytes { raw -> Bool in
          func u32(_ off: Int) -> Int { Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: off, as: UInt32.self))) }
          guard u32(0) == Int(SkinFrames.atlasMagic) else { return false }
          frameW = u32(4); frameH = u32(8); cols = u32(12); count = u32(16); delayMs = max(16, u32(20))
          return true
        }
        isAtlas = ok
      }
      overlaysOut.append([
        "image": overlay.image,
        "x": Double(f.origin.x),
        "y": Double(f.origin.y),
        "w": Double(f.size.width),
        "h": Double(f.size.height),
        "isAtlas": isAtlas,
        "frameW": frameW,
        "frameH": frameH,
        "cols": cols,
        "count": count,
        "delayMs": delayMs
      ])
    }

    var sideNotes: [[String: Any]] = []
    if let af = actorFrame {
      let nf = sideNoteFrames(for: af)
      if shouldAddLeftSideNote {
        sideNotes.append(["side": "left", "x": Double(nf.left.origin.x), "y": Double(nf.left.origin.y), "w": Double(nf.left.width), "h": Double(nf.left.height)])
      }
      if shouldAddRightSideNote {
        sideNotes.append(["side": "right", "x": Double(nf.right.origin.x), "y": Double(nf.right.origin.y), "w": Double(nf.right.width), "h": Double(nf.right.height)])
      }
    }

    let borderStyle = (skinFolderID == "citlali_01") ? "citlali_day"
      : ((skinFolderID == "citlali_02") ? "citlali_night" : "default")

    return [
      "panelW": Double(panelW),
      "panelH": Double(panelH),
      "borderStyle": borderStyle,
      "bubble": ["x": Double(bubbleX), "y": Double(bubbleY), "w": Double(bubbleW), "h": Double(bubbleH), "r": Double(radius)],
      "text": ["x": Double(tInsets.left), "y": Double(tInsets.top), "midY": Double(tInsets.top + contentHeight * 0.5)],
      "overlays": overlaysOut,
      "sideNotes": sideNotes
    ]
  }

  /// Build pure vector double-ring background bubble and all animated/static overlay layers.
  /// Note: SquirrelView.layer already has isGeometryFlipped = true, so rootLayer keeps isGeometryFlipped = false
  /// to preserve top-left origin coordinates for all sublayers.
  func buildLayers(
    for bounds: NSRect,
    linear: Bool,
    expanded: Bool = false,
    hasPreedit: Bool = false,
    showExpandChevron: Bool = false,
    candidateAnchor: (maxX: CGFloat, midY: CGFloat)? = nil,
    canPageUp: Bool,
    canPageDown: Bool,
    flipped: Bool = false
  ) -> (rootLayer: CALayer, upRect: NSRect?, downRect: NSRect?, expandRect: NSRect?) {
    let root = CALayer()
    root.frame = bounds
    root.isGeometryFlipped = flipped

    guard let spec = scheme(linear: linear) else {
      return (root, nil, nil, nil)
    }

    // 1. Crisp pure-vector background bubble (or custom Citlali obsidian / lace frame)
    let bInsets = effectiveBubbleInsets(for: spec, linear: linear, hasPreedit: hasPreedit)
    if skinFolderID == "citlali_01" || skinFolderID == "citlali_02" {
      let decorRoot = CALayer()
      decorRoot.name = "citlali_decor"
      configureCitlaliDecor(in: decorRoot, bounds: bounds, insets: bInsets)
      root.addSublayer(decorRoot)
    } else {
      let outerBubble = CAShapeLayer()
      outerBubble.name = "skin_bg_outer"
      let innerBubble = CAShapeLayer()
      innerBubble.name = "skin_bg_inner"
      configureVectorBubble(outerLayer: outerBubble, innerLayer: innerBubble, in: bounds, insets: bInsets)
      root.addSublayer(outerBubble)
      root.addSublayer(innerBubble)
    }

    // 2. Expand / Collapse vector chevron button (⌄ / ⌃)
    var expandRect: NSRect?
    let chevronLayer = CAShapeLayer()
    chevronLayer.name = "skin_expand_chevron"
    if showExpandChevron {
      expandRect = configureExpandChevron(
        layer: chevronLayer,
        in: bounds,
        spec: spec,
        expanded: expanded,
        hasPreedit: hasPreedit,
        candidateAnchor: candidateAnchor
      )
      chevronLayer.isHidden = false
    } else {
      chevronLayer.isHidden = true
    }
    root.addSublayer(chevronLayer)

    // 3. Legacy raster paging buttons removed across all skins for a clean, unified look
    let upRect: NSRect? = nil
    let downRect: NSRect? = nil

    // 4. Static & animated overlays (character, dove, singing notes, etc.)
    var actorFrame: NSRect?
    for (idx, overlay) in spec.overlays.enumerated() {
      guard let overlayAsset = asset(named: overlay.image), overlayAsset.firstFrame != nil else {
        continue
      }
      let frame = effectiveOverlayFrame(overlay, in: bounds.size, linear: linear, hasPreedit: hasPreedit)
      let isActor = overlay.image.contains("actor") || overlay.image.contains("character")
      if overlay.image.contains("actor") {
        actorFrame = frame
      }
      let layer = CALayer()
      layer.name = "skin_overlay_\(idx)"
      if isActor {
        layer.anchorPoint = CGPoint(x: 0.5, y: 1.0)
        layer.setValue(true, forKey: "isActorLayer")
      }
      layer.frame = frame
      overlayAsset.apply(to: layer)
      root.addSublayer(layer)
    }

    // 5. Restored 60 FPS crimson side music notes (♫ left / ♪ right) around the character
    if let actorFrame {
      let noteFrames = sideNoteFrames(for: actorFrame)
      if shouldAddLeftSideNote {
        let leftNote = makeSideNoteLayer(isLeft: true)
        leftNote.name = "skin_side_note_left"
        leftNote.frame = noteFrames.left
        root.addSublayer(leftNote)
      }
      if shouldAddRightSideNote {
        let rightNote = makeSideNoteLayer(isLeft: false)
        rightNote.name = "skin_side_note_right"
        rightNote.frame = noteFrames.right
        root.addSublayer(rightNote)
      }
    }

    return (root, upRect, downRect, expandRect)
  }

  /// Reposition existing vector paths & overlay frames when panel size changes WITHOUT resetting APNG animations.
  func updateLayerFrames(
    in root: CALayer,
    bounds: NSRect,
    linear: Bool,
    expanded: Bool = false,
    hasPreedit: Bool = false,
    showExpandChevron: Bool = false,
    candidateAnchor: (maxX: CGFloat, midY: CGFloat)? = nil,
    canPageUp: Bool,
    canPageDown: Bool
  ) -> (upRect: NSRect?, downRect: NSRect?, expandRect: NSRect?) {
    guard let spec = scheme(linear: linear) else {
      return (nil, nil, nil)
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    root.frame = bounds

    let bInsets = effectiveBubbleInsets(for: spec, linear: linear, hasPreedit: hasPreedit)
    var outerLayer: CAShapeLayer?
    var innerLayer: CAShapeLayer?
    var upRect: NSRect?
    var downRect: NSRect?
    var expandRect: NSRect?

    for sub in root.sublayers ?? [] {
      guard let name = sub.name else { continue }
      if name == "citlali_decor" {
        configureCitlaliDecor(in: sub, bounds: bounds, insets: bInsets)
      } else if name == "skin_bg_outer", let sl = sub as? CAShapeLayer {
        outerLayer = sl
      } else if name == "skin_bg_inner", let sl = sub as? CAShapeLayer {
        innerLayer = sl
      } else if name == "skin_expand_chevron", let sl = sub as? CAShapeLayer {
        if showExpandChevron {
          expandRect = configureExpandChevron(
            layer: sl,
            in: bounds,
            spec: spec,
            expanded: expanded,
            hasPreedit: hasPreedit,
            candidateAnchor: candidateAnchor
          )
          sl.isHidden = false
        } else {
          sl.isHidden = true
        }
      } else if name == "skin_pageup", let pu = spec.pageUp {
        sub.isHidden = expanded
        if !expanded {
          var rect = pu.frame(in: bounds.size)
          if linear && !hasPreedit && rect.minY < bInsets.top + 4 {
            rect.origin.y = bInsets.top + 5
          }
          sub.frame = rect
          if canPageUp { upRect = rect }
          let imgName = canPageUp ? pu.normalImage : pu.disabledImage
          if let puAsset = asset(named: imgName), let img = puAsset.firstFrame {
            sub.contents = img
          }
        }
      } else if name == "skin_pagedown", let pd = spec.pageDown {
        sub.isHidden = expanded
        if !expanded {
          var rect = pd.frame(in: bounds.size)
          if linear && !hasPreedit && rect.minY < bInsets.top + 4 {
            rect.origin.y = bInsets.top + 5
          }
          sub.frame = rect
          if canPageDown { downRect = rect }
          let imgName = canPageDown ? pd.normalImage : pd.disabledImage
          if let pdAsset = asset(named: imgName), let img = pdAsset.firstFrame {
            sub.contents = img
          }
        }
      } else if name.hasPrefix("skin_overlay_"),
                let idx = Int(name.dropFirst("skin_overlay_".count)),
                idx >= 0, idx < spec.overlays.count {
        let overlay = spec.overlays[idx]
        let frame = effectiveOverlayFrame(overlay, in: bounds.size, linear: linear, hasPreedit: hasPreedit)
        sub.frame = frame
        if overlay.image.contains("actor") {
          let noteFrames = sideNoteFrames(for: frame)
          for noteSub in root.sublayers ?? [] {
            if noteSub.name == "skin_side_note_left" {
              noteSub.frame = noteFrames.left
            } else if noteSub.name == "skin_side_note_right" {
              noteSub.frame = noteFrames.right
            }
          }
        }
      }
    }

    if let outerLayer, let innerLayer {
      configureVectorBubble(outerLayer: outerLayer, innerLayer: innerLayer, in: bounds, insets: bInsets)
    }

    CATransaction.commit()
    return (upRect, downRect, expandRect)
  }

  private static var lastTypingReactionTime: CFTimeInterval = 0

  /// Apply GPU-accelerated spring micro-reactions to the character layer without mutating layer timing
  /// (keeping speed=1 / beginTime=0 guarantees the character sprite animation can never freeze or disappear).
  static func triggerCharacterReaction(_ reaction: CharacterReaction, in root: CALayer) {
    let actors = (root.sublayers ?? []).filter { ($0.value(forKey: "isActorLayer") as? Bool) == true }
    guard !actors.isEmpty else { return }

    let now = CACurrentMediaTime()
    switch reaction {
    case .typing:
      if now - lastTypingReactionTime < 0.085 { return }
      lastTypingReactionTime = now

      for layer in actors {
        let sy = CASpringAnimation(keyPath: "transform.scale.y")
        sy.fromValue = 0.955
        sy.toValue = 1.0
        sy.stiffness = 340
        sy.damping = 16
        sy.mass = 0.85
        sy.duration = sy.settlingDuration

        let sx = CASpringAnimation(keyPath: "transform.scale.x")
        sx.fromValue = 1.035
        sx.toValue = 1.0
        sx.stiffness = 340
        sx.damping = 16
        sx.mass = 0.85
        sx.duration = sx.settlingDuration

        layer.add(sy, forKey: "typing_scale_y")
        layer.add(sx, forKey: "typing_scale_x")
      }

    case .commit:
      for layer in actors {
        let hop = CASpringAnimation(keyPath: "transform.translation.y")
        hop.fromValue = -5.5
        hop.toValue = 0.0
        hop.stiffness = 280
        hop.damping = 14
        hop.mass = 0.9
        hop.duration = hop.settlingDuration

        let tilt = CASpringAnimation(keyPath: "transform.rotation.z")
        tilt.fromValue = 0.035
        tilt.toValue = 0.0
        tilt.stiffness = 260
        tilt.damping = 13
        tilt.mass = 0.9
        tilt.duration = tilt.settlingDuration

        layer.add(hop, forKey: "commit_hop")
        layer.add(tilt, forKey: "commit_tilt")
      }

    case .backspace:
      for layer in actors {
        let nudge = CASpringAnimation(keyPath: "transform.translation.x")
        nudge.fromValue = -3.5
        nudge.toValue = 0.0
        nudge.stiffness = 360
        nudge.damping = 15
        nudge.mass = 0.8
        nudge.duration = nudge.settlingDuration
        layer.add(nudge, forKey: "backspace_nudge")
      }
    }
  }
}

enum CharacterReaction {
  case typing
  case commit
  case backspace
}

struct SkinDescriptor: Equatable {
  let id: String
  let name: String
  let directoryURL: URL
}

final class SquirrelSkinManager {
  static let shared = SquirrelSkinManager()

  private let selectedSkinKey = "SquirrelSelectedSkinID"
  private let randomSkinKey = "SquirrelRandomSkinEnabled"
  private let interactiveMoodKey = "SquirrelInteractiveMoodEnabled"
  private let maxCachedSkins = 1

  private var cacheOrder: [String] = []
  private var skinCache: [String: SquirrelSkin] = [:]
  private var commitCounter: Int = 0
  private var preloadedMoodSkin: (id: String, skin: SquirrelSkin)?
  private var isPreloadingMood = false
  private let preloadQueue = DispatchQueue(label: "im.rime.squirrel.moodPreload", qos: .utility)

  var selectedSkinID: String? {
    get {
      let id = UserDefaults.standard.string(forKey: selectedSkinKey)
      return (id == "firefly_00") ? nil : id
    }
    set {
      if let newValue, !newValue.isEmpty, newValue != "firefly_00" {
        UserDefaults.standard.set(newValue, forKey: selectedSkinKey)
      } else {
        UserDefaults.standard.removeObject(forKey: selectedSkinKey)
      }
    }
  }

  var randomSkinEnabled: Bool {
    get { UserDefaults.standard.bool(forKey: randomSkinKey) }
    set { UserDefaults.standard.set(newValue, forKey: randomSkinKey) }
  }

  var interactiveMoodEnabled: Bool {
    get {
      if UserDefaults.standard.object(forKey: interactiveMoodKey) == nil {
        return true
      }
      return UserDefaults.standard.bool(forKey: interactiveMoodKey)
    }
    set {
      UserDefaults.standard.set(newValue, forKey: interactiveMoodKey)
      if !newValue {
        preloadedMoodSkin = nil
        commitCounter = 0
      }
    }
  }

  func recordCommit() {
    commitCounter &+= 1
    if interactiveMoodEnabled && !randomSkinEnabled && commitCounter >= 5 && preloadedMoodSkin == nil && !isPreloadingMood {
      preloadNextActionAsync(userDir: SquirrelApp.userDir, sharedSupportURL: Bundle.main.sharedSupportURL)
    }
  }

  private func preloadNextActionAsync(userDir: URL, sharedSupportURL: URL?) {
    let skins = availableSkins(userDir: userDir, sharedSupportURL: sharedSupportURL)
    guard !skins.isEmpty else { return }
    let currentID = selectedSkinID ?? skins.first?.id ?? ""
    // Live skeletal skins already have full real-time typing/hug reactions; don't auto-swap outfits.
    if currentID.hasPrefix("citlali_") { return }
    guard let underscoreIdx = currentID.firstIndex(of: "_") else { return }
    let seriesPrefix = String(currentID[...underscoreIdx])
    let pool = skins.filter { $0.id.hasPrefix(seriesPrefix) && $0.id != currentID }
    guard let chosen = pool.randomElement() else { return }

    isPreloadingMood = true
    let chosenID = chosen.id
    let chosenDir = chosen.directoryURL
    preloadQueue.async { [weak self] in
      guard let loaded = SquirrelSkin(directoryURL: chosenDir) else {
        DispatchQueue.main.async { self?.isPreloadingMood = false }
        return
      }
      if let spec = loaded.scheme(linear: true) {
        _ = loaded.bubbleInsets(for: spec, linear: true)
        for overlay in spec.overlays {
          _ = loaded.asset(named: overlay.image)
        }
      }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.isPreloadingMood = false
        if self.interactiveMoodEnabled && !self.randomSkinEnabled {
          self.preloadedMoodSkin = (chosenID, loaded)
        }
      }
    }
  }

  func applyPreloadedMoodSkinIfReady() -> Bool {
    guard let ready = preloadedMoodSkin else { return false }
    preloadedMoodSkin = nil
    commitCounter = 0
    selectedSkinID = ready.id
    skinCache[ready.id] = ready.skin
    touchCache(ready.id)
    return true
  }

  func availableSkins(userDir: URL, sharedSupportURL: URL?) -> [SkinDescriptor] {
    let fm = FileManager.default
    var seen: [String: SkinDescriptor] = [:]
    var roots: [URL] = [userDir.appendingPathComponent("skins", isDirectory: true)]
    if let shared = sharedSupportURL {
      roots.append(shared.appendingPathComponent("skins", isDirectory: true))
    }
    if let res = Bundle.main.resourceURL {
      roots.append(res.appendingPathComponent("skins", isDirectory: true))
    }

    for root in roots {
      guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
        continue
      }
      for dir in items {
        let id = dir.lastPathComponent
        if id == "firefly_00" { continue }
        if let existing = seen[id] {
          // Upgrade stale raw-APNG user copy to bundled .yza sprite-sheet directory
          if !SquirrelSkin.directoryHasAtlas(existing.directoryURL) && SquirrelSkin.directoryHasAtlas(dir) {
            seen[id] = SkinDescriptor(id: id, name: existing.name, directoryURL: dir)
          }
          continue
        }
        let manifestURL = dir.appendingPathComponent("skin.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(SkinManifest.self, from: data) else {
          continue
        }
        seen[id] = SkinDescriptor(id: id, name: manifest.name, directoryURL: dir)
      }
    }

    return seen.values.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
  }

  func resolveActiveSkin(configuredName: String?, userDir: URL, sharedSupportURL: URL?) -> SquirrelSkin? {
    let targetName = selectedSkinID ?? configuredName
    guard let targetName, !targetName.isEmpty else { return nil }

    if let cached = skinCache[targetName] {
      touchCache(targetName)
      return cached
    }

    guard let loaded = SquirrelSkin.resolve(named: targetName, userDir: userDir, sharedSupportURL: sharedSupportURL) else {
      if selectedSkinID != nil, let fallback = configuredName, !fallback.isEmpty {
        return SquirrelSkin.resolve(named: fallback, userDir: userDir, sharedSupportURL: sharedSupportURL)
      }
      return nil
    }

    skinCache[targetName] = loaded
    touchCache(targetName)
    return loaded
  }

  @discardableResult
  func pickRandomSkin(userDir: URL, sharedSupportURL: URL?) -> SkinDescriptor? {
    let skins = availableSkins(userDir: userDir, sharedSupportURL: sharedSupportURL)
    guard !skins.isEmpty else { return nil }
    let current = selectedSkinID
    let pool = skins.count > 1 ? skins.filter { $0.id != current } : skins
    guard let chosen = pool.randomElement() else { return nil }
    selectedSkinID = chosen.id
    return chosen
  }

  /// Cycle to another action/pose skin within the CURRENT character's series (e.g. furina_* -> furina_*).
  @discardableResult
  func pickNextActionInCurrentSeries(userDir: URL, sharedSupportURL: URL?) -> SkinDescriptor? {
    let skins = availableSkins(userDir: userDir, sharedSupportURL: sharedSupportURL)
    guard !skins.isEmpty else { return nil }
    let currentID = selectedSkinID ?? skins.first?.id ?? ""
    guard let underscoreIdx = currentID.firstIndex(of: "_") else { return nil }
    let seriesPrefix = String(currentID[...underscoreIdx])
    let sameSeries = skins.filter { $0.id.hasPrefix(seriesPrefix) }
    guard sameSeries.count > 1 else { return nil }
    let pool = sameSeries.filter { $0.id != currentID }
    guard let chosen = pool.randomElement() else { return nil }
    selectedSkinID = chosen.id
    return chosen
  }

  func selectSkin(id: String) {
    randomSkinEnabled = false
    commitCounter = 0
    preloadedMoodSkin = nil
    selectedSkinID = id
  }

  func clearCache() {
    skinCache.removeAll()
    cacheOrder.removeAll()
  }

  private func touchCache(_ key: String) {
    cacheOrder.removeAll { $0 == key }
    cacheOrder.append(key)
    while cacheOrder.count > maxCachedSkins {
      let oldest = cacheOrder.removeFirst()
      skinCache.removeValue(forKey: oldest)
    }
  }
}
