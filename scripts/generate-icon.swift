#!/usr/bin/env swift

import AppKit
import Foundation

let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
let rootURL = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let resourcesURL = rootURL.appendingPathComponent("Resources", isDirectory: true)
let iconsetURL = FileManager.default.temporaryDirectory
    .appendingPathComponent("MySoundAppIcon-\(UUID().uuidString).iconset", isDirectory: true)
let outputIcnsURL = resourcesURL.appendingPathComponent("AppIcon.icns")

func renderIcon(pixelSize: Int) -> Data {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fatalError("Failed to allocate NSBitmapImageRep for size \(pixelSize)")
    }
    rep.size = NSSize(width: pixelSize, height: pixelSize)

    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
        fatalError("Failed to create NSGraphicsContext")
    }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    let cg = nsCtx.cgContext
    let s = CGFloat(pixelSize) / 1024.0
    cg.scaleBy(x: s, y: s)

    // Squircle geometry following standard macOS icon grid.
    let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let cornerRadius: CGFloat = 186
    let squircle = CGPath(
        roundedRect: tileRect,
        cornerWidth: cornerRadius,
        cornerHeight: cornerRadius,
        transform: nil
    )

    // Soft outer ambient shadow.
    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -14),
        blur: 32,
        color: NSColor(calibratedWhite: 0, alpha: 0.48).cgColor
    )
    cg.addPath(squircle)
    cg.setFillColor(NSColor(calibratedRed: 0.05, green: 0.08, blue: 0.14, alpha: 1.0).cgColor)
    cg.fillPath()
    cg.restoreGState()

    // Clip to squircle interior for multi-layer Liquid Glass finish.
    cg.saveGState()
    cg.addPath(squircle)
    cg.clip()

    let colorSpace = CGColorSpaceCreateDeviceRGB()

    // Base dark obsidian-indigo gradient.
    let baseColors = [
        NSColor(calibratedRed: 0.09, green: 0.14, blue: 0.24, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.04, green: 0.06, blue: 0.11, alpha: 1.0).cgColor
    ] as CFArray
    if let baseGrad = CGGradient(colorsSpace: colorSpace, colors: baseColors, locations: [0.0, 1.0]) {
        cg.drawLinearGradient(
            baseGrad,
            start: CGPoint(x: 512, y: 924),
            end: CGPoint(x: 512, y: 100),
            options: []
        )
    }

    // Cyan-aqua top-left radial glow.
    let cyanGlowColors = [
        NSColor(calibratedRed: 0.08, green: 0.78, blue: 0.94, alpha: 0.34).cgColor,
        NSColor(calibratedRed: 0.08, green: 0.78, blue: 0.94, alpha: 0.0).cgColor
    ] as CFArray
    if let cyanGrad = CGGradient(colorsSpace: colorSpace, colors: cyanGlowColors, locations: [0.0, 1.0]) {
        cg.drawRadialGradient(
            cyanGrad,
            startCenter: CGPoint(x: 340, y: 780),
            startRadius: 10,
            endCenter: CGPoint(x: 340, y: 780),
            endRadius: 560,
            options: []
        )
    }

    // Cobalt-blue bottom-right aura.
    let blueGlowColors = [
        NSColor(calibratedRed: 0.25, green: 0.50, blue: 0.98, alpha: 0.28).cgColor,
        NSColor(calibratedRed: 0.25, green: 0.50, blue: 0.98, alpha: 0.0).cgColor
    ] as CFArray
    if let blueGrad = CGGradient(colorsSpace: colorSpace, colors: blueGlowColors, locations: [0.0, 1.0]) {
        cg.drawRadialGradient(
            blueGrad,
            startCenter: CGPoint(x: 720, y: 260),
            startRadius: 10,
            endCenter: CGPoint(x: 720, y: 260),
            endRadius: 480,
            options: []
        )
    }

    // Translucent top specular reflection sheen.
    let sheenRect = CGRect(x: 110, y: 530, width: 804, height: 390)
    let sheenPath = CGPath(roundedRect: sheenRect, cornerWidth: 180, cornerHeight: 180, transform: nil)
    cg.saveGState()
    cg.addPath(sheenPath)
    cg.clip()
    let sheenColors = [
        NSColor(calibratedWhite: 1.0, alpha: 0.20).cgColor,
        NSColor(calibratedWhite: 1.0, alpha: 0.02).cgColor,
        NSColor(calibratedWhite: 1.0, alpha: 0.0).cgColor
    ] as CFArray
    if let sheenGrad = CGGradient(colorsSpace: colorSpace, colors: sheenColors, locations: [0.0, 0.55, 1.0]) {
        cg.drawLinearGradient(
            sheenGrad,
            start: CGPoint(x: 512, y: 920),
            end: CGPoint(x: 512, y: 540),
            options: []
        )
    }
    cg.restoreGState()

    // Central dark-glass floating stage behind the equalizer bars.
    let innerStage = CGRect(x: 204, y: 204, width: 616, height: 616)
    let innerStagePath = CGPath(roundedRect: innerStage, cornerWidth: 142, cornerHeight: 142, transform: nil)
    cg.saveGState()
    cg.addPath(innerStagePath)
    cg.setFillColor(NSColor(calibratedRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.055).cgColor)
    cg.fillPath()
    cg.addPath(innerStagePath)
    cg.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.14).cgColor)
    cg.setLineWidth(2.5)
    cg.strokePath()
    cg.restoreGState()

    // 5 Luminous Equalizer / Mixer bars with cyan->mint->white Liquid Glass shimmer.
    let barConfigs: [(xOffset: CGFloat, height: CGFloat, knobY: CGFloat?)] = [
        (-168, 220, nil),
        (-84, 340, nil),
        (0, 420, 566),
        (84, 300, nil),
        (168, 188, nil)
    ]
    let barWidth: CGFloat = 48

    for bar in barConfigs {
        let bx = 512 + bar.xOffset - (barWidth / 2)
        let by = 512 - (bar.height / 2)
        let rect = CGRect(x: bx, y: by, width: barWidth, height: bar.height)
        let path = CGPath(roundedRect: rect, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil)

        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: 0),
            blur: 24,
            color: NSColor(calibratedRed: 0.15, green: 0.85, blue: 0.98, alpha: 0.45).cgColor
        )
        cg.addPath(path)
        cg.beginTransparencyLayer(auxiliaryInfo: nil)
        cg.addPath(path)
        cg.clip()

        let barColors = [
            NSColor(calibratedRed: 0.68, green: 0.97, blue: 1.0, alpha: 1.0).cgColor,
            NSColor(calibratedRed: 0.16, green: 0.79, blue: 0.95, alpha: 1.0).cgColor,
            NSColor(calibratedRed: 0.20, green: 0.48, blue: 0.96, alpha: 1.0).cgColor
        ] as CFArray
        if let barGrad = CGGradient(colorsSpace: colorSpace, colors: barColors, locations: [0.0, 0.55, 1.0]) {
            cg.drawLinearGradient(
                barGrad,
                start: CGPoint(x: bx, y: by + bar.height),
                end: CGPoint(x: bx, y: by),
                options: []
            )
        }
        cg.endTransparencyLayer()
        cg.restoreGState()

        // Interactive glass fader thumb on center bar.
        if let knobY = bar.knobY {
            let knobRadius: CGFloat = 40
            let knobRect = CGRect(
                x: 512 - knobRadius,
                y: knobY - knobRadius,
                width: knobRadius * 2,
                height: knobRadius * 2
            )
            cg.saveGState()
            cg.setShadow(
                offset: CGSize(width: 0, height: -6),
                blur: 16,
                color: NSColor(calibratedWhite: 0, alpha: 0.45).cgColor
            )
            cg.setFillColor(NSColor.white.cgColor)
            cg.fillEllipse(in: knobRect)
            cg.restoreGState()

            let innerDot = knobRect.insetBy(dx: 22, dy: 22)
            cg.setFillColor(NSColor(calibratedRed: 0.12, green: 0.72, blue: 0.95, alpha: 1.0).cgColor)
            cg.fillEllipse(in: innerDot)
        }
    }

    cg.restoreGState()

    // Crisp outer glass rim highlight.
    cg.saveGState()
    cg.addPath(squircle)
    cg.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.30).cgColor)
    cg.setLineWidth(4)
    cg.strokePath()
    cg.restoreGState()

    NSGraphicsContext.restoreGraphicsState()

    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG for size \(pixelSize)")
    }
    return pngData
}

try? FileManager.default.removeItem(at: iconsetURL)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

let specs: [(filename: String, pixels: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for spec in specs {
    let data = renderIcon(pixelSize: spec.pixels)
    let dest = iconsetURL.appendingPathComponent(spec.filename)
    try data.write(to: dest)
}

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconsetURL.path, "-o", outputIcnsURL.path]
try process.run()
process.waitUntilExit()

try? FileManager.default.removeItem(at: iconsetURL)

guard process.terminationStatus == 0 else {
    fatalError("iconutil failed with status \(process.terminationStatus)")
}

print("Generated icon: \(outputIcnsURL.path)")
