import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    fatalError("Usage: generate_app_icon.swift <output.png>")
}

let side: CGFloat = 1024
let image = NSImage(size: NSSize(width: side, height: side))
image.lockFocus()

NSColor(calibratedRed: 0.11, green: 0.12, blue: 0.14, alpha: 1).setFill()
NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: side, height: side), xRadius: 220, yRadius: 220).fill()

NSColor.white.setStroke()
NSColor.white.setFill()
let trackWidth: CGFloat = 690
let trackHeight: CGFloat = 170
let trackX: CGFloat = (side - trackWidth) / 2
let stroke: CGFloat = 48

let upper = NSBezierPath(roundedRect: NSRect(x: trackX, y: 570, width: trackWidth, height: trackHeight), xRadius: trackHeight / 2, yRadius: trackHeight / 2)
upper.lineWidth = stroke
upper.stroke()
NSBezierPath(ovalIn: NSRect(x: 700, y: 599, width: 112, height: 112)).fill()

let lower = NSBezierPath(roundedRect: NSRect(x: trackX, y: 284, width: trackWidth, height: trackHeight), xRadius: trackHeight / 2, yRadius: trackHeight / 2)
lower.lineWidth = stroke
lower.stroke()
NSBezierPath(ovalIn: NSRect(x: 212, y: 313, width: 112, height: 112)).fill()

image.unlockFocus()
let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)
let png = bitmap?.representation(using: .png, properties: [:])
try png!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
