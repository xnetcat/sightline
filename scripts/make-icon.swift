// Renders Resources/AppIcon.icns: the calibration reticle on an ink plate.
// Usage: swift scripts/make-icon.swift
import AppKit

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let s = CGFloat(px) / 1024
    ctx.scaleBy(x: s, y: s)

    // macOS icon plate: 824 pt rounded square centred in 1024.
    let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
    let path = CGPath(roundedRect: plate, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: NSColor.black.withAlphaComponent(0.45).cgColor)
    ctx.addPath(path); ctx.setFillColor(NSColor(srgbRed: 0.03, green: 0.035, blue: 0.045, alpha: 1).cgColor); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    let colors = [NSColor(srgbRed: 0.10, green: 0.115, blue: 0.14, alpha: 1).cgColor,
                  NSColor(srgbRed: 0.025, green: 0.03, blue: 0.04, alpha: 1).cgColor] as CFArray
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
    ctx.drawRadialGradient(grad, startCenter: CGPoint(x: 512, y: 600), startRadius: 0, endCenter: CGPoint(x: 512, y: 512), endRadius: 620, options: [])
    ctx.restoreGState()
    ctx.addPath(path); ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.10).cgColor); ctx.setLineWidth(3); ctx.strokePath()

    let c = CGPoint(x: 512, y: 512)
    let gold = NSColor(srgbRed: 0xF0 / 255.0, green: 0xB9 / 255.0, blue: 0x55 / 255.0, alpha: 1).cgColor
    // Outer hairline ring.
    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.22).cgColor); ctx.setLineWidth(6)
    ctx.strokeEllipse(in: CGRect(x: c.x - 290, y: c.y - 290, width: 580, height: 580))
    // Progress ring track and the gold arc (three quarters of a turn, starting at 12 o'clock).
    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.10).cgColor); ctx.setLineWidth(34)
    ctx.strokeEllipse(in: CGRect(x: c.x - 205, y: c.y - 205, width: 410, height: 410))
    ctx.setStrokeColor(gold); ctx.setLineCap(.round)
    ctx.addArc(center: c, radius: 205, startAngle: .pi / 2, endAngle: .pi / 2 - 1.5 * .pi, clockwise: true)
    ctx.strokePath()
    // Reticle ticks.
    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.55).cgColor); ctx.setLineWidth(10); ctx.setLineCap(.butt)
    for k in 0..<4 {
        let a = CGFloat(k) * .pi / 2
        ctx.move(to: CGPoint(x: c.x + cos(a) * 92, y: c.y + sin(a) * 92))
        ctx.addLine(to: CGPoint(x: c.x + cos(a) * 150, y: c.y + sin(a) * 150))
    }
    ctx.strokePath()
    // Centre point.
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fillEllipse(in: CGRect(x: c.x - 36, y: c.y - 36, width: 72, height: 72))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let iconset = fm.temporaryDirectory.appendingPathComponent("Sightline.iconset")
try? fm.removeItem(at: iconset)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                   ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try render(px).write(to: iconset.appendingPathComponent("icon_\(name).png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", "Resources/AppIcon.icns"]
try p.run(); p.waitUntilExit()
try render(512).write(to: URL(fileURLWithPath: "Resources/icon-preview.png"))
print(p.terminationStatus == 0 ? "wrote Resources/AppIcon.icns" : "iconutil failed")
