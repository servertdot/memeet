#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation
import SwiftUI

let scriptURL = URL(fileURLWithPath: #filePath)
let rootURL = scriptURL.deletingLastPathComponent().deletingLastPathComponent()

let inputPath = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : rootURL.appendingPathComponent("Resources/AppIcon-source.png").path

let outputIcnsURL = rootURL.appendingPathComponent("Sources/MeMeet/Resources/AppIcon.icns")
let outputDocsPngURL = rootURL.appendingPathComponent("docs/app-icon.png")

guard let sourceImage = NSImage(contentsOfFile: inputPath),
      let sourceCG = sourceImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("Error: could not load source image at \(inputPath)\n", stderr)
    exit(1)
}

func makeCGContext(size: Int) -> CGContext {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fatalError("Failed to create CGContext of size \(size)")
    }
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    return ctx
}

func renderMasterIcon(from source: CGImage) -> CGImage {
    let canvasSize = 1024
    let ctx = makeCGContext(size: canvasSize)

    // Apple macOS HIG icon geometry: 824x824 continuous squircle centered in 1024x1024 canvas
    let iconSize: CGFloat = 824
    let inset: CGFloat = (CGFloat(canvasSize) - iconSize) / 2.0
    let iconRect = CGRect(x: inset, y: inset, width: iconSize, height: iconSize)
    let cornerRadius = iconSize * 0.2237
    let squirclePath = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .path(in: iconRect)
        .cgPath

    // 1. Soft macOS Dock drop shadow beneath the squircle
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -14),
        blur: 24,
        color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42)
    )
    ctx.addPath(squirclePath)
    ctx.setFillColor(CGColor(srgbRed: 0.04, green: 0.05, blue: 0.07, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clipped full-bleed icon artwork inside the continuous squircle
    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.clip()
    ctx.draw(source, in: iconRect)

    // Subtle top ambient glass highlight sheen
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let sheenColors = [
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.11),
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.02),
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.0)
    ] as CFArray
    if let sheenGradient = CGGradient(colorsSpace: colorSpace, colors: sheenColors, locations: [0.0, 0.22, 0.45]) {
        ctx.drawLinearGradient(
            sheenGradient,
            start: CGPoint(x: iconRect.midX, y: iconRect.maxY),
            end: CGPoint(x: iconRect.midX, y: iconRect.minY),
            options: []
        )
    }

    // Crisp inner glass rim (top highlight -> subtle side -> dark bottom edge)
    let rimInsetRect = iconRect.insetBy(dx: 1.5, dy: 1.5)
    let rimPath = RoundedRectangle(cornerRadius: cornerRadius - 1.5, style: .continuous)
        .path(in: rimInsetRect)
        .cgPath
    ctx.saveGState()
    ctx.addPath(rimPath)
    ctx.setLineWidth(3.0)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let rimColors = [
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.34),
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12),
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.06),
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14)
    ] as CFArray
    if let rimGradient = CGGradient(colorsSpace: colorSpace, colors: rimColors, locations: [0.0, 0.25, 0.78, 1.0]) {
        ctx.drawLinearGradient(
            rimGradient,
            start: CGPoint(x: iconRect.midX, y: iconRect.maxY),
            end: CGPoint(x: iconRect.midX, y: iconRect.minY),
            options: []
        )
    }
    ctx.restoreGState()
    ctx.restoreGState()

    // 3. Hairline outer edge definition for crisp separation in dark Dock
    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10))
    ctx.setLineWidth(1.0)
    ctx.strokePath()
    ctx.restoreGState()

    guard let result = ctx.makeImage() else {
        fatalError("Failed to create master CGImage")
    }
    return result
}

func writePNG(_ image: CGImage, size: Int, to url: URL) throws {
    let ctx = makeCGContext(size: size)
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
    guard let scaled = ctx.makeImage() else {
        fatalError("Failed to scale image to \(size)")
    }
    let rep = NSBitmapImageRep(cgImage: scaled)
    rep.size = NSSize(width: size, height: size)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG for \(url.path)")
    }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
}

let master = renderMasterIcon(from: sourceCG)

// Build temporary .iconset directory with all Apple required icon slots
let tempDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("memeet-icon-\(UUID().uuidString)")
let iconsetDir = tempDir.appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tempDir) }

let iconSlots: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (filename, px) in iconSlots {
    try writePNG(master, size: px, to: iconsetDir.appendingPathComponent(filename))
}

// Compile AppIcon.icns via iconutil
try FileManager.default.createDirectory(at: outputIcnsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetDir.path, "-o", outputIcnsURL.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
    fputs("Error: iconutil exited with status \(proc.terminationStatus)\n", stderr)
    exit(proc.terminationStatus)
}

// Write 512x512 transparent squircle PNG for README / docs
try writePNG(master, size: 512, to: outputDocsPngURL)

print("Generated \(outputIcnsURL.path)")
print("Generated \(outputDocsPngURL.path)")
