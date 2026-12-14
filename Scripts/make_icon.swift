#!/usr/bin/env swift
import AppKit
import Foundation

// Draws the Kulak app icon: a waveform whose bars taper like an ear's spiral,
// on a warm dark ground. No SF Symbol, so it stays crisp at 1024 and does not
// look like every other menu bar utility.

let sizes = [16, 32, 64, 128, 256, 512, 1024]
let outDir = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : FileManager.default.currentDirectoryPath + "/Kulak.iconset"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func draw(size: Int) -> NSBitmapImageRep {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    // Ground: a squircle with a soft vertical gradient, dark but not black.
    let inset = s * 0.055
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let path = CGPath(roundedRect: rect, cornerWidth: s * 0.225, cornerHeight: s * 0.225, transform: nil)
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let colors = [
        NSColor(calibratedRed: 0.109, green: 0.117, blue: 0.145, alpha: 1).cgColor,
        NSColor(calibratedRed: 0.043, green: 0.047, blue: 0.062, alpha: 1).cgColor,
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                 colors: colors, locations: [0, 1]) {
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: s),
                               end: CGPoint(x: 0, y: 0), options: [])
    }

    // Waveform. Heights are hand-set rather than random so the silhouette reads
    // as a considered mark at 16 points, where randomness turns to mush.
    let heights: [CGFloat] = [0.16, 0.34, 0.58, 0.86, 0.62, 0.96, 0.44, 0.72, 0.28, 0.13]
    let barCount = CGFloat(heights.count)
    let span = s * 0.60
    let barWidth = span / (barCount * 1.85)
    let gap = (span - barWidth * barCount) / (barCount - 1)
    let startX = (s - span) / 2
    let midY = s * 0.5

    for (i, h) in heights.enumerated() {
        let x = startX + CGFloat(i) * (barWidth + gap)
        let height = max(barWidth, s * 0.34 * h)
        let bar = CGRect(x: x, y: midY - height / 2, width: barWidth, height: height)
        // Warm off-white, with the tallest bars brightest so the eye lands on the peak.
        let brightness = 0.72 + 0.28 * h
        NSColor(calibratedRed: brightness, green: brightness * 0.985, blue: brightness * 0.94, alpha: 1).setFill()
        NSBezierPath(roundedRect: bar, xRadius: barWidth / 2, yRadius: barWidth / 2).fill()
    }
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

for size in sizes {
    let rep = draw(size: size)
    guard let data = rep.representation(using: .png, properties: [:]) else { continue }
    let scale1 = "\(outDir)/icon_\(size)x\(size).png"
    try? data.write(to: URL(fileURLWithPath: scale1))
    // Retina variants are the same pixel count at half the point size.
    let half = size / 2
    if half >= 16 {
        try? data.write(to: URL(fileURLWithPath: "\(outDir)/icon_\(half)x\(half)@2x.png"))
    }
}
print("wrote iconset to \(outDir)")
