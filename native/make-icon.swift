import AppKit

// The app's document-and-comment icon is drawn with native vector paths.
// Usage: swift native/make-icon.swift /absolute/path/AppIcon.iconset
guard CommandLine.arguments.count == 2 else {
    fputs("Usage: make-icon.swift OUTPUT.iconset\n", stderr)
    exit(1)
}

let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

func rgb(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, alpha: CGFloat = 1) -> NSColor {
    NSColor(calibratedRed: red / 255, green: green / 255, blue: blue / 255, alpha: alpha)
}

func rounded(_ rect: NSRect, radius: CGFloat, color: NSColor) {
    color.setFill()
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
}

func drawIcon(pixelSize: Int) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelSize, pixelsHigh: pixelSize,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    context.cgContext.scaleBy(x: CGFloat(pixelSize) / 1024, y: CGFloat(pixelSize) / 1024)

    let tile = NSBezierPath(roundedRect: NSRect(x: 90, y: 90, width: 844, height: 844), xRadius: 198, yRadius: 198)
    NSGraphicsContext.saveGraphicsState()
    let tileShadow = NSShadow()
    tileShadow.shadowColor = rgb(7, 20, 32, alpha: 0.24)
    tileShadow.shadowBlurRadius = 26
    tileShadow.shadowOffset = NSSize(width: 0, height: -14)
    tileShadow.set()
    rgb(30, 52, 74).setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: rgb(49, 81, 108), ending: rgb(18, 38, 61))!.draw(in: tile, angle: -70)

    NSGraphicsContext.saveGraphicsState()
    let paperShadow = NSShadow()
    paperShadow.shadowColor = rgb(6, 20, 35, alpha: 0.25)
    paperShadow.shadowBlurRadius = 24
    paperShadow.shadowOffset = NSSize(width: 0, height: -12)
    paperShadow.set()
    rounded(NSRect(x: 262, y: 224, width: 460, height: 592), radius: 38, color: rgb(248, 251, 253))
    NSGraphicsContext.restoreGraphicsState()

    rounded(NSRect(x: 330, y: 694, width: 217, height: 28), radius: 14, color: rgb(44, 70, 93))
    rounded(NSRect(x: 330, y: 616, width: 324, height: 18), radius: 9, color: rgb(154, 174, 188))
    rounded(NSRect(x: 330, y: 563, width: 284, height: 18), radius: 9, color: rgb(154, 174, 188))
    rounded(NSRect(x: 316, y: 479, width: 345, height: 53), radius: 10, color: rgb(223, 241, 234))
    rounded(NSRect(x: 330, y: 497, width: 294, height: 17), radius: 8, color: rgb(71, 129, 110))
    rounded(NSRect(x: 330, y: 432, width: 215, height: 18), radius: 9, color: rgb(154, 174, 188))
    rounded(NSRect(x: 330, y: 379, width: 254, height: 18), radius: 9, color: rgb(154, 174, 188))

    // A compact comment bubble, with a tail aligned to the highlighted line.
    NSGraphicsContext.saveGraphicsState()
    let bubbleShadow = NSShadow()
    bubbleShadow.shadowColor = rgb(8, 27, 34, alpha: 0.25)
    bubbleShadow.shadowBlurRadius = 16
    bubbleShadow.shadowOffset = NSSize(width: 0, height: -8)
    bubbleShadow.set()
    let bubble = NSBezierPath(roundedRect: NSRect(x: 561, y: 204, width: 259, height: 203), xRadius: 44, yRadius: 44)
    let tail = NSBezierPath()
    tail.move(to: NSPoint(x: 609, y: 226))
    tail.line(to: NSPoint(x: 587, y: 165))
    tail.line(to: NSPoint(x: 669, y: 221))
    tail.close()
    bubble.append(tail)
    rgb(88, 183, 154).setFill()
    bubble.fill()
    NSGraphicsContext.restoreGraphicsState()
    rounded(NSRect(x: 610, y: 327, width: 160, height: 16), radius: 8, color: rgb(244, 255, 250))
    rounded(NSRect(x: 610, y: 279, width: 112, height: 16), radius: 8, color: rgb(244, 255, 250))

    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}

for pointSize in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        let name = "icon_\(pointSize)x\(pointSize)\(suffix).png"
        try drawIcon(pixelSize: pointSize * scale).write(to: output.appendingPathComponent(name))
    }
}
