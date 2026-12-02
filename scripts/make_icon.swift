import AppKit
// ClassRecorder icon: a simple Apple-style squircle (blue → indigo) with a white record ring
// and a red dot. Usage: swift make_icon.swift out.png [size]
let out = CommandLine.arguments[1]
let size: CGFloat = CommandLine.arguments.count > 2 ? CGFloat(Double(CommandLine.arguments[2])!) : 1024
let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
    let s = size / 1024
    let ctx = NSGraphicsContext.current!.cgContext
    let body = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let squircle = NSBezierPath(roundedRect: body, xRadius: 185 * s, yRadius: 185 * s)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 28 * s, color: NSColor.black.withAlphaComponent(0.28).cgColor)
    NSGradient(colors: [NSColor(srgbRed: 0.24, green: 0.56, blue: 1.0, alpha: 1),
                        NSColor(srgbRed: 0.35, green: 0.30, blue: 0.86, alpha: 1)])!.draw(in: squircle, angle: -90)
    ctx.restoreGState()
    let c = NSPoint(x: 512 * s, y: 512 * s)
    // White ring
    let ring = NSBezierPath(ovalIn: NSRect(x: c.x - 250 * s, y: c.y - 250 * s, width: 500 * s, height: 500 * s))
    ring.lineWidth = 44 * s
    NSColor.white.setStroke()
    ring.stroke()
    // Red dot
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -6 * s), blur: 18 * s, color: NSColor.black.withAlphaComponent(0.25).cgColor)
    let dot = NSBezierPath(ovalIn: NSRect(x: c.x - 165 * s, y: c.y - 165 * s, width: 330 * s, height: 330 * s))
    NSGradient(colors: [NSColor(srgbRed: 1.0, green: 0.36, blue: 0.33, alpha: 1), NSColor(srgbRed: 0.92, green: 0.16, blue: 0.16, alpha: 1)])!.draw(in: dot, angle: -90)
    ctx.restoreGState()
    return true
}
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
