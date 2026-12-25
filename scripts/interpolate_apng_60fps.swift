//
//  interpolate_apng_60fps.swift
//  Native macOS Apple Vision optical-flow 60 FPS lossless APNG interpolator.
//  Preserves original keyframes bit-exact and synthesizes intermediate frames
//  using bidirectional VNGenerateOpticalFlowRequest (.veryHigh) warping.
//

import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision
import zlib

// ImageIO truncates 1/60 to 16 ms. Write the exact rational delay and
// recompute each fcTL checksum, leaving compressed pixels unchanged.
func restoreTiming(_ url: URL, duration: Double, frames: Int) throws {
  var data = try Data(contentsOf: url)
  let ticks = Int((duration * 60000).rounded())
  var offset = 8, index = 0
  while offset + 12 <= data.count {
    let length = data[offset..<offset+4].reduce(0) { ($0 << 8) | Int($1) }
    let end = offset + 8 + length
    guard end + 4 <= data.count else { throw CocoaError(.fileReadCorruptFile) }
    if length == 26 && data[offset+4..<offset+8].elementsEqual("fcTL".utf8) {
      let delta = (index+1)*ticks/frames - index*ticks/frames
      data[offset+28] = UInt8(delta >> 8)
      data[offset+29] = UInt8(delta & 255)
      data[offset+30] = 0xea
      data[offset+31] = 0x60
      let sum = data.withUnsafeBytes { raw in
        crc32(0, raw.bindMemory(to: UInt8.self).baseAddress! + offset + 4, UInt32(length+4))
      }
      for i in 0..<4 { data[end+i] = UInt8(truncatingIfNeeded: sum >> ((3-i)*8)) }
      index += 1
    }
    offset = end + 4
  }
  guard index == frames else { throw CocoaError(.fileReadCorruptFile) }
  try data.write(to: url, options: .atomic)
}

struct RGBAImage {
  let width: Int
  let height: Int
  // Premultiplied RGBA8 (4 bytes per pixel)
  var data: [UInt8]

  init?(cgImage: CGImage) {
    self.width = cgImage.width
    self.height = cgImage.height
    var buf = [UInt8](repeating: 0, count: width * height * 4)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let ctx = CGContext(
      data: &buf,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: width * 4,
      space: colorSpace,
      bitmapInfo: bitmapInfo
    ) else { return nil }
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
    self.data = buf
  }

  init(width: Int, height: Int, data: [UInt8]) {
    self.width = width
    self.height = height
    self.data = data
  }

  func toCGImage() -> CGImage? {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let provider = CGDataProvider(data: Data(data) as CFData) else { return nil }
    return CGImage(
      width: width,
      height: height,
      bitsPerComponent: 8,
      bitsPerPixel: 32,
      bytesPerRow: width * 4,
      space: colorSpace,
      bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
      provider: provider,
      decode: nil,
      shouldInterpolate: true,
      intent: .defaultIntent
    )
  }

  /// Create an opaque-background CGImage for optical flow estimation (prevents transparent edge bleeding).
  func toOpaqueCGImage() -> CGImage? {
    var opaque = [UInt8](repeating: 255, count: width * height * 4)
    for i in stride(from: 0, to: data.count, by: 4) {
      let a = Int(data[i + 3])
      let invA = 255 - a
      // Composite premultiplied pixel over neutral light backdrop (248, 245, 250)
      opaque[i]     = UInt8(min(255, Int(data[i])     + (248 * invA) / 255))
      opaque[i + 1] = UInt8(min(255, Int(data[i + 1]) + (245 * invA) / 255))
      opaque[i + 2] = UInt8(min(255, Int(data[i + 2]) + (250 * invA) / 255))
      opaque[i + 3] = 255
    }
    return RGBAImage(width: width, height: height, data: opaque).toCGImage()
  }

  @inline(__always)
  func sampleBilinear(x: Float, y: Float) -> (Float, Float, Float, Float) {
    let cx = min(max(x, 0), Float(width - 1))
    let cy = min(max(y, 0), Float(height - 1))
    let x0 = Int(floor(cx))
    let y0 = Int(floor(cy))
    let x1 = min(x0 + 1, width - 1)
    let y1 = min(y0 + 1, height - 1)
    let fx = cx - Float(x0)
    let fy = cy - Float(y0)

    let i00 = (y0 * width + x0) * 4
    let i10 = (y0 * width + x1) * 4
    let i01 = (y1 * width + x0) * 4
    let i11 = (y1 * width + x1) * 4

    let w00 = (1 - fx) * (1 - fy)
    let w10 = fx * (1 - fy)
    let w01 = (1 - fx) * fy
    let w11 = fx * fy

    let r = Float(data[i00]) * w00 + Float(data[i10]) * w10 + Float(data[i01]) * w01 + Float(data[i11]) * w11
    let g = Float(data[i00 + 1]) * w00 + Float(data[i10 + 1]) * w10 + Float(data[i01 + 1]) * w01 + Float(data[i11 + 1]) * w11
    let b = Float(data[i00 + 2]) * w00 + Float(data[i10 + 2]) * w10 + Float(data[i01 + 2]) * w01 + Float(data[i11 + 2]) * w11
    let a = Float(data[i00 + 3]) * w00 + Float(data[i10 + 3]) * w10 + Float(data[i01 + 3]) * w01 + Float(data[i11 + 3]) * w11
    return (r, g, b, a)
  }
}

struct FlowField {
  let width: Int
  let height: Int
  // (dx, dy) in pixels
  let dx: [Float]
  let dy: [Float]
}

func computeOpticalFlow(from source: CGImage, to target: CGImage) throws -> FlowField {
  let request = VNGenerateOpticalFlowRequest(targetedCGImage: target, options: [:])
  request.computationAccuracy = .veryHigh
  request.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float
  let handler = VNImageRequestHandler(cgImage: source, options: [:])
  try handler.perform([request])
  guard let obs = request.results?.first as? VNPixelBufferObservation else {
    throw NSError(domain: "OpticalFlow", code: 1, userInfo: [NSLocalizedDescriptionKey: "No VNPixelBufferObservation returned"])
  }
  let pb = obs.pixelBuffer
  CVPixelBufferLockBaseAddress(pb, .readOnly)
  defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

  let w = CVPixelBufferGetWidth(pb)
  let h = CVPixelBufferGetHeight(pb)
  let bpr = CVPixelBufferGetBytesPerRow(pb)
  guard let base = CVPixelBufferGetBaseAddress(pb) else {
    throw NSError(domain: "OpticalFlow", code: 2, userInfo: [NSLocalizedDescriptionKey: "No pixel buffer base address"])
  }

  var dx = [Float](repeating: 0, count: w * h)
  var dy = [Float](repeating: 0, count: w * h)

  for y in 0..<h {
    let row = base.advanced(by: y * bpr).assumingMemoryBound(to: Float.self)
    for x in 0..<w {
      let fx = row[x * 2]
      let fy = row[x * 2 + 1]
      // Clamp extreme outlier vectors so thin anime lines never tear
      dx[y * w + x] = min(max(fx, -24), 24)
      dy[y * w + x] = min(max(fy, -24), 24)
    }
  }
  return FlowField(width: w, height: h, dx: dx, dy: dy)
}

func synthesizeFrame(imgA: RGBAImage, imgB: RGBAImage, flowAtoB: FlowField, flowBtoA: FlowField, t: Float) -> RGBAImage {
  let w = imgA.width
  let h = imgA.height
  var out = [UInt8](repeating: 0, count: w * h * 4)
  let oneMinusT = 1.0 - t

  let scaleX = Float(flowAtoB.width) / Float(w)
  let scaleY = Float(flowAtoB.height) / Float(h)

  for y in 0..<h {
    let fyIdx = min(Int(Float(y) * scaleY), flowAtoB.height - 1)
    for x in 0..<w {
      let fxIdx = min(Int(Float(x) * scaleX), flowAtoB.width - 1)
      let fIdx = fyIdx * flowAtoB.width + fxIdx

      // Bidirectional optical-flow warping
      let vxFwd = flowAtoB.dx[fIdx]
      let vyFwd = flowAtoB.dy[fIdx]
      let vxBwd = flowBtoA.dx[fIdx]
      let vyBwd = flowBtoA.dy[fIdx]

      // Note: Vision flow from A->B gives displacement in A pointing to B.
      // To look up where pixel (x,y) at time t came from in A, step by -t * flowAtoB (or +t * flowBtoA).
      let ax = Float(x) - t * vxFwd
      let ay = Float(y) - t * vyFwd
      let bx = Float(x) - oneMinusT * vxBwd
      let by = Float(y) - oneMinusT * vyBwd

      let (rA, gA, bA, aA) = imgA.sampleBilinear(x: ax, y: ay)
      let (rB, gB, bB, aB) = imgB.sampleBilinear(x: bx, y: by)

      let oIdx = (y * w + x) * 4
      out[oIdx]     = UInt8(min(255, max(0, Int(round(rA * oneMinusT + rB * t)))))
      out[oIdx + 1] = UInt8(min(255, max(0, Int(round(gA * oneMinusT + gB * t)))))
      out[oIdx + 2] = UInt8(min(255, max(0, Int(round(bA * oneMinusT + bB * t)))))
      out[oIdx + 3] = UInt8(min(255, max(0, Int(round(aA * oneMinusT + aB * t)))))
    }
  }
  return RGBAImage(width: w, height: h, data: out)
}

func interpolateAPNG(inputURL: URL, outputURL: URL, targetFPS: Double) throws {
  guard let source = CGImageSourceCreateWithURL(inputURL as CFURL, nil) else {
    throw NSError(domain: "APNG", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot open \(inputURL.path)"])
  }
  let count = CGImageSourceGetCount(source)
  guard count > 1 else {
    if inputURL != outputURL {
      try FileManager.default.copyItem(at: inputURL, to: outputURL)
    }
    return
  }

  var origCG: [CGImage] = []
  var origRGBA: [RGBAImage] = []
  var origOpaque: [CGImage] = []
  var totalDuration: Double = 0
  var ends: [Double] = []

  for i in 0..<count {
    guard let cg = CGImageSourceCreateImageAtIndex(source, i, nil),
          let rgba = RGBAImage(cgImage: cg),
          let opaque = rgba.toOpaqueCGImage() else { continue }
    origCG.append(cg)
    origRGBA.append(rgba)
    origOpaque.append(opaque)

    var delay = 1.0 / 12.0
    if let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any],
       let pngProps = props[kCGImagePropertyPNGDictionary] as? [CFString: Any] {
      if let d = pngProps[kCGImagePropertyAPNGUnclampedDelayTime] as? Double, d > 0.005 {
        delay = d
      } else if let d = pngProps[kCGImagePropertyAPNGDelayTime] as? Double, d > 0.005 {
        delay = d
      }
    }
    totalDuration += delay
    ends.append(totalDuration)
  }

  let n = origRGBA.count
  guard n > 1 else { return }

  // Sample the original timeline, including variable holds. 24 -> 60 is
  // a ratio of 2.5, so an integer multiplier would produce 72 fps.
  let origFPS = Double(n) / totalDuration
  let newFrameCount = Int((targetFPS * totalDuration).rounded())
  if newFrameCount <= n {
    if inputURL != outputURL { try FileManager.default.copyItem(at: inputURL, to: outputURL) }
    return
  }
  let newDelay = totalDuration / Double(newFrameCount)

  let tmpURL = outputURL.appendingPathExtension("tmp.png")
  try? FileManager.default.removeItem(at: tmpURL)

  guard let dest = CGImageDestinationCreateWithURL(tmpURL as CFURL, UTType.png.identifier as CFString, newFrameCount, nil) else {
    throw NSError(domain: "APNG", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot create destination \(tmpURL.path)"])
  }

  let containerProps: [CFString: Any] = [
    kCGImagePropertyPNGDictionary: [
      kCGImagePropertyAPNGLoopCount: 0
    ]
  ]
  CGImageDestinationSetProperties(dest, containerProps as CFDictionary)

  let frameProps: [CFString: Any] = [
    kCGImagePropertyPNGDictionary: [
      kCGImagePropertyAPNGUnclampedDelayTime: newDelay,
      kCGImagePropertyAPNGDelayTime: newDelay
    ]
  ]

  var frame = 0
  for i in 0..<n {
    let next = (i + 1) % n
    let start = i == 0 ? 0 : ends[i-1]
    let end = ends[i]
    try autoreleasepool {
      let fixed = origRGBA[i].data == origRGBA[next].data
      let forward = fixed ? nil : try computeOpticalFlow(from: origOpaque[i], to: origOpaque[next])
      let reverse = fixed ? nil : try computeOpticalFlow(from: origOpaque[next], to: origOpaque[i])
      while frame < newFrameCount && Double(frame) * newDelay < end - 1e-8 {
        let t = Float((Double(frame) * newDelay - start) / (end - start))
        var cg = origCG[i]
        if t > 0.00001, let forward, let reverse {
          cg = synthesizeFrame(imgA: origRGBA[i], imgB: origRGBA[next], flowAtoB: forward,
                               flowBtoA: reverse, t: t).toCGImage() ?? cg
        }
        CGImageDestinationAddImage(dest, cg, frameProps as CFDictionary)
        frame += 1
      }
    }
  }

  guard CGImageDestinationFinalize(dest) else {
    throw NSError(domain: "APNG", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize APNG"])
  }

  try restoreTiming(tmpURL, duration: totalDuration, frames: newFrameCount)
  if FileManager.default.fileExists(atPath: outputURL.path) {
    try FileManager.default.removeItem(at: outputURL)
  }
  try FileManager.default.moveItem(at: tmpURL, to: outputURL)
  print("OK: \(inputURL.lastPathComponent) \(n)f (\(String(format: "%.1f", origFPS))fps) -> \(newFrameCount)f (\(String(format: "%.1f", Double(newFrameCount)/totalDuration))fps) in \(String(format: "%.2f", totalDuration))s")
}

@main
struct InterpolateCLI {
  static func main() {
    let args = CommandLine.arguments
    guard args.count >= 3 else {
      fputs("Usage: interpolate_apng_60fps <input.png> <output.png> [target_fps=60]\n", stderr)
      exit(1)
    }
    let inURL = URL(fileURLWithPath: args[1])
    let outURL = URL(fileURLWithPath: args[2])
    let fps = args.count >= 4 ? (Double(args[3]) ?? 60.0) : 60.0
    do {
      try interpolateAPNG(inputURL: inURL, outputURL: outURL, targetFPS: fps)
    } catch {
      fputs("Error: \(error.localizedDescription)\n", stderr)
      exit(1)
    }
  }
}
