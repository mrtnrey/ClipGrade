// Renders the app icon (hue ring around a landscape, ungraded on the left and graded on the right) to a 1024 px PNG: swift make_icon.swift out.png
import AppKit
let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext
let inset: CGFloat = 100, r = size - inset * 2
let bg = NSBezierPath(roundedRect: NSRect(x: inset, y: inset, width: r, height: r), xRadius: r * 0.225, yRadius: r * 0.225)
NSGradient(colors: [NSColor(calibratedWhite: 0.16, alpha: 1), NSColor(calibratedWhite: 0.05, alpha: 1)])!.draw(in: bg, angle: -90)
let c = CGPoint(x: size / 2, y: size / 2)
let steps = 360
for i in 0..<steps {
    let a0 = CGFloat(i) / CGFloat(steps) * 2 * .pi, a1 = CGFloat(i + 1) / CGFloat(steps) * 2 * .pi + 0.01
    ctx.setFillColor(NSColor(calibratedHue: CGFloat(i) / CGFloat(steps), saturation: 0.75, brightness: 0.95, alpha: 1).cgColor)
    ctx.move(to: c)
    ctx.addArc(center: c, radius: 300, startAngle: a0, endAngle: a1, clockwise: false)
    ctx.fillPath()
}
ctx.setFillColor(NSColor(calibratedWhite: 0.09, alpha: 1).cgColor)
ctx.fillEllipse(in: CGRect(x: c.x - 205, y: c.y - 205, width: 410, height: 410))

// The landscape: sky, sun and two hills, drawn once flat and once in colour, clipped to each half.
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor { NSColor(calibratedRed: r, green: g, blue: b, alpha: 1) }
func landscape(sky: [NSColor], sun: NSColor, far: NSColor, near: NSColor) {
    NSGradient(colors: sky)!.draw(in: NSRect(x: c.x - 180, y: c.y - 180, width: 360, height: 360), angle: 90)
    sun.setFill()
    NSBezierPath(ovalIn: NSRect(x: c.x - 58, y: c.y - 26, width: 116, height: 116)).fill()
    func hill(_ color: NSColor, _ y0: CGFloat, _ y1: CGFloat, _ bend0: CGFloat, _ bend1: CGFloat) {
        let p = NSBezierPath()
        p.move(to: CGPoint(x: c.x - 180, y: c.y - 180))
        p.line(to: CGPoint(x: c.x - 180, y: c.y + y0))
        p.curve(to: CGPoint(x: c.x + 180, y: c.y + y1), controlPoint1: CGPoint(x: c.x - 60, y: c.y + bend0),
                controlPoint2: CGPoint(x: c.x + 60, y: c.y + bend1))
        p.line(to: CGPoint(x: c.x + 180, y: c.y - 180))
        p.close()
        color.setFill(); p.fill()
    }
    hill(far, -10, -30, 30, -70)
    hill(near, -100, -50, -110, -20)
}
let halves: [(x: CGFloat, draw: () -> Void)] = [
    (c.x - 180, { landscape(sky: [rgb(0.62, 0.62, 0.61), rgb(0.50, 0.52, 0.54)], sun: rgb(0.76, 0.76, 0.74),
                            far: rgb(0.42, 0.43, 0.43), near: rgb(0.32, 0.33, 0.33)) }),
    (c.x, { landscape(sky: [rgb(1.00, 0.66, 0.30), rgb(0.16, 0.42, 0.68)], sun: rgb(1.00, 0.93, 0.70),
                      far: rgb(0.10, 0.42, 0.45), near: rgb(0.05, 0.24, 0.29)) }),
]
for half in halves {
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: c.x - 180, y: c.y - 180, width: 360, height: 360)); ctx.clip()
    ctx.clip(to: CGRect(x: half.x, y: c.y - 180, width: 180, height: 360))
    half.draw()
    ctx.restoreGState()
}
NSColor.white.setFill()
NSRect(x: c.x - 4, y: c.y - 180, width: 8, height: 360).fill()
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
