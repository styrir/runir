#!/usr/bin/env swift
// Builds the companion's AppIcon.icns from the committed 1024-point logo.
//
//   make-icns.swift <logo-1024.png> <out.icns>
//   make-icns.swift --template <logo-1024.png> <out.png>
//
// The logo is placed on the standard macOS icon tile (an 824-point rounded
// square centred in a 1024-point canvas, with a soft shadow), then rendered
// directly at each size macOS asks for, 16 to 1024 pixels, so small sizes are
// not scaled down from a larger bitmap. Nothing but the source PNG is stored
// in the repository; the .icns is generated at build time. Uses iconutil.
//
// With --template it writes instead the menu bar's template image: the rune alone, cut out of the logo's dark square, black
// with the mark as its alpha, 18 points high and drawn at twice that in pixels.
import AppKit
import Foundation

let args = CommandLine.arguments
let template = args.count == 4 && args[1] == "--template"
let paths = Array(args.dropFirst(template ? 2 : 1))
guard paths.count == 2, let image = NSImage(contentsOfFile: paths[0]),
      let logo = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    FileHandle.standardError.write(Data("usage: make-icns.swift [--template] <logo-1024.png> <out.icns or out.png>\n".utf8))
    exit(2)
}
guard logo.width == 1024, logo.height == 1024 else {
    FileHandle.standardError.write(Data("the logo must be 1024 x 1024 pixels\n".utf8))
    exit(2)
}

func png(pixels: Int) -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = .high
    let scale = CGFloat(pixels) / 1024
    let tile = CGRect(x: 100 * scale, y: 100 * scale, width: 824 * scale, height: 824 * scale)
    let outline = CGPath(roundedRect: tile, cornerWidth: 185.4 * scale, cornerHeight: 185.4 * scale, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 20 * scale,
                      color: CGColor(gray: 0, alpha: 0.35))
    context.addPath(outline)
    context.setFillColor(CGColor(srgbRed: 0.043, green: 0.059, blue: 0.09, alpha: 1))
    context.fillPath()
    context.restoreGState()
    context.saveGState()
    context.addPath(outline)
    context.clip()
    context.draw(logo, in: tile)
    context.restoreGState()
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

/// The rune's box on the logo's artboard is x 328…720, y 128…895 (as in RuneMark.swift). A pixel's alpha is how far its
/// colour is from the logo's background, so both shapes of the mark, and their smoothed edges, become one silhouette.
func templatePNG() -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    var logoPixels = [UInt8](repeating: 0, count: 1024 * 1024 * 4)
    let reading = CGContext(data: &logoPixels, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 1024 * 4,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    reading.draw(logo, in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
    let (left, top, width, height) = (328, 128, 392, 767)
    var mask = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let from = ((top + y) * 1024 + left + x) * 4
            let distance = (0..<3).map { abs(Int(logoPixels[from + $0]) - Int(logoPixels[$0])) }.max()!
            mask[(y * width + x) * 4 + 3] = UInt8(min(255, distance * 255 / 200))
        }
    }
    let cut = CGContext(data: &mask, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    let pixelsHigh = 36, pixelsWide = Int((Double(width * pixelsHigh) / Double(height)).rounded(.up))
    let context = CGContext(data: nil, width: pixelsWide, height: pixelsHigh, bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = .high
    let drawnWide = CGFloat(width * pixelsHigh) / CGFloat(height)
    context.draw(cut, in: CGRect(x: (CGFloat(pixelsWide) - drawnWide) / 2, y: 0, width: drawnWide, height: CGFloat(pixelsHigh)))
    let rep = NSBitmapImageRep(cgImage: context.makeImage()!)
    rep.size = NSSize(width: CGFloat(pixelsWide) / 2, height: CGFloat(pixelsHigh) / 2)
    return rep.representation(using: .png, properties: [:])!
}

if template {
    try templatePNG().write(to: URL(fileURLWithPath: paths[1]))
    exit(0)
}

let work = FileManager.default.temporaryDirectory.appendingPathComponent("runir-icon-\(UUID().uuidString)")
let iconset = work.appendingPathComponent("AppIcon.iconset")
defer { try? FileManager.default.removeItem(at: work) }
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try png(pixels: base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try png(pixels: base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}

let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["--convert", "icns", "--output", paths[1], iconset.path]
try tool.run()
tool.waitUntilExit()
exit(tool.terminationStatus)
