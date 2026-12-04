import AppKit

// 使い方: swift tools/make-icon.swift <出力.icns>
let out = CommandLine.arguments[1]
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("micicon-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.098
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let path = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
    NSGradient(starting: NSColor(red: 0.36, green: 0.42, blue: 0.98, alpha: 1),
               ending: NSColor(red: 0.45, green: 0.18, blue: 0.80, alpha: 1))!.draw(in: path, angle: -90)
    // マイクは自前の図形で描く（カプセル、受け、支柱、台座）
    NSColor.white.set()
    NSBezierPath(roundedRect: NSRect(x: s * 0.405, y: s * 0.43, width: s * 0.19, height: s * 0.32),
                 xRadius: s * 0.095, yRadius: s * 0.095).fill()
    let holder = NSBezierPath()
    holder.appendArc(withCenter: NSPoint(x: s * 0.5, y: s * 0.525), radius: s * 0.16,
                     startAngle: 180, endAngle: 360)
    holder.move(to: NSPoint(x: s * 0.5, y: s * 0.365))
    holder.line(to: NSPoint(x: s * 0.5, y: s * 0.275))
    holder.move(to: NSPoint(x: s * 0.40, y: s * 0.275))
    holder.line(to: NSPoint(x: s * 0.60, y: s * 0.275))
    holder.lineWidth = s * 0.042
    holder.lineCapStyle = .round
    holder.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try render(base).write(to: tmp.appendingPathComponent("icon_\(base)x\(base).png"))
    try render(base * 2).write(to: tmp.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", tmp.path, "-o", out]
try p.run(); p.waitUntilExit()
try? FileManager.default.removeItem(at: tmp)
