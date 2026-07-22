// Generates Resources/AppIcon.icns — run: swift scripts/make-icon.swift
//
// The icon is drawn rather than shipped as a binary blob nobody can edit: the
// notch silhouette says what the app is, and the pixel sprite is the same
// motif the island itself draws for each session (see PixelSpriteView).
import AppKit

let repo = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
let outDir = repo.appendingPathComponent("Resources")
let iconset = FileManager.default.temporaryDirectory
    .appendingPathComponent("AIIsland.iconset")

// 7x5 mirror-symmetric sprite in the same family PixelSpriteView draws, but
// hand-picked: a random pattern reads as scattered dots at icon sizes, where
// this one reads as a creature.
let X = true, o = false
let sprite: [[Bool]] = [
    [o, o, X, X, X, o, o],
    [o, X, X, X, X, X, o],
    [X, X, o, X, o, X, X],
    [X, X, X, X, X, X, X],
    [o, X, o, o, o, X, o],
]

// Lighter than the panel so the pure-black notch actually reads against it.
let backTop    = NSColor(red: 0.153, green: 0.169, blue: 0.196, alpha: 1)
let backBottom = NSColor(red: 0.075, green: 0.082, blue: 0.098, alpha: 1)
let green      = NSColor(red: 0.451, green: 0.902, blue: 0.451, alpha: 1)

func drawIcon(size: CGFloat) -> NSImage {
    let image = NSImage(size: NSSize(width: size, height: size))
    image.lockFocus()
    defer { image.unlockFocus() }
    guard let ctx = NSGraphicsContext.current?.cgContext else { return image }
    ctx.setShouldAntialias(true)

    // macOS icons leave a margin around a rounded "squircle" rather than
    // filling the tile edge to edge.
    let inset = size * 0.085
    let box = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let corner = box.width * 0.2237
    let squircle = CGPath(roundedRect: box, cornerWidth: corner, cornerHeight: corner,
                          transform: nil)
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()
    // Gentle top-to-bottom fall-off: flat black on black looked like a hole.
    let space = CGColorSpaceCreateDeviceRGB()
    if let grad = CGGradient(colorsSpace: space,
                             colors: [backTop.cgColor, backBottom.cgColor] as CFArray,
                             locations: [0, 1]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: box.midX, y: box.maxY),
                               end: CGPoint(x: box.midX, y: box.minY), options: [])
    }

    // The notch hangs flush from the top edge, exactly as the real island
    // hangs from the screen edge. Wide and shallow, like the 220x38 original.
    let notchW = box.width * 0.80
    let notchH = box.height * 0.52
    let notch = CGRect(x: box.midX - notchW / 2, y: box.maxY - notchH,
                       width: notchW, height: notchH)
    let radius = notchH * 0.42
    let path = CGMutablePath()
    path.move(to: CGPoint(x: notch.minX, y: notch.maxY))
    path.addLine(to: CGPoint(x: notch.minX, y: notch.minY + radius))
    path.addArc(tangent1End: CGPoint(x: notch.minX, y: notch.minY),
                tangent2End: CGPoint(x: notch.midX, y: notch.minY), radius: radius)
    path.addArc(tangent1End: CGPoint(x: notch.maxX, y: notch.minY),
                tangent2End: CGPoint(x: notch.maxX, y: notch.maxY), radius: radius)
    path.addLine(to: CGPoint(x: notch.maxX, y: notch.maxY))
    path.closeSubpath()
    ctx.addPath(path)
    ctx.setFillColor(NSColor.black.cgColor)
    ctx.fillPath()

    // Sprite centred in the notch, with a gap between pixels like the island's.
    // Fit the grid inside the notch rather than scaling it off the notch
    // width — scaling by width alone overflowed vertically and clipped.
    let cols = sprite[0].count, rows = sprite.count
    let gapRatio: CGFloat = 0.16
    let spanCols = CGFloat(cols) + CGFloat(cols - 1) * gapRatio
    let spanRows = CGFloat(rows) + CGFloat(rows - 1) * gapRatio
    let cell = min(notchW * 0.66 / spanCols, notchH * 0.56 / spanRows)
    let gap = cell * gapRatio
    let pitch = cell + gap
    let gridW = pitch * CGFloat(cols) - gap
    let gridH = pitch * CGFloat(rows) - gap
    let originX = notch.midX - gridW / 2
    // Nudge below centre: the notch's top corners are cut by the squircle.
    let originY = notch.midY - gridH / 2 - notch.height * 0.06
    ctx.setFillColor(green.cgColor)
    for (r, row) in sprite.enumerated() {
        for (c, on) in row.enumerated() where on {
            // Row 0 is the sprite's top, but CoreGraphics y grows upward.
            let rect = CGRect(x: originX + CGFloat(c) * pitch,
                              y: originY + CGFloat(rows - 1 - r) * pitch,
                              width: cell, height: cell)
            ctx.fill(rect)
        }
    }
    ctx.restoreGState()
    return image
}

func png(_ image: NSImage, _ pixels: Int) -> Data? {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let fm = FileManager.default
try? fm.removeItem(at: iconset)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

// (base point size, scale) → the names iconutil expects.
let variants: [(Int, Int)] = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1),
                              (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]
for (base, scale) in variants {
    let pixels = base * scale
    guard let data = png(drawIcon(size: CGFloat(pixels)), pixels) else {
        fatalError("render failed at \(pixels)px")
    }
    let suffix = scale == 2 ? "@2x" : ""
    let name = "icon_\(base)x\(base)\(suffix).png"
    try data.write(to: iconset.appendingPathComponent(name))
}

let icns = outDir.appendingPathComponent("AppIcon.icns")
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else { fatalError("iconutil failed") }
try? fm.removeItem(at: iconset)
print("wrote \(icns.path)")
