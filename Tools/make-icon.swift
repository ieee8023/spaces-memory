// Draws the app icon: three desktops fanned out like Mission Control, each
// with its own little windows, and a pushpin keeping the front one in place.
//
//   swift Tools/make-icon.swift out.iconset    writes the PNG sizes iconutil needs
//   swift Tools/make-icon.swift icon.png       writes one 1024×1024 PNG
//
// build.sh runs it and turns the result into AppIcon.icns.

import AppKit

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func gradient(_ c: CGContext, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
    let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil)!
    c.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

/// One desktop: a card with a menu bar and two small windows in its own colors.
func desktop(_ c: CGContext, center: CGPoint, angle: CGFloat, wallpaper: [CGColor], windows: [UInt32]) {
    let w: CGFloat = 520, h: CGFloat = 360
    c.saveGState()
    c.translateBy(x: center.x, y: center.y)
    c.rotate(by: angle * .pi / 180)
    let card = CGRect(x: -w / 2, y: -h / 2, width: w, height: h)

    c.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: rgb(0x1A0B3D, 0.45))
    c.addPath(rounded(card, 34)); c.setFillColor(rgb(0xFFFFFF)); c.fillPath()
    c.setShadow(offset: .zero, blur: 0, color: nil)

    // Wallpaper
    c.saveGState()
    c.addPath(rounded(card.insetBy(dx: 10, dy: 10), 26)); c.clip()
    gradient(c, wallpaper, from: CGPoint(x: card.minX, y: card.maxY), to: CGPoint(x: card.maxX, y: card.minY))
    // Menu bar
    c.setFillColor(rgb(0xFFFFFF, 0.55))
    c.fill(CGRect(x: card.minX, y: card.maxY - 46, width: w, height: 36))
    c.restoreGState()

    // Two windows: a big one at the back, a small one in front.
    let frames = [CGRect(x: -w / 2 + 44, y: -h / 2 + 52, width: 270, height: 200),
                  CGRect(x: 10, y: -h / 2 + 34, width: 210, height: 160)]
    for (f, color) in zip(frames, windows) {
        c.setShadow(offset: CGSize(width: 0, height: -5), blur: 12, color: rgb(0x000000, 0.25))
        c.addPath(rounded(f, 16)); c.setFillColor(rgb(0xFFFFFF)); c.fillPath()
        c.setShadow(offset: .zero, blur: 0, color: nil)
        c.saveGState()
        c.addPath(rounded(f, 16)); c.clip()
        c.setFillColor(rgb(color)); c.fill(CGRect(x: f.minX, y: f.maxY - 34, width: f.width, height: 34))
        c.restoreGState()
        for (i, dot) in [0xFF5F57, 0xFEBC2E, 0x28C840].enumerated() {
            c.setFillColor(rgb(UInt32(dot)))
            c.fillEllipse(in: CGRect(x: f.minX + 14 + CGFloat(i) * 20, y: f.maxY - 24, width: 13, height: 13))
        }
        c.setFillColor(rgb(color, 0.22))
        for line in 0..<3 {
            let lw = (f.width - 40) * [0.9, 0.7, 0.8][line]
            c.addPath(rounded(CGRect(x: f.minX + 20, y: f.maxY - 64 - CGFloat(line) * 26, width: lw, height: 12), 6))
            c.fillPath()
        }
    }
    c.restoreGState()
}

/// A red pushpin, its point at `tip`.
func pin(_ c: CGContext, tip: CGPoint) {
    c.saveGState()
    c.translateBy(x: tip.x, y: tip.y)
    c.rotate(by: -28 * .pi / 180)
    // Needle
    c.setShadow(offset: CGSize(width: 8, height: -10), blur: 14, color: rgb(0x000000, 0.35))
    c.setStrokeColor(rgb(0xC9CDD6)); c.setLineWidth(14); c.setLineCap(.round)
    c.move(to: .zero); c.addLine(to: CGPoint(x: 0, y: 120)); c.strokePath()
    // Collar and head
    c.addPath(rounded(CGRect(x: -52, y: 108, width: 104, height: 34), 17))
    c.setFillColor(rgb(0xD62D4A)); c.fillPath()
    c.addPath(rounded(CGRect(x: -36, y: 136, width: 72, height: 70), 20))
    c.setFillColor(rgb(0xE8395A)); c.fillPath()
    c.setShadow(offset: .zero, blur: 0, color: nil)
    c.saveGState()
    let head = CGRect(x: -74, y: 196, width: 148, height: 118)
    c.addEllipse(in: head); c.clip()
    gradient(c, [rgb(0xFF6B85), rgb(0xD11E40)], from: CGPoint(x: -60, y: 310), to: CGPoint(x: 60, y: 200))
    c.restoreGState()
    c.setFillColor(rgb(0xFFFFFF, 0.6))
    c.fillEllipse(in: CGRect(x: -44, y: 262, width: 46, height: 28))
    c.restoreGState()
}

func drawIcon(_ c: CGContext) {
    // macOS icon grid: an 824-point rounded square centered in 1024.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    c.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0x000000, 0.3))
    c.addPath(rounded(tile, 185)); c.setFillColor(rgb(0x6A4BFF)); c.fillPath()
    c.setShadow(offset: .zero, blur: 0, color: nil)
    c.saveGState()
    c.addPath(rounded(tile, 185)); c.clip()
    gradient(c, [rgb(0xFFB25B), rgb(0xFF5E8A), rgb(0x6A4BFF)],
             from: CGPoint(x: 200, y: 924), to: CGPoint(x: 824, y: 100))
    // A soft glow behind the cards
    c.setFillColor(rgb(0xFFFFFF, 0.12)); c.fillEllipse(in: CGRect(x: 180, y: 260, width: 660, height: 560))

    desktop(c, center: CGPoint(x: 410, y: 640), angle: 11,
            wallpaper: [rgb(0x7BE0C3), rgb(0x2F9E8F)], windows: [0x2F9E8F, 0x7A5CFF])
    desktop(c, center: CGPoint(x: 615, y: 545), angle: -9,
            wallpaper: [rgb(0xFFD36E), rgb(0xFF8A4C)], windows: [0xFF8A4C, 0x2F9E8F])
    desktop(c, center: CGPoint(x: 490, y: 375), angle: 3,
            wallpaper: [rgb(0x8EC5FF), rgb(0x5B6CFF)], windows: [0x5B6CFF, 0xFF5E8A])
    c.restoreGState()

    pin(c, tip: CGPoint(x: 668, y: 468))
}

func png(size: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    let c = ctx.cgContext
    c.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    c.interpolationQuality = .high
    drawIcon(c)
    ctx.flushGraphics()
    return rep.representation(using: .png, properties: [:])!
}

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
if out.hasSuffix(".iconset") {
    try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    for base in [16, 32, 128, 256, 512] {
        try png(size: base).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base).png"))
        try png(size: base * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base)@2x.png"))
    }
} else {
    try png(size: 1024).write(to: URL(fileURLWithPath: out))
}
