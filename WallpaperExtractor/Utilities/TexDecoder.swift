import AppKit
import Foundation
import Compression
import Accelerate

class TexDecoder {
    struct SpriteFrame {
        let rect: CGRect
        let duration: Double
    }

    /// The TEXS section stores the untrimmed sprite rectangles after the mip payloads. Version 1
    /// writes them as integers; version 3 adds the size of one frame before them.
    /// Keep their transparent padding: it is part of particle size and alignment.
    nonisolated static func spriteFrames(from data: Data) -> [SpriteFrame]? {
        guard header(from: data) != nil,
            let (version, marker) = [3, 2, 1].lazy.compactMap({ version in
                data.range(of: Data("TEXS000\(version)\0".utf8), options: .backwards).map { (version, $0) }
            }).first
        else { return nil }
        var offset = marker.upperBound
        func integer() -> Int? {
            guard offset + 4 <= data.count else { return nil }
            let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Int32.self) }
            offset += 4
            return Int(value)
        }
        func scalar() -> Double? {
            guard offset + 4 <= data.count else { return nil }
            let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Float.self) }
            offset += 4
            return value.isFinite ? Double(value) : nil
        }
        guard let count = integer(), count > 0, count <= 4096,
            version < 3 || (integer() ?? 0) > 0 && (integer() ?? 0) > 0,
            offset + count * 32 == data.count
        else { return nil }
        func length() -> Double? { version == 1 ? integer().map(Double.init) : scalar() }
        var frames: [SpriteFrame] = []
        for _ in 0..<count {
            guard let image = integer(), image == 0,
                let duration = scalar(), let x = length(), let y = length(),
                let horizontal = length(), let horizontalY = length(),
                let verticalX = length(), let vertical = length(),
                x >= 0, y >= 0, horizontal > 0, vertical > 0,
                horizontalY == 0, verticalX == 0
            else { return nil }
            frames.append(SpriteFrame(rect: CGRect(x: x, y: y, width: horizontal, height: vertical),
                duration: max(0, duration)))
        }
        return frames
    }

    struct Options {
        nonisolated enum ChannelMode {
            case alphaMaskCompatibility
            case shaderResource
        }

        var premultiplyAlpha: Bool = true
        var colorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB()
        var channelMode: ChannelMode = .alphaMaskCompatibility

        nonisolated init(
            premultiplyAlpha: Bool = true,
            colorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB(),
            channelMode: ChannelMode = .alphaMaskCompatibility
        ) {
            self.premultiplyAlpha = premultiplyAlpha
            self.colorSpace = colorSpace
            self.channelMode = channelMode
        }
    }
    struct Header {
        let format: Int32
        let flags: UInt32
        let textureWidth: Int
        let textureHeight: Int
        let imageWidth: Int
        let imageHeight: Int

        nonisolated init(
            format: Int32,
            flags: UInt32,
            textureWidth: Int,
            textureHeight: Int,
            imageWidth: Int,
            imageHeight: Int
        ) {
            self.format = format
            self.flags = flags
            self.textureWidth = textureWidth
            self.textureHeight = textureHeight
            self.imageWidth = imageWidth
            self.imageHeight = imageHeight
        }
    }

    nonisolated static func header(from data: Data) -> Header? {
        var p = 0

        func readNString(max: Int) -> String? {
            guard p < data.count else { return nil }
            let end = (max == Int.max) ? data.count : min(data.count, p + max)
            var bytes: [UInt8] = []
            bytes.reserveCapacity(min(1024, max))
            while p < end {
                let b = data[p]
                p += 1
                if b == 0 { break }
                bytes.append(b)
            }
            return String(bytes: bytes, encoding: .utf8)
        }

        func readI32() -> Int32? {
            guard p + 4 <= data.count else { return nil }
            let v: Int32 = data.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: p, as: Int32.self)
            }
            p += 4
            return v
        }

        func readU32() -> UInt32? {
            guard p + 4 <= data.count else { return nil }
            let v: UInt32 = data.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: p, as: UInt32.self)
            }
            p += 4
            return v
        }

        guard let magic1 = readNString(max: 16), magic1 == "TEXV0005" else { return nil }
        guard let magic2 = readNString(max: 16), magic2 == "TEXI0001" else { return nil }

        guard let format = readI32(),
            let flagsI = readI32(),
            let texW = readI32(),
            let texH = readI32(),
            let imgW = readI32(),
            let imgH = readI32(),
            readU32() != nil
        else { return nil }

        let header = Header(
            format: format,
            flags: UInt32(bitPattern: flagsI),
            textureWidth: Int(texW),
            textureHeight: Int(texH),
            imageWidth: Int(imgW),
            imageHeight: Int(imgH)
        )

        guard header.textureWidth > 0, header.textureHeight > 0 else { return nil }
        return header
    }

    nonisolated static func decode(_ data: Data) throws -> NSImage? {
        return try decode(data, options: Options())
    }

    nonisolated static func decode(_ data: Data, options: Options) throws -> NSImage? {
        var p = 0

        func decodeEmbeddedImage(_ bytes: Data) -> NSImage? {
            if let img = NSImage(data: bytes) { return img }
            if let src = CGImageSourceCreateWithData(bytes as CFData, nil),
                CGImageSourceGetCount(src) > 0,
                let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
            {
                return NSImage(cgImage: cg, size: .zero)
            }
            return nil
        }

        func isEncodedImagePayload(_ bytes: Data) -> Bool {
            if bytes.count >= 8,
                Array(bytes.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            {
                return true
            }
            if bytes.count >= 3, Array(bytes.prefix(3)) == [0xFF, 0xD8, 0xFF] {
                return true
            }
            if bytes.count >= 6,
                Array(bytes.prefix(3)) == [0x47, 0x49, 0x46],
                bytes[3] == 0x38,
                (bytes[4] == 0x37 || bytes[4] == 0x39),
                bytes[5] == 0x61
            {
                return true
            }
            if bytes.count >= 12,
                Array(bytes.prefix(4)) == [0x52, 0x49, 0x46, 0x46],
                Array(bytes[8..<12]) == [0x57, 0x45, 0x42, 0x50]
            {
                return true
            }
            if bytes.count >= 4,
                (Array(bytes.prefix(4)) == [0x49, 0x49, 0x2A, 0x00]
                    || Array(bytes.prefix(4)) == [0x4D, 0x4D, 0x00, 0x2A])
            {
                return true
            }
            return false
        }

        func isVideoPayload(_ bytes: Data) -> Bool {
            bytes.count >= 8 && Array(bytes[4..<8]) == [0x66, 0x74, 0x79, 0x70]
        }

        func readNString(max: Int) -> String? {
            guard p < data.count else { return nil }
            let end = (max == Int.max) ? data.count : min(data.count, p + max)
            var bytes: [UInt8] = []
            bytes.reserveCapacity(min(1024, max))
            while p < end {
                let b = data[p]
                p += 1
                if b == 0 { break }
                bytes.append(b)
            }
            return String(bytes: bytes, encoding: .utf8)
        }

        func readI32() -> Int32? {
            guard p + 4 <= data.count else { return nil }
            let v: Int32 = data.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: p, as: Int32.self)
            }
            p += 4
            return v
        }
        func readU32() -> UInt32? {
            guard p + 4 <= data.count else { return nil }
            let v: UInt32 = data.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: p, as: UInt32.self)
            }
            p += 4
            return v
        }

        // Magic strings
        guard let magic1 = readNString(max: 16), magic1 == "TEXV0005" else { return nil }
        guard let magic2 = readNString(max: 16), magic2 == "TEXI0001" else { return nil }

        // Header
        guard let format = readI32(),
            let flagsI = readI32(),
            let texW = readI32(),
            let texH = readI32(),
            let imgW = readI32(),
            let imgH = readI32(),
            readU32() != nil
        else { return nil }

        let header = Header(
            format: format,
            flags: UInt32(bitPattern: flagsI),
            textureWidth: Int(texW),
            textureHeight: Int(texH),
            imageWidth: Int(imgW),
            imageHeight: Int(imgH)
        )

        guard header.textureWidth > 0, header.textureHeight > 0 else { return nil }

        // Container
        guard let containerMagic = readNString(max: 16) else { return nil }
        guard let imageCountI = readI32() else { return nil }
        let imageCount = Int(imageCountI)
        guard imageCount > 0 && imageCount < 4096 else { return nil }

        // Version specifics
        var containerVersion = 0
        var containerImageFormat: Int = -1  // FreeImageFormat, -1 = unknown
        var isVideoMp4 = false
        if containerMagic.hasPrefix("TEXB") {
            if let v = Int(containerMagic.suffix(4)) { containerVersion = v }
        }

        if containerVersion == 3 {
            // image format value (FreeImageFormat)
            if let fmt = readI32() { containerImageFormat = Int(fmt) }
        } else if containerVersion == 4 {
            // TEXB0004: format (FreeImageFormat) and isVideoMp4 flag
            if let fmt = readI32() { containerImageFormat = Int(fmt) }
            if let mp4 = readI32() { isVideoMp4 = (mp4 == 1) }
            // If it's MP4 and format is unknown, set to MP4
            if containerImageFormat == -1 && isVideoMp4 {
                containerImageFormat = 35
            }
            // RePKG treats v4 as v3 for non-MP4 images (no extra params to read)
        }

        // Read first image only (we may read more later for mipmaps)
        guard let mipCountI = readI32() else { return nil }
        let mipCount = Int(mipCountI)
        guard mipCount > 0 && mipCount < 64 else { return nil }

        // Read first mipmap depending on version
        var mipWidth = 0
        var mipHeight = 0
        var bytes = Data()

        func readBytesBlock() -> Data? {
            guard let countI = readI32() else { return nil }
            let count = Int(countI)
            guard count >= 0, p + count <= data.count else { return nil }
            let sub = data.subdata(in: p..<p + count)
            p += count
            return sub
        }

        if containerVersion == 1 {
            guard let w = readI32(), let h = readI32(), let b = readBytesBlock() else { return nil }
            mipWidth = Int(w)
            mipHeight = Int(h)
            bytes = b
        } else {
            // v2 or v3
            guard let w = readI32(),
                let h = readI32(),
                let isLZ4I = readI32(),
                let decompSizeI = readI32(),
                let b = readBytesBlock()
            else { return nil }
            mipWidth = Int(w)
            mipHeight = Int(h)
            let isLZ4 = (isLZ4I == 1)
            if isLZ4 {
                let decompSize = Int(decompSizeI)
                // Sanity bounds: prevent huge allocations/overflow
                guard decompSize > 0 && decompSize <= 512 * 1024 * 1024 else { return nil }
                bytes = try decompressLZ4(b, outputSize: decompSize)
            } else {
                bytes = b
            }
        }

        // Validate mip dimensions to avoid overflows
        guard mipWidth > 0, mipHeight > 0, mipWidth <= 16384, mipHeight <= 16384 else { return nil }

        // Check if the data is actually a video file by looking for MP4 signature
        let isActuallyMP4 = isVideoPayload(bytes)

        // Skip video files - we can't convert them to PNG
        if isActuallyMP4 || (isVideoMp4 && containerImageFormat == 35) {
            return nil
        }

        // If container specifies a standard image format (PNG/JPEG/etc.), bytes are the encoded image
        // FreeImageFormat.FIF_UNKNOWN = -1, FIF_MP4 = 35
        if containerImageFormat != -1 {
            return decodeEmbeddedImage(bytes)
        }

        if isEncodedImagePayload(bytes) {
            return isVideoPayload(bytes) ? nil : decodeEmbeddedImage(bytes)
        }

        // Choose decode based on TexFormat.
        // TEX stores both physical texture size and logical image size; crop to image size
        // so UV-driven effects sample in the same domain as Wallpaper Engine.
        let decodedImage: NSImage?
        switch header.format {
        case 0:  // RGBA8888
            decodedImage = decodeRGBA8888(bytes, width: mipWidth, height: mipHeight, options: options)
        case 4:  // DXT5
            decodedImage = decodeDXT5(bytes, width: mipWidth, height: mipHeight, options: options)
        case 6:  // DXT3
            decodedImage = decodeDXT3(bytes, width: mipWidth, height: mipHeight, options: options)
        case 7:  // DXT1
            decodedImage = decodeDXT1(bytes, width: mipWidth, height: mipHeight, options: options)
        case 8:  // RG88 (2 channels)
            decodedImage = decodeRG88(bytes, width: mipWidth, height: mipHeight, options: options)
        case 9:  // R8 (1 channel - grayscale)
            decodedImage = decodeR8(bytes, width: mipWidth, height: mipHeight, options: options)
        default:
            let expectedSize = mipWidth * mipHeight * 4
            if bytes.count == expectedSize {
                decodedImage = decodeRGBA8888(bytes, width: mipWidth, height: mipHeight, options: options)
            } else {
                decodedImage = nil
            }
        }

        guard let decodedImage else { return nil }
        return cropToImageDimensions(
            decodedImage,
            imageWidth: header.imageWidth,
            imageHeight: header.imageHeight)
    }

    nonisolated static func decodeAllMipmaps(_ data: Data, options: Options) throws -> [NSImage] {
        var p = 0

        func decodeEmbeddedImage(_ bytes: Data) -> NSImage? {
            if let img = NSImage(data: bytes) { return img }
            if let src = CGImageSourceCreateWithData(bytes as CFData, nil),
                CGImageSourceGetCount(src) > 0,
                let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
            {
                return NSImage(cgImage: cg, size: .zero)
            }
            return nil
        }

        func readNString(max: Int) -> String? {
            guard p < data.count else { return nil }
            let end = (max == Int.max) ? data.count : min(data.count, p + max)
            var bytes: [UInt8] = []
            bytes.reserveCapacity(min(1024, max))
            while p < end {
                let b = data[p]
                p += 1
                if b == 0 { break }
                bytes.append(b)
            }
            return String(bytes: bytes, encoding: .utf8)
        }
        func readI32() -> Int32? {
            guard p + 4 <= data.count else { return nil }
            let v: Int32 = data.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: p, as: Int32.self)
            }
            p += 4
            return v
        }
        func readU32() -> UInt32? {
            guard p + 4 <= data.count else { return nil }
            let v: UInt32 = data.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: p, as: UInt32.self)
            }
            p += 4
            return v
        }
        func readBytesBlock() -> Data? {
            guard let countI = readI32() else { return nil }
            let count = Int(countI)
            guard count >= 0, p + count <= data.count else { return nil }
            let sub = data.subdata(in: p..<p + count)
            p += count
            return sub
        }

        guard let magic1 = readNString(max: 16), magic1 == "TEXV0005" else { return [] }
        guard let magic2 = readNString(max: 16), magic2 == "TEXI0001" else { return [] }

        guard let format = readI32(),
            let flagsI = readI32(),
            let texW = readI32(),
            let texH = readI32(),
            let imgW = readI32(),
            let imgH = readI32(),
            readU32() != nil
        else { return [] }

        let header = Header(
            format: format,
            flags: UInt32(bitPattern: flagsI),
            textureWidth: Int(texW),
            textureHeight: Int(texH),
            imageWidth: Int(imgW),
            imageHeight: Int(imgH)
        )

        guard header.textureWidth > 0, header.textureHeight > 0 else { return [] }

        guard let containerMagic = readNString(max: 16) else { return [] }
        guard let imageCountI = readI32() else { return [] }
        let imageCount = Int(imageCountI)
        guard imageCount > 0 && imageCount < 4096 else { return [] }

        var containerVersion = 0
        var containerImageFormat: Int = -1
        var isVideoMp4 = false
        if containerMagic.hasPrefix("TEXB") {
            if let v = Int(containerMagic.suffix(4)) { containerVersion = v }
        }
        if containerVersion == 3 {
            if let fmt = readI32() { containerImageFormat = Int(fmt) }
        } else if containerVersion == 4 {
            if let fmt = readI32() { containerImageFormat = Int(fmt) }
            if let mp4 = readI32() { isVideoMp4 = (mp4 == 1) }
            if containerImageFormat == -1 && isVideoMp4 { containerImageFormat = 35 }
        }

        guard let mipCountI = readI32() else { return [] }
        let mipCount = Int(mipCountI)
        guard mipCount > 0 && mipCount < 64 else { return [] }

        // If encoded as PNG/JPEG inside container, just decode first image and return single image
        if containerImageFormat != -1 {
            // Read first mip bytes block (width/height for v2+)
            if containerVersion != 1 {
                guard let _ = readI32(), let _ = readI32(), readI32() != nil, readI32() != nil,
                    let b = readBytesBlock()
                else { return [] }
                if let img = decodeEmbeddedImage(b) { return [img] }
            } else {
                guard let _ = readI32(), let _ = readI32(), let b = readBytesBlock() else {
                    return []
                }
                if let img = decodeEmbeddedImage(b) { return [img] }
            }
            return []
        }

        var images: [NSImage] = []
        for _ in 0..<mipCount {
            var w = 0
            var h = 0
            var bytes = Data()
            if containerVersion == 1 {
                guard let wi = readI32(), let hi = readI32(), let b = readBytesBlock() else {
                    break
                }
                w = Int(wi)
                h = Int(hi)
                bytes = b
            } else {
                guard let wi = readI32(), let hi = readI32(), let isLZ4I = readI32(),
                    let decompSizeI = readI32(), let b = readBytesBlock()
                else { break }
                w = Int(wi)
                h = Int(hi)
                if isLZ4I == 1 {
                    let decompSize = Int(decompSizeI)
                    guard decompSize > 0 && decompSize <= 512 * 1024 * 1024 else { break }
                    bytes = try decompressLZ4(b, outputSize: decompSize)
                } else {
                    bytes = b
                }
            }
            guard w > 0, h > 0 else { continue }
            let img: NSImage?
            switch header.format {
            case 0: img = decodeRGBA8888(bytes, width: w, height: h, options: options)
            case 4: img = decodeDXT5(bytes, width: w, height: h, options: options)
            case 6: img = decodeDXT3(bytes, width: w, height: h, options: options)
            case 7: img = decodeDXT1(bytes, width: w, height: h, options: options)
            case 8: img = decodeRG88(bytes, width: w, height: h, options: options)
            case 9: img = decodeR8(bytes, width: w, height: h, options: options)
            default:
                let expectedSize = w * h * 4
                img = bytes.count == expectedSize
                    ? decodeRGBA8888(bytes, width: w, height: h, options: options)
                    : nil
            }
            if let im = img { images.append(im) }
        }
        return images
    }

    private nonisolated static func decodeRGBA8888(_ data: Data, width: Int, height: Int, options: Options)
        -> NSImage?
    {
        let bytesPerPixel = 4
        // Use 64-bit math to avoid overflow, then validate against reasonable caps
        let expectedSize64 = Int64(width) * Int64(height) * Int64(bytesPerPixel)
        guard width > 0, height > 0, width <= 16384, height <= 16384,
            expectedSize64 > 0, expectedSize64 <= Int64(data.count),
            expectedSize64 <= Int64(Int.max)
        else {
            return nil
        }
        let expectedSize = Int(expectedSize64)

        var rgbaData = Data(count: expectedSize)
        rgbaData.withUnsafeMutableBytes { destPtr in
            data.withUnsafeBytes { srcPtr in
                destPtr.copyMemory(
                    from: UnsafeRawBufferPointer(start: srcPtr.baseAddress, count: expectedSize))
            }
        }

        return createImage(from: rgbaData, width: width, height: height, options: options)
    }

    private nonisolated static func decodeDXT1(_ data: Data, width: Int, height: Int, options: Options)
        -> NSImage?
    {
        guard width > 0, height > 0, width < 16384, height < 16384 else { return nil }

        let blockWidth = (width + 3) / 4
        let blockHeight = (height + 3) / 4
        let expectedSize = blockWidth * blockHeight * 8

        guard data.count >= expectedSize else { return nil }

        var rgba = [UInt8](repeating: 0, count: width * height * 4)

        var blockIndex = 0

        for by in 0..<blockHeight {
            for bx in 0..<blockWidth {
                let blockOffset = blockIndex * 8
                guard blockOffset + 8 <= data.count else { continue }

                let c0 = data.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: blockOffset, as: UInt16.self)
                }
                let c1 = data.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: blockOffset + 2, as: UInt16.self)
                }
                let codes = data.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: blockOffset + 4, as: UInt32.self)
                }
                let colors = interpolateDXT1Colors(c0, c1)
                let useTransparent = c0 <= c1

                for y in 0..<4 {
                    for x in 0..<4 {
                        let px = bx * 4 + x
                        let py = by * 4 + y

                        if px < width && py < height {
                            let codeIndex = (codes >> ((y * 4 + x) * 2)) & 0x3
                            let color = colors[Int(codeIndex)]

                            let pixelIndex = (py * width + px) * 4
                            rgba[pixelIndex] = color.0
                            rgba[pixelIndex + 1] = color.1
                            rgba[pixelIndex + 2] = color.2
                            if useTransparent && codeIndex == 3 {
                                rgba[pixelIndex + 3] = 0
                            } else {
                                rgba[pixelIndex + 3] = 255
                            }
                        }
                    }
                }

                blockIndex += 1
            }
        }

        return createImage(from: Data(rgba), width: width, height: height, options: options)
    }

    private nonisolated static func decodeDXT3(_ data: Data, width: Int, height: Int, options: Options)
        -> NSImage?
    {
        guard width > 0, height > 0, width < 16384, height < 16384 else { return nil }

        // DXT3 has 16 bytes per block (8 for alpha, 8 for color)
        let blockWidth = (width + 3) / 4
        let blockHeight = (height + 3) / 4
        let expectedSize = blockWidth * blockHeight * 16

        guard data.count >= expectedSize else { return nil }

        var rgba = [UInt8](repeating: 0, count: width * height * 4)

        var blockIndex = 0

        for by in 0..<blockHeight {
            for bx in 0..<blockWidth {
                let blockOffset = blockIndex * 16
                guard blockOffset + 16 <= data.count else { continue }

                // Read alpha block (8 bytes, little-endian 64-bit, 4 bits per pixel)
                var alphaBits: UInt64 = 0
                for i in 0..<8 {
                    let b = UInt64(data[blockOffset + i])
                    alphaBits |= (b << (8 * i))
                }

                // Read color block (8 bytes)
                let c0 = data.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: blockOffset + 8, as: UInt16.self)
                }
                let c1 = data.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: blockOffset + 10, as: UInt16.self)
                }
                let codes = data.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: blockOffset + 12, as: UInt32.self)
                }

                let colors = interpolateDXT1Colors(c0, c1)
                let useTransparent = c0 <= c1

                for y in 0..<4 {
                    for x in 0..<4 {
                        let px = bx * 4 + x
                        let py = by * 4 + y

                        if px < width && py < height {
                            let codeIndex = (codes >> ((y * 4 + x) * 2)) & 0x3
                            let color = colors[Int(codeIndex)]

                            // Extract alpha (4 bits per pixel) and scale to 8-bit
                            let alphaIndex = y * 4 + x
                            let nibble = UInt8((alphaBits >> (4 * alphaIndex)) & 0xF)
                            let alpha = UInt8(Int(nibble) * 17)  // 0..15 -> 0..255

                            let pixelIndex = (py * width + px) * 4
                            rgba[pixelIndex] = color.0
                            rgba[pixelIndex + 1] = color.1
                            rgba[pixelIndex + 2] = color.2
                            if useTransparent && codeIndex == 3 {
                                rgba[pixelIndex + 3] = 0
                            } else {
                                rgba[pixelIndex + 3] = alpha
                            }
                        }
                    }
                }

                blockIndex += 1
            }
        }

        return createImage(from: Data(rgba), width: width, height: height, options: options)
    }

    private nonisolated static func decodeDXT5(_ data: Data, width: Int, height: Int, options: Options)
        -> NSImage?
    {
        guard width > 0, height > 0, width < 16384, height < 16384 else { return nil }

        // Similar to DXT3 but with interpolated alpha
        let blockWidth = (width + 3) / 4
        let blockHeight = (height + 3) / 4
        let expectedSize = blockWidth * blockHeight * 16

        guard data.count >= expectedSize else { return nil }

        var rgba = [UInt8](repeating: 0, count: width * height * 4)

        var blockIndex = 0

        for by in 0..<blockHeight {
            for bx in 0..<blockWidth {
                let blockOffset = blockIndex * 16
                guard blockOffset + 16 <= data.count else { continue }

                let alpha0 = data[blockOffset]
                let alpha1 = data[blockOffset + 1]
                let alphas = interpolateDXT5Alphas(alpha0, alpha1)
                // Next 6 bytes contain 16 3-bit alpha indices (little-endian)
                var alphaIndexBits: UInt64 = 0
                for i in 0..<6 {
                    alphaIndexBits |= UInt64(data[blockOffset + 2 + i]) << (8 * i)
                }

                let c0 = data.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: blockOffset + 8, as: UInt16.self)
                }
                let c1 = data.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: blockOffset + 10, as: UInt16.self)
                }
                let codes = data.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: blockOffset + 12, as: UInt32.self)
                }

                let colors = interpolateDXT1Colors(c0, c1)
                let useTransparent = c0 <= c1

                for y in 0..<4 {
                    for x in 0..<4 {
                        let px = bx * 4 + x
                        let py = by * 4 + y

                        if px < width && py < height {
                            let codeIndex = (codes >> ((y * 4 + x) * 2)) & 0x3
                            let color = colors[Int(codeIndex)]

                            // Extract 3-bit alpha index for this texel
                            let alphaTexel = y * 4 + x
                            let aidx = Int((alphaIndexBits >> (alphaTexel * 3)) & 0x7)
                            let alpha = alphas[aidx]

                            let pixelIndex = (py * width + px) * 4
                            rgba[pixelIndex] = color.0
                            rgba[pixelIndex + 1] = color.1
                            rgba[pixelIndex + 2] = color.2
                            if useTransparent && codeIndex == 3 {
                                rgba[pixelIndex + 3] = 0
                            } else {
                                rgba[pixelIndex + 3] = alpha
                            }
                        }
                    }
                }

                blockIndex += 1
            }
        }

        return createImage(from: Data(rgba), width: width, height: height, options: options)
    }

    private nonisolated static func interpolateDXT1Colors(_ c0: UInt16, _ c1: UInt16) -> [(UInt8, UInt8, UInt8)]
    {
        // Expand 5:6:5 to 8-bit channels using Int math to avoid UInt8 overflow
        let r0i = (Int(c0) >> 11) & 0x1F
        let g0i = (Int(c0) >> 5) & 0x3F
        let b0i = Int(c0) & 0x1F

        let r1i = (Int(c1) >> 11) & 0x1F
        let g1i = (Int(c1) >> 5) & 0x3F
        let b1i = Int(c1) & 0x1F

        // Convert to 8-bit with safe clamping
        let r0 = min(255, (r0i * 255) / 31)
        let g0 = min(255, (g0i * 255) / 63)
        let b0 = min(255, (b0i * 255) / 31)

        let r1 = min(255, (r1i * 255) / 31)
        let g1 = min(255, (g1i * 255) / 63)
        let b1 = min(255, (b1i * 255) / 31)

        let c0t: (UInt8, UInt8, UInt8) = (UInt8(r0), UInt8(g0), UInt8(b0))
        let c1t: (UInt8, UInt8, UInt8) = (UInt8(r1), UInt8(g1), UInt8(b1))

        if c0 > c1 {
            // 4-color block: derive two interpolated colors
            let r2 = min(255, (2 * r0 + r1) / 3)
            let g2 = min(255, (2 * g0 + g1) / 3)
            let b2 = min(255, (2 * b0 + b1) / 3)

            let r3 = min(255, (r0 + 2 * r1) / 3)
            let g3 = min(255, (g0 + 2 * g1) / 3)
            let b3 = min(255, (b0 + 2 * b1) / 3)

            return [
                c0t,
                c1t,
                (UInt8(r2), UInt8(g2), UInt8(b2)),
                (UInt8(r3), UInt8(g3), UInt8(b3)),
            ]
        } else {
            // 3-color block: derive one interpolated color, last is transparent
            let r2 = (r0 + r1) / 2
            let g2 = (g0 + g1) / 2
            let b2 = (b0 + b1) / 2
            // The 4th entry will be treated as transparent in the decoders
            return [
                c0t,
                c1t,
                (UInt8(r2), UInt8(g2), UInt8(b2)),
                (0, 0, 0),
            ]
        }
    }

    private nonisolated static func interpolateDXT5Alphas(_ a0: UInt8, _ a1: UInt8) -> [UInt8] {
        var alphas = [a0, a1]
        if a0 > a1 {
            for i in 1...6 {
                alphas.append(UInt8((Int(a0) * (7 - i) + Int(a1) * i) / 7))
            }
        } else {
            for i in 1...4 {
                alphas.append(UInt8((Int(a0) * (5 - i) + Int(a1) * i) / 5))
            }
            alphas.append(0)
            alphas.append(255)
        }
        return alphas
    }

    private nonisolated static func decodeR8(_ data: Data, width: Int, height: Int, options: Options)
        -> NSImage?
    {
        // R8: 1 byte per pixel (grayscale)
        let expectedSize = width * height
        guard data.count >= expectedSize else { return nil }

        var rgba = Data(count: expectedSize * 4)
        let opaque = Data(repeating: 255, count: expectedSize)
        let result = data.withUnsafeBytes { input in
            opaque.withUnsafeBytes { white in
                rgba.withUnsafeMutableBytes { output in
                    let gray = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: input.baseAddress!),
                        height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                    let constant = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: white.baseAddress!),
                        height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                    var destination = vImage_Buffer(data: output.baseAddress!, height: vImagePixelCount(height),
                        width: vImagePixelCount(width), rowBytes: width * 4)
                    // The converter interleaves its four arguments in order. Our
                    // destination is RGBA, so channel names in the API are unused.
                    var red = options.channelMode == .shaderResource ? gray : constant
                    var green = red
                    var blue = red
                    var alpha = options.channelMode == .shaderResource ? constant : gray
                    return vImageConvert_Planar8toARGB8888(&red, &green, &blue, &alpha,
                        &destination, vImage_Flags(kvImageNoFlags))
                }
            }
        }
        guard result == kvImageNoError else { return nil }
        return createImage(from: rgba, width: width, height: height, options: options)
    }

    private nonisolated static func decodeRG88(_ data: Data, width: Int, height: Int, options: Options)
        -> NSImage?
    {
        // RG88: 2 bytes per pixel (red and green channels)
        let expectedSize = width * height * 2
        guard data.count >= expectedSize else { return nil }

        var rgba = [UInt8](repeating: 0, count: width * height * 4)

        for i in 0..<(width * height) {
            let rVal = data[i * 2]
            let gVal = data[i * 2 + 1]
            if options.channelMode == .shaderResource {
                rgba[i * 4] = rVal
                rgba[i * 4 + 1] = gVal
                rgba[i * 4 + 2] = 0
                rgba[i * 4 + 3] = 255
            } else {
                rgba[i * 4] = rVal
                rgba[i * 4 + 1] = rVal
                rgba[i * 4 + 2] = rVal
                rgba[i * 4 + 3] = gVal
            }
        }

        return createImage(from: Data(rgba), width: width, height: height, options: options)
    }

    private nonisolated static func createImage(from data: Data, width: Int, height: Int, options: Options)
        -> NSImage?
    {
        let bitsPerComponent = 8
        let bitsPerPixel = 32
        let bytesPerRow = width * 4

        let imageData: Data
        if options.premultiplyAlpha {
            imageData = premultipliedRGBA(data)
        } else {
            imageData = data
        }

        guard let provider = CGDataProvider(data: imageData as CFData) else { return nil }

        let alphaInfo: CGImageAlphaInfo = options.premultiplyAlpha ? .premultipliedLast : .last
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.union(CGBitmapInfo(rawValue: alphaInfo.rawValue))

        guard
            let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: bitsPerComponent,
                bitsPerPixel: bitsPerPixel,
                bytesPerRow: bytesPerRow,
                space: options.colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        else { return nil }

        let size = NSSize(width: width, height: height)
        return NSImage(cgImage: cgImage, size: size)
    }

    private nonisolated static func cropToImageDimensions(
        _ image: NSImage,
        imageWidth: Int,
        imageHeight: Int
    ) -> NSImage {
        guard imageWidth > 0, imageHeight > 0,
            let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else {
            return image
        }

        guard imageWidth <= cgImage.width, imageHeight <= cgImage.height,
            (imageWidth != cgImage.width || imageHeight != cgImage.height)
        else {
            return image
        }

        let cropRect = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        guard let cropped = cgImage.cropping(to: cropRect) else {
            return image
        }

        return NSImage(cgImage: cropped, size: NSSize(width: imageWidth, height: imageHeight))
    }

    private nonisolated static func premultipliedRGBA(_ data: Data) -> Data {
        var premultiplied = data
        premultiplied.withUnsafeMutableBytes { rawBuffer in
            guard let bytes = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = rawBuffer.count
            var index = 0
            while index + 3 < count {
                let alpha = Int(bytes[index + 3])
                bytes[index] = UInt8((Int(bytes[index]) * alpha + 127) / 255)
                bytes[index + 1] = UInt8((Int(bytes[index + 1]) * alpha + 127) / 255)
                bytes[index + 2] = UInt8((Int(bytes[index + 2]) * alpha + 127) / 255)
                index += 4
            }
        }
        return premultiplied
    }

    private nonisolated static func decompressLZ4(_ compressedData: Data, outputSize: Int) throws -> Data {
        guard outputSize > 0 && outputSize < 512 * 1024 * 1024 else {
            throw ExtractionError.decompressionFailed
        }

        func tryDecode(_ data: Data, algorithm: compression_algorithm) -> Data? {
            var output = Data(count: outputSize)
            let written = output.withUnsafeMutableBytes { destination -> Int in
                data.withUnsafeBytes { source in
                    compression_decode_buffer(
                        destination.baseAddress!,
                        outputSize,
                        source.baseAddress!,
                        source.count,
                        nil,
                        algorithm
                    )
                }
            }
            return written == outputSize ? output : nil
        }

        if let output = tryDecode(compressedData, algorithm: COMPRESSION_LZ4_RAW) { return output }
        if let output = tryDecode(compressedData, algorithm: COMPRESSION_LZ4) { return output }

        if compressedData.count > 4 {
            let dropped = compressedData.dropFirst(4)
            if let output = tryDecode(dropped, algorithm: COMPRESSION_LZ4_RAW) { return output }
            if let output = tryDecode(dropped, algorithm: COMPRESSION_LZ4) { return output }
        }

        throw ExtractionError.decompressionFailed
    }
}
