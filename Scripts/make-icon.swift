// Draws Device Manager's app icon (an original design: a phone outline over a wave) and writes an .icns.
import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns")
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("DeviceManager-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func draw(size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = size / 1024
    let tile = NSBezierPath(roundedRect: NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s),
                            xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(colors: [NSColor(red: 0.05, green: 0.42, blue: 0.55, alpha: 1),
                        NSColor(red: 0.02, green: 0.18, blue: 0.32, alpha: 1)])!.draw(in: tile, angle: -90)
    // Phone
    let phone = NSBezierPath(roundedRect: NSRect(x: 372 * s, y: 300 * s, width: 280 * s, height: 500 * s),
                             xRadius: 52 * s, yRadius: 52 * s)
    NSColor.white.withAlphaComponent(0.95).setFill()
    phone.fill()
    let screen = NSBezierPath(roundedRect: NSRect(x: 394 * s, y: 330 * s, width: 236 * s, height: 440 * s),
                              xRadius: 34 * s, yRadius: 34 * s)
    NSGradient(colors: [NSColor(red: 0.55, green: 0.93, blue: 0.80, alpha: 1),
                        NSColor(red: 0.20, green: 0.70, blue: 0.85, alpha: 1)])!.draw(in: screen, angle: -90)
    // Waves
    for (i, alpha) in [(0, 0.9), (1, 0.55)] {
        let y = (260 - CGFloat(i) * 70) * s
        let wave = NSBezierPath()
        wave.move(to: NSPoint(x: 160 * s, y: y))
        for k in 0..<4 {
            let x0 = (160 + CGFloat(k) * 176) * s
            wave.curve(to: NSPoint(x: x0 + 176 * s, y: y), controlPoint1: NSPoint(x: x0 + 60 * s, y: y + 60 * s),
                       controlPoint2: NSPoint(x: x0 + 116 * s, y: y - 60 * s))
        }
        wave.lineWidth = 34 * s
        wave.lineCapStyle = .round
        NSColor.white.withAlphaComponent(alpha).setStroke()
        wave.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let rep = draw(size: CGFloat(base * scale))
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try rep.representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent(name))
    }
}
let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try task.run()
task.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
print(output.path)
