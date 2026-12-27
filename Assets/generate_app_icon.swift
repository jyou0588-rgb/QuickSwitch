import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    fatalError("Usage: generate_app_icon.swift <output.png>")
}

let size = 1024
guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: size,
    pixelsHigh: size,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else {
    fatalError("Failed to create bitmap representation")
}

NSGraphicsContext.saveGraphicsState()
guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
    fatalError("Failed to create graphics context")
}
NSGraphicsContext.current = ctx

// Standard macOS icon geometry: 824x824 continuous rounded rect inside 1024x1024 transparent canvas
let inset: CGFloat = 100
let card = NSRect(x: inset, y: inset, width: CGFloat(size) - inset * 2, height: CGFloat(size) - inset * 2)
let cardPath = NSBezierPath(roundedRect: card, xRadius: 186, yRadius: 186)

let shadow = NSShadow()
shadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.26)
shadow.shadowOffset = NSSize(width: 0, height: -18)
shadow.shadowBlurRadius = 30
NSGraphicsContext.saveGraphicsState()
shadow.set()
NSColor(calibratedRed: 0.89, green: 0.905, blue: 0.925, alpha: 1).setFill()
cardPath.fill()
NSGraphicsContext.restoreGraphicsState()

NSGraphicsContext.saveGraphicsState()
cardPath.addClip()
NSGradient(
    starting: NSColor(calibratedRed: 0.98, green: 0.985, blue: 0.992, alpha: 1),
    ending: NSColor(calibratedRed: 0.89, green: 0.905, blue: 0.925, alpha: 1)
)!.draw(in: card, angle: -90)
let rim = NSBezierPath(roundedRect: card.insetBy(dx: 2, dy: 2), xRadius: 184, yRadius: 184)
rim.lineWidth = 3.5
NSColor(calibratedWhite: 1, alpha: 0.85).setStroke()
rim.stroke()
NSGraphicsContext.restoreGraphicsState()

let w: CGFloat = 472
let h: CGFloat = 172
let gap: CGFloat = 60
let x = card.midX - w / 2
let upperY = card.midY + gap / 2
let lowerY = card.midY - gap / 2 - h
let kSize: CGFloat = 132
let kPad: CGFloat = (h - kSize) / 2

let knobShadow = NSShadow()
knobShadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.22)
knobShadow.shadowOffset = NSSize(width: 0, height: -6)
knobShadow.shadowBlurRadius = 14

// Upper ON switch
let upper = NSBezierPath(roundedRect: NSRect(x: x, y: upperY, width: w, height: h), xRadius: h / 2, yRadius: h / 2)
NSColor(calibratedRed: 0.13, green: 0.14, blue: 0.16, alpha: 1).setFill()
upper.fill()

NSGraphicsContext.saveGraphicsState()
knobShadow.set()
NSColor.white.setFill()
NSBezierPath(ovalIn: NSRect(x: x + w - kSize - kPad, y: upperY + kPad, width: kSize, height: kSize)).fill()
NSGraphicsContext.restoreGraphicsState()

// Lower OFF switch
let lower = NSBezierPath(roundedRect: NSRect(x: x, y: lowerY, width: w, height: h), xRadius: h / 2, yRadius: h / 2)
NSColor(calibratedRed: 0.78, green: 0.80, blue: 0.835, alpha: 1).setFill()
lower.fill()

NSGraphicsContext.saveGraphicsState()
knobShadow.set()
NSColor.white.setFill()
NSBezierPath(ovalIn: NSRect(x: x + kPad, y: lowerY + kPad, width: kSize, height: kSize)).fill()
NSGraphicsContext.restoreGraphicsState()

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("Failed to encode PNG")
}
try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
