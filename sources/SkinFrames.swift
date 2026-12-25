import Foundation
import ImageIO
import Compression

// YZF1: width, height, frame count, then length-prefixed LZFSE blocks.
// Each block is the bytewise difference from the previous premultiplied
// sRGB frame (zero for frame 0). Only uniform 60 Hz sequences are packed.
enum SkinFrames {
  static let magic: UInt32 = 0x31465a59
  static let atlasMagic: UInt32 = 0x31415a59 // "YZA1"
  static let space = CGColorSpace(name: CGColorSpace.sRGB)!
  static let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)

  struct AtlasSheet {
    let atlas: CGImage
    let poster: CGImage?
    let rects: [CGRect]
    let delay: CFTimeInterval
  }

  /// YZA1: 28-byte header (magic, frameW, frameH, cols, count, delayMs, posterLen),
  /// followed by a single-frame WebP poster (<1ms decode) and a single-frame WebP sprite sheet.
  /// Animated via GPU `CALayer.contentsRect` UV coordinates on a single atlas texture
  /// (1ms WindowServer flush instead of 4-9s strided sub-image serialization).
  static func readAtlasPoster(_ url: URL) -> CGImage? {
    guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe), bytes.count >= 28 else { return nil }
    var posterLen = 0
    let ok = bytes.withUnsafeBytes { raw -> Bool in
      func u32(_ off: Int) -> Int {
        Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: off, as: UInt32.self)))
      }
      guard u32(0) == Int(atlasMagic) else { return false }
      posterLen = u32(24)
      return true
    }
    guard ok, posterLen > 0, 28 + posterLen <= bytes.count else { return nil }
    let posterData = bytes.subdata(in: 28..<(28 + posterLen))
    guard let src = CGImageSourceCreateWithData(posterData as CFData, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
  }

  static func readAtlasSheet(_ url: URL) -> AtlasSheet? {
    guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe), bytes.count >= 28 else { return nil }
    var w = 0, h = 0, cols = 0, count = 0, delayMs = 42, posterLen = 0
    let ok = bytes.withUnsafeBytes { raw -> Bool in
      func u32(_ off: Int) -> Int {
        Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: off, as: UInt32.self)))
      }
      guard u32(0) == Int(atlasMagic) else { return false }
      w = u32(4); h = u32(8); cols = u32(12); count = u32(16); delayMs = u32(20); posterLen = u32(24)
      return true
    }
    guard ok, (1...2048).contains(w), (1...2048).contains(h), cols >= 1, (1...600).contains(count),
          posterLen >= 0, 28 + posterLen <= bytes.count else { return nil }
    let delay = max(0.016, Double(delayMs) / 1000.0)
    let rows = max(1, (count + cols - 1) / cols)

    var posterImg: CGImage?
    if posterLen > 0 {
      let posterData = bytes.subdata(in: 28..<(28 + posterLen))
      if let pSrc = CGImageSourceCreateWithData(posterData as CFData, nil) {
        posterImg = CGImageSourceCreateImageAtIndex(pSrc, 0, nil)
      }
    }

    let atlasData = bytes.subdata(in: (28 + posterLen)..<bytes.count)
    guard let src = CGImageSourceCreateWithData(atlasData as CFData, nil),
          let atlas = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
      return nil
    }

    let cellW = 1.0 / CGFloat(cols)
    let cellH = 1.0 / CGFloat(rows)
    var rects: [CGRect] = []
    rects.reserveCapacity(count)
    for i in 0..<count {
      rects.append(CGRect(
        x: CGFloat(i % cols) * cellW,
        y: CGFloat(i / cols) * cellH,
        width: cellW,
        height: cellH
      ))
    }
    return AtlasSheet(atlas: atlas, poster: posterImg, rects: rects, delay: delay)
  }

  static func read(_ url: URL, posterOnly: Bool = false) -> [CGImage]? {
    guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
    return bytes.withUnsafeBytes { raw -> [CGImage]? in
      var offset = 0
      func next() -> Int {
        guard offset + 4 <= raw.count else { return 0 }
        defer { offset += 4 }
        return Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
      }
      guard next() == Int(magic) else { return nil }
      let w = next(), h = next(), count = next()
      guard (1...1024).contains(w), (1...1024).contains(h), (2...600).contains(count),
            w*h*count <= 40_000_000 else { return nil }
      let size = w*h*4
      var images: [CGImage] = []
      var previous = Data(count: size)
      for _ in 0..<(posterOnly ? 1 : count) {
        let length = next()
        guard length > 0, offset+length <= raw.count else { return nil }
        var frame = Data(count: size)
        let valid = frame.withUnsafeMutableBytes { dst -> Bool in
          let source = raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
          let dest = dst.baseAddress!.assumingMemoryBound(to: UInt8.self)
          guard compression_decode_buffer(dest, size, source, length, nil, COMPRESSION_LZFSE) == size else { return false }
          previous.withUnsafeBytes { base in
            var i = 0
            while i+16 <= size {
              let sum = dst.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
                &+ base.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
              dst.storeBytes(of: sum, toByteOffset: i, as: SIMD16<UInt8>.self)
              i += 16
            }
            while i < size { dst[i] &+= base[i]; i += 1 }
          }
          return true
        }
        guard valid, let provider = CGDataProvider(data: frame as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: w*4, space: space, bitmapInfo: info, provider: provider,
                                  decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        images.append(image)
        previous = frame
        offset += length
      }
      return images
    }
  }
}
