import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
func render(_ size: Int) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext
    cg.scaleBy(x: CGFloat(size)/1024, y: CGFloat(size)/1024)
    let square = NSBezierPath(roundedRect: NSRect(x: 86, y: 86, width: 852, height: 852), xRadius: 197, yRadius: 197)
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -12), blur: 21, color: NSColor.black.withAlphaComponent(0.23).cgColor)
    NSColor.black.setFill()
    square.fill()
    cg.restoreGState()
    let navy = NSColor(srgbRed: 0.02, green: 0.15, blue: 0.26, alpha: 1)
    let teal = NSColor(srgbRed: 0.03, green: 0.50, blue: 0.56, alpha: 1)
    NSGradient(starting: navy, ending: teal)!.draw(in: square, angle: 62)
    NSColor.white.withAlphaComponent(0.18).setStroke()
    square.lineWidth = 6
    square.stroke()
    cg.translateBy(x: 512, y: 512)
    let hue = NSColor(srgbRed: 0.29, green: 0.97, blue: 0.83, alpha: 1)
    for _ in 0..<6 {
        let blade = NSBezierPath()
        blade.move(to: NSPoint(x: -36, y: 99))
        blade.curve(to: NSPoint(x: -142, y: 259), controlPoint1: NSPoint(x: -42, y: 140), controlPoint2: NSPoint(x: -204, y: 205))
        blade.curve(to: NSPoint(x: 84, y: 298), controlPoint1: NSPoint(x: -74, y: 315), controlPoint2: NSPoint(x: 57, y: 331))
        blade.curve(to: NSPoint(x: 38, y: 99), controlPoint1: NSPoint(x: 133, y: 248), controlPoint2: NSPoint(x: 69, y: 107))
        blade.curve(to: NSPoint(x: -36, y: 99), controlPoint1: NSPoint(x: 18, y: 91), controlPoint2: NSPoint(x: -31, y: 85))
        blade.close()
        NSGradient(starting: hue, ending: .white)!.draw(in: blade, angle: 84)
        cg.rotate(by: .pi / 3)
    }
    NSColor.white.setFill()
    NSBezierPath(ovalIn: NSRect(x: -60, y: -60, width: 120, height: 120)).fill()
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}
for n in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 1 ? "" : "@2x"
        try render(n * scale).write(to: folder.appendingPathComponent("icon_\(n)x\(n)\(suffix).png"))
    }
}
