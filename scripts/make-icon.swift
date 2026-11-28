#!/usr/bin/env swift
// Draws ContribBar's app icon at each iconset size and packs it into Resources/AppIcon.icns.
// Run from anywhere with `swift scripts/make-icon.swift`; commit the .icns it writes.
//
// The artwork sits inside the standard macOS icon grid (an 824 pt continuous-corner tile on a
// 1024 pt canvas, with a transparent margin and a soft drop shadow). macOS 26 puts icons that
// don't fill that shape inside a grey tile, so keep to it when changing the design.
import AppKit
import ImageIO
import UniformTypeIdentifiers

let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let output = repo.appendingPathComponent("Resources/AppIcon.icns")

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

// GitHub's dark-mode contribution greens, brightest first (the panel's palette).
let l4 = rgb(0x39D353), l3 = rgb(0x26A641), l2 = rgb(0x006D32), l1 = rgb(0x0E4429)
// The approved notification mockup's pattern, row by row from the top.
let grid: [[CGColor]] = [[l4, l2, l3], [l1, l4, l2], [l3, l4, l1]]

/// A rounded rect with Apple's continuous ("squircle") corners: the curve eases out of each
/// edge over 1.53 × radius instead of meeting it abruptly like a circular arc.
func continuousRoundedRect(_ r: CGRect, radius: CGFloat) -> CGPath {
    let p = CGMutablePath()
    // Each corner as (corner point, unit vector along the incoming edge, unit vector along the outgoing edge).
    let corners: [(CGPoint, CGVector, CGVector)] = [
        (CGPoint(x: r.maxX, y: r.maxY), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: -1)),
        (CGPoint(x: r.maxX, y: r.minY), CGVector(dx: 0, dy: -1), CGVector(dx: -1, dy: 0)),
        (CGPoint(x: r.minX, y: r.minY), CGVector(dx: -1, dy: 0), CGVector(dx: 0, dy: 1)),
        (CGPoint(x: r.minX, y: r.maxY), CGVector(dx: 0, dy: 1), CGVector(dx: 1, dy: 0)),
    ]
    // Point at `back` × radius before the corner on the incoming edge and `out` × radius along the outgoing one.
    func pt(_ c: (CGPoint, CGVector, CGVector), _ back: CGFloat, _ out: CGFloat) -> CGPoint {
        CGPoint(x: c.0.x - c.1.dx * back * radius + c.2.dx * out * radius,
                y: c.0.y - c.1.dy * back * radius + c.2.dy * out * radius)
    }
    p.move(to: pt(corners[3], 0, 1.52866483))
    for c in corners {
        p.addLine(to: pt(c, 1.52866483, 0))
        p.addCurve(to: pt(c, 0.66993427, 0.06549600),
                   control1: pt(c, 1.08849323, 0), control2: pt(c, 0.86840689, 0.02249949))
        p.addCurve(to: pt(c, 0.06549600, 0.66993427),
                   control1: pt(c, 0.37081174, 0.16377078), control2: pt(c, 0.16377078, 0.37081174))
        p.addCurve(to: pt(c, 0, 1.52866483),
                   control1: pt(c, 0.02249949, 0.86840689), control2: pt(c, 0, 1.08849323))
    }
    p.closeSubpath()
    return p
}

func render(pixels: Int) -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let s = CGFloat(pixels) / 1024 // Everything below is in 1024-canvas units.
    ctx.scaleBy(x: s, y: s)

    // Tile: 824 × 824, centred, ~185 corner radius, per Apple's macOS icon template.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = continuousRoundedRect(tile, radius: 185.4)

    // Drop shadow, offset down. Kept soft so it doesn't muddy the margin at small sizes.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12 * s), blur: 28 * s, color: rgb(0x000000, 0.35))
    ctx.addPath(tilePath)
    ctx.setFillColor(rgb(0x1B1F24))
    ctx.fillPath()
    ctx.restoreGState()

    // A very slight top-to-bottom gradient around the mockup's #1B1F24.
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()
    let tileGradient = CGGradient(colorsSpace: space, colors: [rgb(0x242A31), rgb(0x161A1E)] as CFArray,
                                  locations: [0, 1])!
    ctx.drawLinearGradient(tileGradient, start: CGPoint(x: 0, y: tile.maxY), end: CGPoint(x: 0, y: tile.minY), options: [])
    ctx.restoreGState()

    // A faint light edge, brighter at the top, so the dark tile doesn't sink into dark backgrounds.
    if pixels >= 64 {
        ctx.saveGState()
        ctx.addPath(tilePath)
        ctx.clip()
        ctx.addPath(tilePath)
        ctx.setLineWidth(6)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        let edge = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0.16), rgb(0xFFFFFF, 0.03)] as CFArray,
                              locations: [0, 1])!
        ctx.drawLinearGradient(edge, start: CGPoint(x: 0, y: tile.maxY), end: CGPoint(x: 0, y: tile.minY), options: [])
        ctx.restoreGState()
    }

    // The grid. Proportions follow the mockup (padding 6/32 and gap 2/32 of the tile); small
    // sizes snap cells to whole pixels so the squares stay crisp.
    let n = CGFloat(grid.count)
    var gap = tile.width * 0.0625
    var cell = (tile.width - 2 * tile.width * 0.1875 - (n - 1) * gap) / n
    if pixels <= 64 {
        cell = (cell * s).rounded() / s
        gap = max(1, (gap * s).rounded()) / s
    }
    let span = n * cell + (n - 1) * gap
    let origin = CGPoint(x: (512 - span / 2) * s, y: (512 - span / 2) * s)
    let snapped = CGPoint(x: (pixels <= 64 ? origin.x.rounded() : origin.x) / s,
                          y: (pixels <= 64 ? origin.y.rounded() : origin.y) / s)
    for (row, colors) in grid.enumerated() {
        for (col, color) in colors.enumerated() {
            let rect = CGRect(x: snapped.x + CGFloat(col) * (cell + gap),
                              y: snapped.y + span - CGFloat(row + 1) * cell - CGFloat(row) * gap,
                              width: cell, height: cell)
            let radius = pixels <= 32 ? cell * 0.12 : cell * 0.2
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.setFillColor(color)
            ctx.fillPath()
        }
    }
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL, scale: Int) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    let dpi = 72 * scale
    CGImageDestinationAddImage(dest, image, [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { fatalError("Couldn't write \(url.path)") }
}

let fm = FileManager.default
let iconset = fm.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: iconset) }

// No 1x 16 or 32 px images: on macOS 26 an icns that has them is shown inside the grey tile at
// those sizes, even when they're exact downscales of the 1024. Without them the system scales
// the @2x and 128 px images down, which it leaves alone.
let reps = [(16, 2), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]
for (points, scale) in reps {
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    writePNG(render(pixels: points * scale), to: iconset.appendingPathComponent(name), scale: scale)
}

try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed") }
print("Wrote \(output.path)")
