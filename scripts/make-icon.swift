// Original vector artwork for 定点. Rebuild with the command in scripts/README.md.
import AppKit
import Foundation

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let iconset = root.appendingPathComponent(".cache/AppIcon.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: root.appendingPathComponent("Assets"), withIntermediateDirectories: true)

func render(_ pixels: Int) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                 isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let scale = NSAffineTransform()
    scale.scale(by: CGFloat(pixels) / 1024)
    scale.concat()
    let tile = NSBezierPath(roundedRect: NSRect(x: 64, y: 64, width: 896, height: 896), xRadius: 198, yRadius: 198)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
    shadow.shadowBlurRadius = 22
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.set()
    NSColor(calibratedRed: 0.10, green: 0.25, blue: 0.66, alpha: 1).setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [NSColor(calibratedRed: 0.15, green: 0.24, blue: 0.76, alpha: 1),
                        NSColor(calibratedRed: 0.07, green: 0.65, blue: 0.96, alpha: 1)])!
        .draw(in: tile, angle: 62)
    NSGraphicsContext.saveGraphicsState()
    tile.addClip()
    NSColor.white.withAlphaComponent(0.10).setStroke()
    for radius in [320.0, 460.0, 610.0] {
        let circle = NSBezierPath(ovalIn: NSRect(x: 512-radius, y: 550-radius, width: radius*2, height: radius*2))
        circle.lineWidth = 4
        circle.stroke()
    }
    let road = NSBezierPath()
    road.move(to: NSPoint(x: 85, y: 175)); road.line(to: NSPoint(x: 890, y: 790))
    road.lineWidth = 32
    NSColor.white.withAlphaComponent(0.07).setStroke(); road.stroke()
    NSGraphicsContext.restoreGraphicsState()
    let halo = NSBezierPath(ovalIn: NSRect(x: 400, y: 187, width: 224, height: 46))
    NSColor.white.withAlphaComponent(0.19).setFill(); halo.fill()
    let pin = NSBezierPath()
    pin.move(to: NSPoint(x: 512, y: 238))
    pin.curve(to: NSPoint(x: 292, y: 578), controlPoint1: NSPoint(x: 458, y: 315), controlPoint2: NSPoint(x: 292, y: 425))
    pin.curve(to: NSPoint(x: 512, y: 798), controlPoint1: NSPoint(x: 292, y: 700), controlPoint2: NSPoint(x: 390, y: 798))
    pin.curve(to: NSPoint(x: 732, y: 578), controlPoint1: NSPoint(x: 634, y: 798), controlPoint2: NSPoint(x: 732, y: 700))
    pin.curve(to: NSPoint(x: 512, y: 238), controlPoint1: NSPoint(x: 732, y: 425), controlPoint2: NSPoint(x: 566, y: 315))
    pin.close()
    pin.appendOval(in: NSRect(x: 421, y: 496, width: 182, height: 182))
    pin.windingRule = .evenOdd
    NSGraphicsContext.saveGraphicsState()
    let pinShadow = NSShadow()
    pinShadow.shadowColor = NSColor(calibratedRed: 0.03, green: 0.13, blue: 0.43, alpha: 0.35)
    pinShadow.shadowBlurRadius = 26
    pinShadow.shadowOffset = NSSize(width: 0, height: -12)
    pinShadow.set()
    NSColor.white.setFill(); pin.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}
for size in [16, 32, 128, 256, 512] {
    try render(size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
try render(1024).write(to: root.appendingPathComponent("Assets/AppIcon.png"))
