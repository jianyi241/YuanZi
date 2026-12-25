// Generates the macOS input-source menu badge (22x16pt, template style: solid rounded
// badge with the logo knocked out) from Rime.icon/Assets/logo.svg.
// Usage: swift scripts/make_menu_icon.swift <logo.svg> <out.pdf> [plain|badge]
import AppKit
import CoreGraphics

let args = CommandLine.arguments
let svgPath = args.count > 1 ? args[1] : "Rime.icon/Assets/logo.svg"
let outPath = args.count > 2 ? args[2] : "resources/squirrel_menu_badge.pdf"
let style = args.count > 3 ? args[3] : "badge"

let svg = try! String(contentsOfFile: svgPath, encoding: .utf8)
let dRegex = try! NSRegularExpression(pattern: "\\sd=\"([^\"]+)\"")
let ds = dRegex.matches(in: svg, range: NSRange(svg.startIndex..., in: svg)).map {
  String(svg[Range($0.range(at: 1), in: svg)!])
}

func tokenize(_ d: String) -> [String] {
  var tokens: [String] = []
  var cur = ""
  let chars = Array(d)
  var i = 0
  while i < chars.count {
    let c = chars[i]
    if c.isLetter && c != "e" && c != "E" {
      if !cur.isEmpty { tokens.append(cur); cur = "" }
      tokens.append(String(c))
    } else if c == "," || c == " " || c == "\n" || c == "\t" {
      if !cur.isEmpty { tokens.append(cur); cur = "" }
    } else if c == "-" && !cur.isEmpty && !(cur.last == "e" || cur.last == "E") {
      tokens.append(cur); cur = "-"
    } else if c == "." && cur.contains(".") {
      tokens.append(cur); cur = "."
    } else {
      cur.append(c)
    }
    i += 1
  }
  if !cur.isEmpty { tokens.append(cur) }
  return tokens
}

let path = CGMutablePath()
for d in ds {
  let t = tokenize(d)
  var i = 0
  var cmd: Character = "M"
  var p = CGPoint.zero
  var start = CGPoint.zero
  var lastCtrl: CGPoint?
  func num() -> CGFloat { defer { i += 1 }; return CGFloat(Double(t[i])!) }
  while i < t.count {
    if let ch = t[i].first, ch.isLetter, t[i].count == 1 { cmd = ch; i += 1 }
    switch cmd {
    case "M", "m":
      let x = num(), y = num()
      p = cmd == "m" ? CGPoint(x: p.x + x, y: p.y + y) : CGPoint(x: x, y: y)
      path.move(to: p); start = p; lastCtrl = nil
      cmd = cmd == "m" ? "l" : "L"
    case "L", "l":
      let x = num(), y = num()
      p = cmd == "l" ? CGPoint(x: p.x + x, y: p.y + y) : CGPoint(x: x, y: y)
      path.addLine(to: p); lastCtrl = nil
    case "C", "c":
      var c1 = CGPoint(x: num(), y: num()), c2 = CGPoint(x: num(), y: num()), e = CGPoint(x: num(), y: num())
      if cmd == "c" {
        c1 = CGPoint(x: p.x + c1.x, y: p.y + c1.y); c2 = CGPoint(x: p.x + c2.x, y: p.y + c2.y); e = CGPoint(x: p.x + e.x, y: p.y + e.y)
      }
      path.addCurve(to: e, control1: c1, control2: c2); lastCtrl = c2; p = e
    case "S", "s":
      var c2 = CGPoint(x: num(), y: num()), e = CGPoint(x: num(), y: num())
      if cmd == "s" { c2 = CGPoint(x: p.x + c2.x, y: p.y + c2.y); e = CGPoint(x: p.x + e.x, y: p.y + e.y) }
      let c1 = lastCtrl.map { CGPoint(x: 2 * p.x - $0.x, y: 2 * p.y - $0.y) } ?? p
      path.addCurve(to: e, control1: c1, control2: c2); lastCtrl = c2; p = e
    case "Z", "z":
      path.closeSubpath(); p = start; lastCtrl = nil
    default:
      i += 1
    }
  }
}

let bbox = path.boundingBoxOfPath
let pageSize = style == "badge" ? CGSize(width: 22, height: 16) : CGSize(width: 18, height: 16)
var mediaBox = CGRect(origin: .zero, size: pageSize)
let ctx = CGContext(URL(fileURLWithPath: outPath) as CFURL, mediaBox: &mediaBox, nil)!
ctx.beginPDFPage(nil)

let glyphH: CGFloat = style == "badge" ? 12.0 : 15.0
let scale = glyphH / bbox.height
let glyphW = bbox.width * scale
var transform = CGAffineTransform(translationX: (pageSize.width - glyphW) / 2, y: (pageSize.height + glyphH) / 2)
  .scaledBy(x: scale, y: -scale)
  .translatedBy(x: -bbox.minX, y: -bbox.minY)
let logoPath = path.copy(using: &transform)!

ctx.setFillColor(NSColor.black.cgColor)
if style == "badge" {
  let badge = CGPath(roundedRect: CGRect(x: 0, y: 0, width: 22, height: 16), cornerWidth: 4.2, cornerHeight: 4.2, transform: nil)
  ctx.addPath(badge)
  ctx.addPath(logoPath)
  ctx.fillPath(using: .evenOdd)
} else {
  ctx.addPath(logoPath)
  ctx.fillPath()
}
ctx.endPDFPage()
ctx.closePDF()
print("wrote \(outPath) bbox=\(bbox)")
