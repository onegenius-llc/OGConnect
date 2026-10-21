// Draws the OGConnect app icons and writes them into the two asset catalogs: the symbol fills the
// OG orange tile (../../OG-ICON-DESIGN.md), styled like OGCoda2 and OGScan: blue on the left,
// green on the right, white in the middle.
// Run from the project root:  swift Tools/make-icons.swift

import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

func hex(_ value: UInt32) -> CGColor {
    CGColor(srgbRed: CGFloat(value >> 16 & 0xFF) / 255, green: CGFloat(value >> 8 & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255, alpha: 1)
}

// The OG background orange, as documented in OG-ICON-DESIGN.md. Change it there first.
let orange = hex(0xE67E22)
// Same blue and green as OGCoda2 and OGScan.
let blue = hex(0x0A84FF)
let green = hex(0x30D158)
let white = hex(0xFFFFFF)

func radians(_ degrees: CGFloat) -> CGFloat { degrees * .pi / 180 }

/// All drawing below is in a 1024-point square with the origin at the top left.
func makeContext(size: Int) -> CGContext {
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.translateBy(x: 0, y: CGFloat(size))
    context.scaleBy(x: CGFloat(size) / 1024, y: -CGFloat(size) / 1024)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    return context
}

/// The classic arrow pointer, with its tip at `tip`.
func pointerPath(tip: CGPoint, scale: CGFloat) -> CGPath {
    let points: [(CGFloat, CGFloat)] = [(0, 0), (0, 16.4), (4.1, 12.6), (7.0, 19.0), (9.7, 17.8), (6.9, 11.6), (12.3, 11.6)]
    let path = CGMutablePath()
    for (index, point) in points.enumerated() {
        let p = CGPoint(x: tip.x + point.0 * scale, y: tip.y + point.1 * scale)
        if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
    }
    path.closeSubpath()
    return path
}

func fillPointer(_ context: CGContext, tip: CGPoint, scale: CGFloat, color: CGColor) {
    let path = pointerPath(tip: tip, scale: scale)
    context.addPath(path)
    context.setFillColor(color)
    context.fillPath()
    context.addPath(path)
    context.setStrokeColor(color)
    context.setLineWidth(scale * 0.9)
    context.strokePath()
}

/// iPad app: a Mac window, with its pointer, held inside a tablet.
func drawClientGlyph(_ context: CGContext) {
    context.setStrokeColor(white)
    context.setLineWidth(56)
    context.addPath(CGPath(roundedRect: CGRect(x: 132, y: 232, width: 760, height: 560), cornerWidth: 74, cornerHeight: 74, transform: nil))
    context.strokePath()

    // The Mac window's three title-bar buttons.
    context.setFillColor(blue)
    for x in stride(from: CGFloat(226), through: 374, by: 74) {
        context.fillEllipse(in: CGRect(x: x - 26, y: 322 - 26, width: 52, height: 52))
    }
    fillPointer(context, tip: CGPoint(x: 494, y: 410), scale: 17, color: green)
}

/// Mac server: a display casting its screen.
func drawServerGlyph(_ context: CGContext) {
    context.setStrokeColor(white)
    context.setLineWidth(56)
    context.addPath(CGPath(roundedRect: CGRect(x: 132, y: 200, width: 760, height: 500), cornerWidth: 64, cornerHeight: 64, transform: nil))
    context.strokePath()

    // Stand.
    context.move(to: CGPoint(x: 512, y: 728))
    context.addLine(to: CGPoint(x: 512, y: 790))
    context.move(to: CGPoint(x: 362, y: 812))
    context.addLine(to: CGPoint(x: 662, y: 812))
    context.strokePath()

    // Cast waves spreading from the screen's corner.
    let origin = CGPoint(x: 230, y: 608)
    context.setFillColor(blue)
    context.fillEllipse(in: CGRect(x: origin.x - 30, y: origin.y - 30, width: 60, height: 60))
    context.setStrokeColor(blue)
    context.setLineWidth(44)
    for radius in [CGFloat(110), 200, 290] {
        context.addArc(center: origin, radius: radius, startAngle: radians(-90), endAngle: radians(0), clockwise: false)
        context.strokePath()
    }
    fillPointer(context, tip: CGPoint(x: 600, y: 300), scale: 14, color: green)
}

func write(_ image: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path)
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("Couldn't write \(path)") }
}

/// iOS wants a full-bleed, fully opaque square; the system rounds the corners.
func renderIOS(size: Int) -> CGImage {
    let context = makeContext(size: size)
    context.setFillColor(orange)
    context.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    drawClientGlyph(context)
    return context.makeImage()!
}

/// macOS icons carry their own shape: a rounded square inset from the canvas, with a soft shadow.
func renderMac(size: Int) -> CGImage {
    let context = makeContext(size: size)
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10 * CGFloat(size) / 1024), blur: 24 * CGFloat(size) / 1024,
                      color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.3))
    context.addPath(shape)
    context.setFillColor(orange)
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(shape)
    context.clip()
    context.translateBy(x: tile.minX, y: tile.minY)
    context.scaleBy(x: tile.width / 1024, y: tile.height / 1024)
    drawServerGlyph(context)
    context.restoreGState()
    return context.makeImage()!
}

let fileManager = FileManager.default

let iosSet = "OGConnect/Assets.xcassets/AppIcon.appiconset"
try fileManager.createDirectory(atPath: iosSet, withIntermediateDirectories: true)
write(renderIOS(size: 1024), to: "\(iosSet)/icon-1024.png")
try """
{
  "images" : [
    { "filename" : "icon-1024.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}

""".write(toFile: "\(iosSet)/Contents.json", atomically: true, encoding: .utf8)

let macSet = "OGConnectServer/Assets.xcassets/AppIcon.appiconset"
try fileManager.createDirectory(atPath: macSet, withIntermediateDirectories: true)
try """
{
  "info" : { "author" : "xcode", "version" : 1 }
}

""".write(toFile: "OGConnectServer/Assets.xcassets/Contents.json", atomically: true, encoding: .utf8)

var entries: [String] = []
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon-\(points)@\(scale)x.png"
        write(renderMac(size: points * scale), to: "\(macSet)/\(name)")
        entries.append("    { \"filename\" : \"\(name)\", \"idiom\" : \"mac\", \"scale\" : \"\(scale)x\", \"size\" : \"\(points)x\(points)\" }")
    }
}
try """
{
  "images" : [
\(entries.joined(separator: ",\n"))
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}

""".write(toFile: "\(macSet)/Contents.json", atomically: true, encoding: .utf8)

print("Wrote icons to \(iosSet) and \(macSet)")
