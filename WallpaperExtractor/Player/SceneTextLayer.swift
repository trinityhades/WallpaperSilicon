import Accelerate
import CoreText
import Foundation
import SwiftUI

/// A font shipped with a wallpaper, kept by reference: two wallpapers may ship different
/// files with the same PostScript name, so names alone are ambiguous.
struct SceneTextFont {
    let identifier: String
    let graphicsFont: CGFont?
    let systemName: String?

    static let fallback = SceneTextFont(identifier: "system", graphicsFont: nil, systemName: nil)

    /// `systemfont_arial` and similar name an installed font instead of a file.
    static func system(path: String) -> SceneTextFont? {
        let prefix = "systemfont_"
        guard path.lowercased().hasPrefix(prefix) else { return nil }
        let name = path.dropFirst(prefix.count).replacingOccurrences(of: "_", with: " ").capitalized
        return SceneTextFont(identifier: path, graphicsFont: nil, systemName: name)
    }

    func font(pixelSize: CGFloat) -> CTFont {
        if let graphicsFont { return CTFontCreateWithGraphicsFont(graphicsFont, pixelSize, nil, nil) }
        return CTFontCreateWithName((systemName ?? "Arial") as CFString, pixelSize, nil)
    }
}

/// Text measured the way Wallpaper Engine measures it: points at 300 DPI, lines spaced by
/// ascent + descent + leading, wrapped at `maxwidth` and cut at `maxrows`.
struct SceneTextLayout {
    static let pixelsPerPoint = 300.0 / 72.0

    let lines: [(line: CTLine, width: CGFloat)]
    let size: CGSize
    let ascent: CGFloat
    let lineHeight: CGFloat
    let pixelSize: CGFloat

    init(_ string: String, font: SceneTextFont, pointSize: Double, maximumWidth: Double?, maximumRows: Int?) {
        pixelSize = max(1, CGFloat(pointSize * Self.pixelsPerPoint))
        let ctFont = font.font(pixelSize: pixelSize)
        ascent = CTFontGetAscent(ctFont)
        lineHeight = ascent + CTFontGetDescent(ctFont) + CTFontGetLeading(ctFont)
        // Scripts hide a text by returning a NUL character.
        let visible = string.replacingOccurrences(of: "\0", with: "").replacingOccurrences(of: "\r\n", with: "\n")
        var lines: [(CTLine, CGFloat)] = []
        if !visible.isEmpty {
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): ctFont,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            ]
            for paragraph in visible.components(separatedBy: "\n") {
                let text = NSAttributedString(string: paragraph, attributes: attributes)
                func append(_ line: CTLine) {
                    let width = CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
                    lines.append((line, max(0, CGFloat(width))))
                }
                guard let maximumWidth, maximumWidth > 0, text.length > 0 else {
                    append(CTLineCreateWithAttributedString(text)); continue
                }
                let typesetter = CTTypesetterCreateWithAttributedString(text)
                var start = 0
                while start < text.length {
                    let count = max(1, CTTypesetterSuggestLineBreak(typesetter, start, maximumWidth))
                    append(CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count)))
                    start += count
                }
            }
            if let maximumRows, maximumRows > 0 { lines = Array(lines.prefix(maximumRows)) }
        }
        self.lines = lines
        size = CGSize(width: lines.map(\.1).max() ?? 0, height: lineHeight * CGFloat(lines.count))
    }

    /// Straight-alpha BGRA pixels. Empty pixels keep the text color so filtering adds no dark edge.
    func rasterize(color: SIMD3<Double>, padding: CGFloat, scale: CGFloat, alignment: String?)
        -> (pixels: [UInt8], width: Int, height: Int)? {
        let width = Int(((size.width + padding * 2) * scale).rounded(.up))
        let height = Int(((size.height + padding * 2) * scale).rounded(.up))
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info) else { return false }
            context.scaleBy(x: scale, y: scale)
            context.setFillColor(red: color.x, green: color.y, blue: color.z, alpha: 1)
            // Glyph smoothing for LCD order would tint the edges once the layer is moved or scaled.
            context.setShouldSmoothFonts(false)
            for (index, entry) in lines.enumerated() {
                let slack = size.width - entry.width
                let x = padding + (alignment == "left" ? 0 : alignment == "right" ? slack : slack / 2)
                let top = padding + CGFloat(index) * lineHeight
                context.textPosition = CGPoint(x: x, y: size.height + padding * 2 - top - ascent)
                CTLineDraw(entry.line, context)
            }
            var buffer = vImage_Buffer(data: bytes.baseAddress, height: vImagePixelCount(height),
                width: vImagePixelCount(width), rowBytes: width * 4)
            // Alpha is the last byte here, as in RGBA; the order of the colors does not matter.
            vImageUnpremultiplyData_RGBA8888(&buffer, &buffer, vImage_Flags(kvImageNoFlags))
            func byte(_ value: Double) -> UInt32 { UInt32((max(0, min(1, value)) * 255).rounded()) }
            let empty = byte(color.x) << 16 | byte(color.y) << 8 | byte(color.z)
            let words = bytes.bindMemory(to: UInt32.self)
            for index in words.indices where words[index] == 0 { words[index] = empty }
            return true
        }
        return drawn ? (pixels, width, height) : nil
    }
}

/// An authored text object. Each value may be a literal, a user property or a script.
struct SceneTextContent {
    var value: String
    var objectID: Int? = nil
    var textSource: SceneJSONValue? = nil
    var font = SceneTextFont.fallback
    var pointSize: Double
    var pointSizeSource: SceneJSONValue? = nil
    var color = SIMD3<Double>(1, 1, 1)
    var colorSource: SceneJSONValue? = nil
    var brightness = 1.0
    var horizontalAlignment: String? = nil
    var verticalAlignment: String? = nil
    var padding = 0.0
    var maximumWidth: Double? = nil
    var maximumRows: Int? = nil
    /// Effects see the padded box as their texture, so its size has to be the authored one.
    var hasEffects = false

    @MainActor private static var layouts: [String: SceneTextLayout] = [:]

    @MainActor func displayString(settings: SceneRenderDebugSettings?) -> String {
        if let runtime = settings?.scriptRuntime {
            if case .text(let text)? = runtime.layerValue(objectID, "text") { return text }
            if let user = textSource?.objectValue?["user"]?.flexibleString, textSource?.objectValue?["script"] == nil,
                let text = runtime.propertyValue(named: user)?.textValue { return text }
        }
        return value
    }

    @MainActor func displayColor(at time: TimeInterval, settings: SceneRenderDebugSettings?) -> SIMD3<Double> {
        let scripted = settings?.scriptRuntime?.layerValue(objectID, "color")?.vectorValue
        guard var values = scripted ?? colorSource?.sampledVector(at: time, settings: settings), values.count >= 3
        else { return color }
        if values.prefix(3).contains(where: { $0 > 1 }) { values = values.map { $0 / 255 } }
        return SIMD3(values[0], values[1], values[2]) * brightness
    }

    @MainActor func layout(at time: TimeInterval, settings: SceneRenderDebugSettings?) -> SceneTextLayout {
        let points = (settings?.scriptRuntime?.layerValue(objectID, "pointsize")?.doubleValue
            ?? pointSizeSource?.sampledDouble(at: time, settings: settings) ?? pointSize) * (settings?.textScale ?? 1)
        let string = displayString(settings: settings)
        let key = "\(font.identifier)|\(points)|\(maximumWidth ?? 0)|\(maximumRows ?? 0)|\(string)"
        if let cached = Self.layouts[key] { return cached }
        if Self.layouts.count > 256 { Self.layouts.removeAll() }
        let layout = SceneTextLayout(string, font: font, pointSize: points,
            maximumWidth: maximumWidth, maximumRows: maximumRows)
        Self.layouts[key] = layout
        return layout
    }

    /// Glyphs can reach past their line box, so text without effects still gets a margin.
    @MainActor func margin(for layout: SceneTextLayout) -> CGFloat {
        hasEffects ? max(1, CGFloat(padding)) : max(CGFloat(padding), (layout.pixelSize * 0.25).rounded(.up))
    }

    /// The side of the text box that sits on the origin, e.g. "topleft"; empty when centered.
    var originEdges: String {
        let vertical: String = ["top", "bottom"].first { $0 == (verticalAlignment ?? "") } ?? ""
        let horizontal: String = ["left", "right"].first { $0 == (horizontalAlignment ?? "") } ?? ""
        return vertical + horizontal
    }

    @MainActor func image(at time: TimeInterval, settings: SceneRenderDebugSettings?, scale: CGFloat) -> NSImage? {
        let layout = layout(at: time, settings: settings)
        guard let bitmap = layout.rasterize(color: displayColor(at: time, settings: settings),
            padding: margin(for: layout), scale: scale, alignment: horizontalAlignment),
            let provider = CGDataProvider(data: Data(bitmap.pixels) as CFData),
            let image = CGImage(width: bitmap.width, height: bitmap.height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: bitmap.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.first.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        return NSImage(cgImage: image, size: CGSize(width: bitmap.width, height: bitmap.height))
    }
}
