import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output-iconset-dir>\n", stderr)
    exit(1)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

func renderIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: s, height: s)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    // macOS squircle tile
    let pad = s * 0.08
    let tileRect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let tilePath = CGPath(roundedRect: tileRect, cornerWidth: s * 0.20, cornerHeight: s * 0.20, transform: nil)
    ctx.setFillColor(CGColor(srgbRed: 0.07, green: 0.07, blue: 0.08, alpha: 1.0))
    ctx.addPath(tilePath)
    ctx.fillPath()

    // Subtle hairline border
    ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
    ctx.setLineWidth(max(1.0, s * 0.008))
    ctx.addPath(tilePath)
    ctx.strokePath()

    // Minimalist TV frame
    let strokeW = max(1.5, s * 0.045)
    let tvW = s * 0.56
    let tvH = s * 0.38
    let tvRect = CGRect(x: (s - tvW) / 2, y: s * 0.34, width: tvW, height: tvH)
    let tvPath = CGPath(roundedRect: tvRect, cornerWidth: s * 0.045, cornerHeight: s * 0.045, transform: nil)

    ctx.setStrokeColor(CGColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1.0))
    ctx.setLineWidth(strokeW)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.addPath(tvPath)
    ctx.strokePath()

    // TV stand base
    let standY = s * 0.255
    ctx.move(to: CGPoint(x: s * 0.38, y: standY))
    ctx.addLine(to: CGPoint(x: s * 0.62, y: standY))
    ctx.strokePath()

    // Cast signal arcs in bottom-left inside the screen
    let origin = CGPoint(x: tvRect.minX + s * 0.07, y: tvRect.minY + s * 0.07)
    let dotR = max(1.0, s * 0.025)
    ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1.0))
    ctx.fillEllipse(in: CGRect(x: origin.x - dotR, y: origin.y - dotR, width: dotR * 2, height: dotR * 2))

    ctx.setLineWidth(max(1.2, s * 0.032))
    for mult in [0.095, 0.165] as [CGFloat] {
        ctx.addArc(center: origin, radius: s * mult, startAngle: 0, endAngle: .pi / 2, clockwise: false)
        ctx.strokePath()
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let specs: [(String, Int)] = [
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

for (filename, px) in specs {
    let data = renderIcon(size: px)
    try data.write(to: iconsetURL.appendingPathComponent(filename))
}
