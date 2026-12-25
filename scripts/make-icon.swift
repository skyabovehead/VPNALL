// Рисует значок приложения Support/VPNALL.icns. Нужен, только если менять рисунок:
//   swift scripts/make-icon.swift
import AppKit

let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vpnall-\(getpid()).iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: folder) }

/// Щит в квадрате 1024x1024, ось y вверх.
func shield(inset d: CGFloat) -> NSBezierPath {
    let path = NSBezierPath()
    path.move(to: NSPoint(x: 512, y: 790 - d))
    path.curve(to: NSPoint(x: 736 - d, y: 706 - d * 0.8), controlPoint1: NSPoint(x: 582, y: 742 - d), controlPoint2: NSPoint(x: 660, y: 712 - d))
    path.curve(to: NSPoint(x: 512, y: 236 + d * 1.15), controlPoint1: NSPoint(x: 752 - d, y: 470), controlPoint2: NSPoint(x: 676 - d * 0.6, y: 304 + d))
    path.curve(to: NSPoint(x: 288 + d, y: 706 - d * 0.8), controlPoint1: NSPoint(x: 348 + d * 0.6, y: 304 + d), controlPoint2: NSPoint(x: 272 + d, y: 470))
    path.curve(to: NSPoint(x: 512, y: 790 - d), controlPoint1: NSPoint(x: 364, y: 712 - d), controlPoint2: NSPoint(x: 442, y: 742 - d))
    path.close()
    path.lineJoinStyle = .round
    return path
}

func draw() {
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
    NSGradient(starting: NSColor(srgbRed: 0.05, green: 0.42, blue: 0.36, alpha: 1), ending: NSColor(srgbRed: 0.25, green: 0.83, blue: 0.47, alpha: 1))!
        .draw(in: tile, angle: 90)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = .black.withAlphaComponent(0.28)
    shadow.shadowBlurRadius = 36 * NSGraphicsContext.current!.cgContext.ctm.a
    shadow.shadowOffset = NSSize(width: 0, height: -14 * NSGraphicsContext.current!.cgContext.ctm.a)
    shadow.set()
    NSColor.white.setFill()
    shield(inset: 0).fill()
    NSGraphicsContext.restoreGraphicsState()
    let check = NSBezierPath()
    check.move(to: NSPoint(x: 404, y: 520))
    check.line(to: NSPoint(x: 484, y: 436))
    check.line(to: NSPoint(x: 628, y: 606))
    check.lineWidth = 62
    check.lineCapStyle = .round
    check.lineJoinStyle = .round
    NSColor(srgbRed: 0.07, green: 0.55, blue: 0.40, alpha: 1).setStroke()
    check.stroke()
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let side = points * scale
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        NSGraphicsContext.current!.cgContext.scaleBy(x: CGFloat(side) / 1024, y: CGFloat(side) / 1024)
        draw()
        try image.representation(using: .png, properties: [:])!
            .write(to: folder.appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
    }
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", folder.path, "-o", "Support/VPNALL.icns"]
try tool.run()
tool.waitUntilExit()
print(tool.terminationStatus == 0 ? "Готово: Support/VPNALL.icns" : "iconutil: код \(tool.terminationStatus)")
