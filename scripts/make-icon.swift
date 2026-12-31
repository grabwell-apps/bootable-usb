// Draws the app icon (our own design: a silver USB stick with a green "start" arrow on a deep teal tile) into an
// .iconset folder. Usage: swift scripts/make-icon.swift <out.iconset>
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // Tile.
    let tile = NSBezierPath(roundedRect: NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8), xRadius: s * 0.18, yRadius: s * 0.18)
    NSGradient(colors: [NSColor(red: 0.10, green: 0.45, blue: 0.47, alpha: 1), NSColor(red: 0.05, green: 0.22, blue: 0.27, alpha: 1)])!
        .draw(in: tile, angle: -90)

    // Stick body (tilted), connector and its two holes.
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.saveGState()
    ctx.translateBy(x: s * 0.5, y: s * 0.5)
    ctx.rotate(by: -.pi / 4)
    let body = NSBezierPath(roundedRect: NSRect(x: -s * 0.13, y: -s * 0.30, width: s * 0.26, height: s * 0.40), xRadius: s * 0.05, yRadius: s * 0.05)
    NSGradient(colors: [NSColor(white: 0.97, alpha: 1), NSColor(white: 0.72, alpha: 1)])!.draw(in: body, angle: 0)
    let plug = NSBezierPath(rect: NSRect(x: -s * 0.09, y: s * 0.10, width: s * 0.18, height: s * 0.15))
    NSColor(white: 0.85, alpha: 1).setFill(); plug.fill()
    NSColor(white: 0.55, alpha: 1).setStroke(); plug.lineWidth = max(1, s * 0.008); plug.stroke()
    NSColor(white: 0.45, alpha: 1).setFill()
    NSBezierPath(rect: NSRect(x: -s * 0.055, y: s * 0.17, width: s * 0.035, height: s * 0.035)).fill()
    NSBezierPath(rect: NSRect(x: s * 0.02, y: s * 0.17, width: s * 0.035, height: s * 0.035)).fill()
    ctx.restoreGState()

    // Green "start" arrow (a play triangle in a circle) at the lower right.
    let c = NSPoint(x: s * 0.66, y: s * 0.32), r = s * 0.13
    let disc = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
    NSColor(red: 0.20, green: 0.78, blue: 0.40, alpha: 1).setFill(); disc.fill()
    NSColor.white.setStroke(); disc.lineWidth = max(1, s * 0.014); disc.stroke()
    let tri = NSBezierPath()
    tri.move(to: NSPoint(x: c.x - r * 0.35, y: c.y - r * 0.5))
    tri.line(to: NSPoint(x: c.x - r * 0.35, y: c.y + r * 0.5))
    tri.line(to: NSPoint(x: c.x + r * 0.55, y: c.y))
    tri.close()
    NSColor.white.setFill(); tri.fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                   ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! draw(px).write(to: URL(fileURLWithPath: "\(out)/icon_\(name).png"))
}
