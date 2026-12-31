// Draws the app icon: Astra's pink ball with a fork and knife.
// Run from this folder's parent: swift Tools/render_icon.swift
import AppKit

let astra = NSImage(contentsOfFile: "../AstraDisplay/AstraDisplay/Assets.xcassets/AppIcon.appiconset/icon.png")!
let side = 1024
let canvas = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!   // icons can't be see-through
NSGraphicsContext.current = NSGraphicsContext(cgContext: canvas, flipped: false)
astra.draw(in: NSRect(x: 0, y: 0, width: side, height: side))

let style = NSImage.SymbolConfiguration(pointSize: 330, weight: .medium)
    .applying(.init(paletteColors: [.white]))
let fork = NSImage(systemSymbolName: "fork.knife", accessibilityDescription: nil)!.withSymbolConfiguration(style)!
let shadow = NSShadow()
shadow.shadowColor = NSColor(red: 0.5, green: 0.05, blue: 0.2, alpha: 0.35)
shadow.shadowBlurRadius = 30
shadow.shadowOffset = NSSize(width: 0, height: -10)
shadow.set()
fork.draw(at: NSPoint(x: 530 - fork.size.width / 2, y: 508 - fork.size.height / 2),
          from: .zero, operation: .sourceOver, fraction: 1)
try NSBitmapImageRep(cgImage: canvas.makeImage()!).representation(using: .png, properties: [:])!
    .write(to: URL(fileURLWithPath: "AstraHealth/Assets.xcassets/AppIcon.appiconset/icon.png"))
