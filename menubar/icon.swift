// Draws the app icon, the menu bar glyph on a dark tile, and writes it as an .icns file.
//   swift menubar/icon.swift menubar/AppIcon.icns
import AppKit

func colour(_ hex: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

func bar(_ y: CGFloat, _ height: CGFloat, _ hex: UInt32, width: CGFloat = 560) {
    colour(hex).setFill()
    let radius = min(56, height / 2)
    NSBezierPath(roundedRect: NSRect(x: 232, y: y, width: width, height: height),
                 xRadius: radius, yRadius: radius).fill()
}

/// On a 1024 point square, following Apple's icon grid.
func draw() {
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824),
                            xRadius: 185, yRadius: 185)
    NSGradient(starting: colour(0x1f2126), ending: colour(0x363a44))!.draw(in: tile, angle: 90)
    bar(532, 180, 0x4f5460)  // the running job,
    bar(532, 180, 0x4c9dff, width: 370)  // part done
    bar(412, 64, 0xf1f2f5)  // and two waiting
    bar(312, 64, 0x8b919e)
}

guard CommandLine.arguments.count == 2 else {
    fputs("usage: swift menubar/icon.swift <file.icns>\n", stderr)
    exit(2)
}
let folder = FileManager.default.temporaryDirectory.appendingPathComponent("macq-\(getpid()).iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let image = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        let fit = NSAffineTransform()
        fit.scale(by: CGFloat(pixels) / 1024)
        fit.concat()
        draw()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try image.representation(using: .png, properties: [:])!
            .write(to: folder.appendingPathComponent(name))
    }
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", folder.path, "-o", CommandLine.arguments[1]]
try iconutil.run()
iconutil.waitUntilExit()
try FileManager.default.removeItem(at: folder)
exit(iconutil.terminationStatus)
