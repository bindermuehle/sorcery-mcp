// Draws the app icon (1024 x 1024 PNG) for both apps: swift icon/draw.swift icon/icon-1024.png
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size = 1024.0
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func c(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
}
// Core Graphics has its origin bottom-left; draw as if top-left by flipping.
ctx.translateBy(x: 0, y: size)
ctx.scaleBy(x: 1, y: -1)

// Background: deep purple to dark teal, with a soft golden glow behind the card.
let bg = CGGradient(colorsSpace: cs, colors: [c(0x2E1A52), c(0x0E2F3F)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: 0), end: CGPoint(x: size, y: size), options: [])
let glow = CGGradient(colorsSpace: cs, colors: [c(0xF2C14E, 0.35), c(0xF2C14E, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 500, y: 480), startRadius: 0, endCenter: CGPoint(x: 500, y: 480), endRadius: 460, options: [])

// The card, tilted a little.
ctx.saveGState()
ctx.translateBy(x: 492, y: 486)
ctx.rotate(by: -0.12)
let cw = 400.0, ch = cw / 0.716
let card = CGRect(x: -cw / 2, y: -ch / 2, width: cw, height: ch)
ctx.setShadow(offset: CGSize(width: 0, height: 18), blur: 40, color: c(0x000000, 0.5))
ctx.addPath(CGPath(roundedRect: card, cornerWidth: 34, cornerHeight: 34, transform: nil))
ctx.setFillColor(c(0x2A1D14))
ctx.fillPath()
ctx.setShadow(offset: .zero, blur: 0, color: nil)
let face = card.insetBy(dx: 22, dy: 22)
ctx.saveGState()
ctx.addPath(CGPath(roundedRect: face, cornerWidth: 18, cornerHeight: 18, transform: nil))
ctx.clip()
let parchment = CGGradient(colorsSpace: cs, colors: [c(0xF6EAD0), c(0xD8C092)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(parchment, start: CGPoint(x: 0, y: face.minY), end: CGPoint(x: 0, y: face.maxY), options: [])
ctx.restoreGState()
// Title bar and text box, as plain shapes.
ctx.setFillColor(c(0x2A1D14, 0.85))
ctx.fill(CGRect(x: face.minX + 26, y: face.minY + 28, width: face.width - 52, height: 34))
ctx.setFillColor(c(0x2A1D14, 0.18))
ctx.addPath(CGPath(roundedRect: CGRect(x: face.minX + 26, y: face.maxY - 150, width: face.width - 52, height: 120), cornerWidth: 10, cornerHeight: 10, transform: nil))
ctx.fillPath()
// A four-pointed star in the art area.
func star(center p: CGPoint, long: CGFloat, short: CGFloat) -> CGPath {
    let path = CGMutablePath()
    for i in 0..<8 {
        let r = i % 2 == 0 ? long : short
        let a = CGFloat(i) * .pi / 4 - .pi / 2
        let pt = CGPoint(x: p.x + cos(a) * r, y: p.y + sin(a) * r)
        i == 0 ? path.move(to: pt) : path.addLine(to: pt)
    }
    path.closeSubpath()
    return path
}
let artCenter = CGPoint(x: 0, y: -10)
ctx.addPath(star(center: artCenter, long: 118, short: 30))
ctx.setFillColor(c(0x5B2E91))
ctx.fillPath()
ctx.addPath(star(center: artCenter, long: 60, short: 16))
ctx.setFillColor(c(0xF2C14E))
ctx.fillPath()
ctx.restoreGState()

// Camera frame corners, as the app draws around a found card.
ctx.setStrokeColor(c(0xF2C14E))
ctx.setLineWidth(34)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
let f = CGRect(x: 176, y: 120, width: 640, height: 760), l = 120.0
for (p, dx, dy) in [(CGPoint(x: f.minX, y: f.minY), 1.0, 1.0), (CGPoint(x: f.maxX, y: f.minY), -1.0, 1.0),
                    (CGPoint(x: f.minX, y: f.maxY), 1.0, -1.0), (CGPoint(x: f.maxX, y: f.maxY), -1.0, -1.0)] {
    ctx.move(to: CGPoint(x: p.x, y: p.y + dy * l))
    ctx.addLine(to: p)
    ctx.addLine(to: CGPoint(x: p.x + dx * l, y: p.y))
    ctx.strokePath()
}

// Green check badge.
let badge = CGPoint(x: 770, y: 780), r = 150.0
ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 30, color: c(0x000000, 0.45))
ctx.setFillColor(c(0xFFFFFF))
ctx.fillEllipse(in: CGRect(x: badge.x - r - 16, y: badge.y - r - 16, width: 2 * (r + 16), height: 2 * (r + 16)))
ctx.setShadow(offset: .zero, blur: 0, color: nil)
ctx.setFillColor(c(0x24A85E))
ctx.fillEllipse(in: CGRect(x: badge.x - r, y: badge.y - r, width: 2 * r, height: 2 * r))
ctx.setStrokeColor(c(0xFFFFFF))
ctx.setLineWidth(40)
ctx.move(to: CGPoint(x: badge.x - 70, y: badge.y + 4))
ctx.addLine(to: CGPoint(x: badge.x - 18, y: badge.y + 58))
ctx.addLine(to: CGPoint(x: badge.x + 78, y: badge.y - 56))
ctx.strokePath()

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
CGImageDestinationFinalize(dest)
print("wrote \(out.path)")
