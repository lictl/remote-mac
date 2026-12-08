import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Renders the RemoteMac app icon: the macOS pointer breaking out of a window,
// on a purple macOS rounded-square body. Drawn as vectors with CoreGraphics,
// so every size is sharp and no source artwork is needed.
//
// The body follows Apple's macOS icon grid: an 824-point rounded square
// centred on a 1024-point canvas, with a soft drop shadow.
//
// Usage:  swift scripts/make-appicon.swift <size> <out.png>
// Driven by scripts/build-icon.sh to produce AppIcon.icns + assets/logo.png.

guard CommandLine.arguments.count == 3, let S = Int(CommandLine.arguments[1]) else {
    FileHandle.standardError.write(Data("usage: make-appicon.swift <size> <out.png>\n".utf8))
    exit(2)
}
let outPath = CommandLine.arguments[2]
let small = S <= 32  // bolder lines, no title-bar dots at menu sizes

let cs = CGColorSpace(name: CGColorSpace.sRGB)!
guard let c = CGContext(data: nil, width: S, height: S, bitsPerComponent: 8, bytesPerRow: 0,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    FileHandle.standardError.write(Data("context failed\n".utf8)); exit(1)
}
// Draw in a 1024-point space, origin bottom-left.
c.scaleBy(x: CGFloat(S) / 1024, y: CGFloat(S) / 1024)
c.interpolationQuality = .high

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [CGFloat((hex >> 16) & 0xFF) / 255,
                                         CGFloat((hex >> 8) & 0xFF) / 255,
                                         CGFloat(hex & 0xFF) / 255, a])!
}
func gradient(_ colors: [CGColor], _ locations: [CGFloat]? = nil) -> CGGradient {
    CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locations)!
}
func roundedRect(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

// MARK: Body

let bodyPath = roundedRect(CGRect(x: 100, y: 100, width: 824, height: 824), 185)

c.saveGState()
c.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0x000000, 0.35))
c.addPath(bodyPath)
c.setFillColor(rgb(0x3B1FA3))
c.fillPath()
c.restoreGState()

c.saveGState()
c.addPath(bodyPath)
c.clip()
c.drawLinearGradient(gradient([rgb(0xA78BFA), rgb(0x6D4AE8), rgb(0x3B1FA3)]),
                     start: CGPoint(x: 300, y: 924), end: CGPoint(x: 724, y: 100),
                     options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
// soft light from the top
c.drawRadialGradient(gradient([rgb(0xFFFFFF, 0.22), rgb(0xFFFFFF, 0)]),
                     startCenter: CGPoint(x: 512, y: 980), startRadius: 0,
                     endCenter: CGPoint(x: 512, y: 980), endRadius: 620, options: [])
c.restoreGState()

// MARK: Pointer shape

// Classic macOS arrow; shape units are 1/12 of a point, y grows downward from the tip.
let tip = CGPoint(x: 503, y: 454)
let k: CGFloat = 12
let arrow: [CGPoint] = [(0, 0), (0, 16.2), (3.9, 12.4), (6.4, 18.2), (8.6, 17.2), (6.2, 11.6), (11.6, 11.6)]
    .map { CGPoint(x: tip.x + $0.0 * k, y: tip.y - $0.1 * k) }
let arrowPath = CGMutablePath()
arrowPath.addLines(between: arrow)
arrowPath.closeSubpath()
let borderWidth = 2.6 * k  // the pointer's white border, centred on its outline

// MARK: Window

c.saveGState()
c.setShadow(offset: CGSize(width: 0, height: -8), blur: 20, color: rgb(0x14004A, 0.35))
c.beginTransparencyLayer(auxiliaryInfo: nil)
c.addPath(roundedRect(CGRect(x: 220, y: 290, width: 540, height: 440), 64))
c.setLineWidth(small ? 48 : 36)
c.setStrokeColor(rgb(0xFFFFFF))
c.strokePath()
if !small {
    // title-bar dots
    for (i, x) in [300.0, 352.0, 404.0].enumerated() {
        c.addEllipse(in: CGRect(x: x - 17, y: 650 - 17, width: 34, height: 34))
        c.setFillColor(rgb(0xFFFFFF, 0.95 - CGFloat(i) * 0.2))
        c.fillPath()
    }
}
// cut a gap around the pointer, so it reads as breaking out of the window
c.setBlendMode(.clear)
c.setLineJoin(.round)
c.setLineWidth(borderWidth + (small ? 54 : 38))
c.addPath(arrowPath)
c.strokePath()
c.endTransparencyLayer()
c.restoreGState()

// MARK: Pointer

c.saveGState()
c.setShadow(offset: CGSize(width: 0, height: -0.6 * k), blur: 1.8 * k, color: rgb(0x000000, 0.45))
c.beginTransparencyLayer(auxiliaryInfo: nil)
c.setLineJoin(.round)
c.setLineWidth(borderWidth)
c.addPath(arrowPath)
c.setStrokeColor(rgb(0xFFFFFF))
c.strokePath()
c.setLineWidth(0.5 * k)  // softens the black corners
c.addPath(arrowPath)
c.setStrokeColor(rgb(0x000000))
c.strokePath()
c.addPath(arrowPath)
c.setFillColor(rgb(0x000000))
c.fillPath()
c.endTransparencyLayer()
c.restoreGState()

// MARK: Write

guard let out = c.makeImage(),
      let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outPath) as CFURL,
                                                 UTType.png.identifier as CFString, 1, nil) else {
    FileHandle.standardError.write(Data("write setup failed\n".utf8)); exit(1)
}
CGImageDestinationAddImage(dest, out, nil)
guard CGImageDestinationFinalize(dest) else {
    FileHandle.standardError.write(Data("write \(outPath) failed\n".utf8)); exit(1)
}
