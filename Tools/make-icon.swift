// Draws the app icon and writes a 1024px PNG. Usage: swift Tools/make-icon.swift <output.png>
import AppKit

let size = 1024
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let context = NSGraphicsContext.current!.cgContext

func color(_ hex: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
}

// Background tile, following the macOS icon grid (824pt tile on a 1024pt canvas).
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
context.saveGState()
context.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: NSColor.black.withAlphaComponent(0.3).cgColor)
color(0xFFFFFF).setFill()
tilePath.fill()
context.restoreGState()
NSGradient(starting: color(0xFFFFFF), ending: color(0xECEEF1))!.draw(in: tilePath, angle: -90)

// Envelope body.
let envelope = NSRect(x: 232, y: 322, width: 560, height: 380)
let envelopePath = NSBezierPath(roundedRect: envelope, xRadius: 44, yRadius: 44)
context.saveGState()
context.setShadow(offset: CGSize(width: 0, height: -8), blur: 20, color: NSColor.black.withAlphaComponent(0.25).cgColor)
color(0xEA4335).setFill()
envelopePath.fill()
context.restoreGState()
NSGradient(starting: color(0xF0574A), ending: color(0xC9281F))!.draw(in: envelopePath, angle: -90)

// Flap.
context.saveGState()
envelopePath.addClip()
let flap = NSBezierPath()
flap.move(to: NSPoint(x: envelope.minX + 6, y: envelope.maxY - 6))
flap.line(to: NSPoint(x: envelope.midX, y: envelope.midY - 20))
flap.line(to: NSPoint(x: envelope.maxX - 6, y: envelope.maxY - 6))
flap.lineWidth = 34
flap.lineJoinStyle = .round
flap.lineCapStyle = .round
NSColor.white.setStroke()
flap.stroke()
context.restoreGState()

NSGraphicsContext.current = nil
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
