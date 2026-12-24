// Draws the installer window's background: swift Tools/dmg/background.swift <output.tiff>
import AppKit

// Taller than the window, so the licenses below it have the same background.
let size = NSSize(width: 660, height: 760)

func color(_ red: Double, _ green: Double, _ blue: Double) -> NSColor {
    NSColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: 1)
}

func text(_ string: String, y: Double, size fontSize: Double, weight: NSFont.Weight, color: NSColor) {
    let value = NSAttributedString(string: string, attributes: [
        .font: NSFont.systemFont(ofSize: fontSize, weight: weight), .foregroundColor: color])
    value.draw(at: NSPoint(x: (size.width - value.size().width) / 2, y: y - value.size().height / 2))
}

func draw() {
    NSGradient(starting: color(24, 28, 58), ending: color(64, 50, 130))?
        .draw(in: NSRect(origin: .zero, size: size), angle: -45)
    text("Drag Wallpaper Silicon to Applications", y: 714, size: 20, weight: .semibold, color: .white)

    let arrow = NSBezierPath()
    arrow.lineWidth = 5
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.move(to: NSPoint(x: 290, y: 570)); arrow.line(to: NSPoint(x: 370, y: 570))
    arrow.move(to: NSPoint(x: 354, y: 586)); arrow.line(to: NSPoint(x: 370, y: 570)); arrow.line(to: NSPoint(x: 354, y: 554))
    color(190, 195, 255).setStroke()
    arrow.stroke()

    // Finder writes names in black over a background picture, even in dark mode.
    color(196, 199, 240).setFill()
    for (x, y, width) in [(170.0, 497.0, 152.0), (490.0, 497.0, 100.0), (330.0, 57.0, 80.0)] {
        NSBezierPath(roundedRect: NSRect(x: x - width / 2, y: y - 11, width: width, height: 22),
            xRadius: 11, yRadius: 11).fill()
    }

    text("First time opening?", y: 425, size: 13, weight: .semibold, color: .white)
    text("System Settings  ›  Privacy & Security  ›  Open Anyway", y: 402, size: 13, weight: .regular,
        color: color(205, 208, 240))
}

let representations = [1, 2].map { scale -> NSBitmapImageRep in
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale,
        pixelsHigh: Int(size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = size
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    draw()
    return bitmap
}
let data = NSBitmapImageRep.representationOfImageReps(in: representations, using: .tiff,
    properties: [.compressionMethod: NSNumber(value: NSBitmapImageRep.TIFFCompression.lzw.rawValue)])!
try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
