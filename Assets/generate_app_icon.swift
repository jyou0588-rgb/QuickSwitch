import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    fatalError("Usage: generate_app_icon.swift <output.png>")
}

let canvasSize = 1024
guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: canvasSize,
    pixelsHigh: canvasSize,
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
guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
    fatalError("Failed to create graphics context")
}
NSGraphicsContext.current = context

// macOS icon grid: 824x824 squircle centered inside 1024x1024 canvas (~10% outer margin).
let inset: CGFloat = 100
let cardRect = NSRect(x: inset, y: inset, width: CGFloat(canvasSize) - inset * 2, height: CGFloat(canvasSize) - inset * 2)
let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 185, yRadius: 185)

let shadow = NSShadow()
shadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.28)
shadow.shadowOffset = NSSize(width: 0, height: -16)
shadow.shadowBlurRadius = 28

NSGraphicsContext.saveGraphicsState()
shadow.set()
NSColor(calibratedRed: 0.11, green: 0.12, blue: 0.15, alpha: 1).setFill()
cardPath.fill()
NSGraphicsContext.restoreGraphicsState()

// Subtle top highlight border
NSColor(calibratedWhite: 1, alpha: 0.10).setStroke()
cardPath.lineWidth = 4
cardPath.stroke()

// Dual switch glyph scaled proportionally inside the 824x824 card
NSColor.white.setStroke()
NSColor.white.setFill()
let trackWidth: CGFloat = 540
let trackHeight: CGFloat = 136
let trackX: CGFloat = (CGFloat(canvasSize) - trackWidth) / 2
let stroke: CGFloat = 38
let knobSize: CGFloat = 90
let knobInset: CGFloat = (trackHeight - knobSize) / 2

let upperY: CGFloat = 556
let upper = NSBezierPath(roundedRect: NSRect(x: trackX, y: upperY, width: trackWidth, height: trackHeight), xRadius: trackHeight / 2, yRadius: trackHeight / 2)
upper.lineWidth = stroke
upper.stroke()
NSBezierPath(ovalIn: NSRect(x: trackX + trackWidth - knobSize - knobInset, y: upperY + knobInset, width: knobSize, height: knobSize)).fill()

let lowerY: CGFloat = 332
let lower = NSBezierPath(roundedRect: NSRect(x: trackX, y: lowerY, width: trackWidth, height: trackHeight), xRadius: trackHeight / 2, yRadius: trackHeight / 2)
lower.lineWidth = stroke
lower.stroke()
NSBezierPath(ovalIn: NSRect(x: trackX + knobInset, y: lowerY + knobInset, width: knobSize, height: knobSize)).fill()

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("Failed to encode PNG")
}
try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
