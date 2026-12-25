import Foundation
import ImageIO
import Compression

@main
struct PackFrames {
  static func pixels(_ image: CGImage) -> [UInt8] {
    let w = image.width, h = image.height
    var bytes = [UInt8](repeating: 0, count:w*h*4)
    bytes.withUnsafeMutableBytes { raw in
      let c = CGContext(data:raw.baseAddress, width:w, height:h, bitsPerComponent:8, bytesPerRow:w*4,
                        space:SkinFrames.space, bitmapInfo:SkinFrames.info.rawValue)!
      c.draw(image, in:CGRect(x:0,y:0,width:w,height:h))
    }
    return bytes
  }

  static func main() throws {
    let path = URL(fileURLWithPath:CommandLine.arguments[1])
    let output = URL(fileURLWithPath:CommandLine.arguments[2])
    let src = CGImageSourceCreateWithURL(path as CFURL,nil)!
    let count = CGImageSourceGetCount(src)
    var previous = [UInt8]()
    var packed = Data()
    func append(_ n: Int) {
      withUnsafeBytes(of: UInt32(n).littleEndian) { packed.append(contentsOf:$0) }
    }
    append(Int(SkinFrames.magic))
    for i in 0..<count {
      try autoreleasepool {
        let image = CGImageSourceCreateImageAtIndex(src,i,nil)!
        let props = CGImageSourceCopyPropertiesAtIndex(src,i,nil) as! [CFString:Any]
        let png = props[kCGImagePropertyPNGDictionary] as! [CFString:Any]
        let delay = png[kCGImagePropertyAPNGUnclampedDelayTime] as! Double
        precondition(abs(delay - 1.0/60) < 0.00001)
        let bytes = pixels(image)
        if i == 0 {
          append(image.width); append(image.height); append(count)
          previous = Array(repeating:0,count:bytes.count)
        }
        var delta = bytes
        for j in bytes.indices { delta[j] &-= previous[j] }
        let block = try (Data(delta) as NSData).compressed(using:.lzfse) as Data
        append(block.count)
        packed.append(block)
        previous = bytes
      }
    }
    try packed.write(to:output,options:.atomic)
    let decoded = SkinFrames.read(output)!
    precondition(decoded.count == count)
    for i in 0..<count {
      autoreleasepool {
        let image = CGImageSourceCreateImageAtIndex(src,i,nil)!
        precondition(pixels(image) == pixels(decoded[i]), "frame mismatch")
      }
    }
    print(count,packed.count)
  }
}
