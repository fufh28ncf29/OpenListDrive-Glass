#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: generate_icon.swift <output.icns>\n", stderr)
    exit(1)
}
let outURL = URL(fileURLWithPath: args[1])

// Standard Apple ICNS PNG-backed icon types
let icnsEntries: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("icp6", 64),
    ("ic07", 128),
    ("ic08", 256),
    ("ic09", 512),
    ("ic10", 1024),
    ("ic11", 32),
    ("ic12", 64),
    ("ic13", 256),
    ("ic14", 512)
]

func renderPNG(size: Int) -> Data? {
    let s = CGFloat(size)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()

    let colors = [
        CGColor(red: 0.09, green: 0.48, blue: 0.98, alpha: 1.0),
        CGColor(red: 0.04, green: 0.22, blue: 0.66, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: rect.midX, y: rect.maxY), end: CGPoint(x: rect.midX, y: rect.minY), options: [])
    }

    let sheenRect = CGRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height * 0.5)
    let sheenColors = [
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.24),
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.0)
    ] as CFArray
    if let sheenGrad = CGGradient(colorsSpace: colorSpace, colors: sheenColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(sheenGrad, start: CGPoint(x: sheenRect.midX, y: sheenRect.maxY), end: CGPoint(x: sheenRect.midX, y: sheenRect.minY), options: [])
    }
    ctx.restoreGState()

    ctx.addPath(path)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.30))
    ctx.setLineWidth(max(1.0, s * 0.012))
    ctx.strokePath()

    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
    let cloudY = s * 0.38
    let cloudH = s * 0.24
    let cloudW = s * 0.56
    let baseRect = CGRect(x: (s - cloudW) / 2, y: cloudY, width: cloudW, height: cloudH * 0.62)
    ctx.addPath(CGPath(roundedRect: baseRect, cornerWidth: baseRect.height / 2, cornerHeight: baseRect.height / 2, transform: nil))
    ctx.fillPath()

    ctx.fillEllipse(in: CGRect(x: s * 0.25, y: cloudY + s * 0.05, width: s * 0.24, height: s * 0.24))
    ctx.fillEllipse(in: CGRect(x: s * 0.41, y: cloudY + s * 0.09, width: s * 0.31, height: s * 0.31))
    ctx.fillEllipse(in: CGRect(x: s * 0.56, y: cloudY + s * 0.04, width: s * 0.20, height: s * 0.20))

    let barY = s * 0.24
    let barW = s * 0.44
    let barH = s * 0.065
    let barRect = CGRect(x: (s - barW) / 2, y: barY, width: barW, height: barH)
    ctx.setFillColor(CGColor(red: 0.72, green: 0.90, blue: 1.0, alpha: 0.94))
    ctx.addPath(CGPath(roundedRect: barRect, cornerWidth: barH / 2, cornerHeight: barH / 2, transform: nil))
    ctx.fillPath()

    guard let image = ctx.makeImage() else { return nil }
    let mutableData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return mutableData as Data
}

var body = Data()
var cache: [Int: Data] = [:]
for (fourCC, px) in icnsEntries {
    let png = cache[px] ?? renderPNG(size: px)!
    cache[px] = png
    let chunkLength = UInt32(8 + png.count).bigEndian
    body.append(Data(fourCC.utf8))
    withUnsafeBytes(of: chunkLength) { body.append(contentsOf: $0) }
    body.append(png)
}

var icns = Data("icns".utf8)
let totalLength = UInt32(8 + body.count).bigEndian
withUnsafeBytes(of: totalLength) { icns.append(contentsOf: $0) }
icns.append(body)

try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try icns.write(to: outURL)
print("Generated valid ICNS (\(icns.count) bytes) at \(outURL.path)")
