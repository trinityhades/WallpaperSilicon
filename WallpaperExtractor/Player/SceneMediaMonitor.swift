import AppKit

/// Tells scene scripts what Music or Spotify is playing. Both apps broadcast track changes on this
/// Mac, which needs no permission. The cover is not part of that broadcast: Music is asked for it,
/// and only while a wallpaper shows covers. macOS asks the person to allow this the first time.
final class SceneMediaMonitor {
    static let shared = SceneMediaMonitor()

    struct Cover {
        let id = UUID()
        let image: NSImage
    }

    private struct Listener {
        weak var runtime: SceneScriptRuntime?
        let usesCovers: Bool
    }
    private var listeners: [Listener] = []
    private var observers: [NSObjectProtocol] = []
    private var playback: [String: Any] = ["type": "mediaPlaybackChanged", "data": ["state": 0]]
    private var properties: [String: Any]?
    private var thumbnail: [String: Any] = SceneMediaMonitor.thumbnailEvent(for: nil)
    private(set) var cover: Cover?
    private(set) var previousCover: Cover?
    /// The song the cover belongs to.
    private var coverSong: String?
    private var request: Task<Void, Never>?
    /// Asks the Music app; tests replace it.
    var askMusic: @Sendable () async -> MusicAppReply? = MusicAppReply.ask

    /// What a newly started scene needs to know.
    var currentEvents: [[String: Any]] {
        [["type": "mediaStatusChanged", "data": ["enabled": true]], playback] + (properties.map { [$0] } ?? [])
            + (cover == nil ? [] : [thumbnail])
    }

    func add(_ runtime: SceneScriptRuntime, usesCovers: Bool = false) {
        listeners.removeAll { $0.runtime == nil || $0.runtime === runtime }
        listeners.append(Listener(runtime: runtime, usesCovers: usesCovers))
        // Music may have been playing before the wallpaper started.
        if usesCovers, cover == nil { requestCover(of: nil) }
        guard observers.isEmpty else { return }
        for name in ["com.apple.Music.playerInfo", "com.spotify.client.PlaybackStateChanged"] {
            observers.append(DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: .main) { [weak self] note in
                let info = note.userInfo ?? [:]
                let texts = ["Name", "Artist", "Album", "Album Artist", "Genre", "Player State"].map { info[$0] as? String ?? "" }
                let isMusic = name == "com.apple.Music.playerInfo"
                MainActor.assumeIsolated { self?.receive(texts, fromMusic: isMusic) }
            })
        }
    }

    /// `texts`: title, artist, album, album artist, genre, player state.
    func receive(_ texts: [String], fromMusic: Bool = false) {
        let state = texts[5] == "Playing" ? 1 : texts[5] == "Paused" ? 2 : 0
        playback = ["type": "mediaPlaybackChanged", "data": ["state": state]]
        properties = state == 0 ? nil : ["type": "mediaPropertiesChanged", "data": ["title": texts[0], "artist": texts[1],
            "subTitle": "", "albumTitle": texts[2], "albumArtist": texts[3].isEmpty ? texts[1] : texts[3],
            "genres": texts[4], "contentType": "music"]]
        if let properties { post(properties) }
        post(playback)

        let song = state == 0 ? nil : texts[0...2].joined(separator: "\n")
        guard song != coverSong else { return }
        coverSong = song
        request?.cancel()
        if song != nil, fromMusic, listeners.contains(where: { $0.usesCovers && $0.runtime != nil }) {
            requestCover(of: song)
        } else {
            show(nil)
        }
    }

    private func post(_ event: [String: Any]) {
        for listener in listeners { listener.runtime?.postMediaEvent(event) }
    }

    /// Without a song, this first asks what is playing.
    private func requestCover(of song: String?) {
        request?.cancel()
        let askMusic = askMusic
        request = Task { [weak self] in
            // A streamed song's cover can arrive a moment after the song starts.
            for delay in [0, 2, 5] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                let reply = await askMusic()
                guard !Task.isCancelled, let self else { return }
                guard let reply else { return self.show(nil) }
                if song == nil, self.coverSong == nil {
                    guard reply.texts[5] == "Playing" || reply.texts[5] == "Paused" else { return }
                    self.coverSong = reply.texts[0...2].joined(separator: "\n")
                    self.receive(reply.texts)
                }
                // Spotify may be playing while Music is paused on another song.
                guard self.coverSong?.components(separatedBy: "\n").first == reply.texts[0] else { continue }
                if let image = reply.cover.flatMap(Self.square) { return self.show(Cover(image: image)) }
            }
            self?.show(nil)
        }
    }

    private func show(_ next: Cover?) {
        guard next != nil || cover != nil else { return }
        previousCover = cover
        cover = next
        thumbnail = Self.thumbnailEvent(for: next?.image)
        post(thumbnail)
    }

    /// Covers are drawn into square frames, so others are cut to their middle.
    private static func square(_ data: Data) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1024,
            ] as CFDictionary) else { return nil }
        let side = min(image.width, image.height)
        let cut = image.cropping(to: CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side))
        return cut.map { NSImage(cgImage: $0, size: CGSize(width: side, height: side)) }
    }

    /// Scripts color their text and bars with the cover's main colors.
    private static func thumbnailEvent(for image: NSImage?) -> [String: Any] {
        var colors: [[Double]] = []
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        if let picture = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            pixels.withUnsafeMutableBytes { bytes in
                CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
                    .draw(picture, in: CGRect(x: 0, y: 0, width: side, height: side))
            }
            var groups: [Int: (count: Int, sum: [Double])] = [:]
            for index in stride(from: 0, to: pixels.count, by: 4) {
                let rgb = (0..<3).map { Double(pixels[index + $0]) / 255 }
                let key = rgb.reduce(0) { $0 * 4 + min(3, Int($1 * 4)) }
                let group = groups[key] ?? (0, [0, 0, 0])
                groups[key] = (group.count + 1, zip(group.sum, rgb).map(+))
            }
            colors = groups.sorted { ($0.value.count, $0.key) > ($1.value.count, $1.key) }.prefix(3)
                .map { group in group.value.sum.map { $0 / Double(group.value.count) } }
        }
        let primary = colors.first ?? [0, 0, 0]
        let isBright = primary[0] * 0.2126 + primary[1] * 0.7152 + primary[2] * 0.0722 > 0.5
        let contrast: [Double] = isBright ? [0, 0, 0] : [1, 1, 1]
        let secondary = colors.count > 1 ? colors[1] : primary
        return ["type": "mediaThumbnailChanged", "data": ["hasThumbnail": image != nil, "primaryColor": primary,
            "secondaryColor": secondary, "tertiaryColor": colors.count > 2 ? colors[2] : secondary,
            "textColor": contrast, "highContrastColor": contrast]]
    }
}

/// The current song as the Music app describes it.
nonisolated struct MusicAppReply: Sendable {
    /// Title, artist, album, album artist, genre, player state.
    var texts: [String]
    var cover: Data?

    /// Never opens Music. Returns nil when it is closed or the person did not allow the question.
    @concurrent static func ask() async -> MusicAppReply? {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return nil }
        let script = """
            if application "Music" is not running then return ""
            tell application "Music"
                set theState to player state
                if theState is playing then
                    set stateName to "Playing"
                else if theState is paused then
                    set stateName to "Paused"
                else
                    return ""
                end if
                set t to current track
                set theCover to ""
                try
                    set theCover to raw data of artwork 1 of t
                end try
                return {name of t, artist of t, album of t, album artist of t, genre of t, stateName, theCover}
            end tell
            """
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-s", "s", "-e", script]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? MusicAppReply(source: String(decoding: data, as: UTF8.self)) : nil
    }

    /// Reads a list in AppleScript's source form: `{"Song", "Artist", …, «data tdtaFFD8…»}`.
    init?(source: String) {
        var texts: [String] = [], current = "", inText = false, escaped = false
        var rest = source.startIndex
        for index in source.indices {
            let character = source[index]
            if inText {
                if escaped {
                    current.append(character == "n" ? "\n" : character == "t" ? "\t" : character)
                    escaped = false
                } else if character == "\\" { escaped = true }
                else if character == "\"" { texts.append(current); current = ""; inText = false }
                else { current.append(character) }
            } else if character == "\"" { inText = true }
            else if character == "«" { rest = index; break }
            if texts.count == 6, !inText { rest = source.index(after: index) }
        }
        guard texts.count >= 6 else { return nil }
        self.texts = Array(texts.prefix(6))
        guard let start = source[rest...].range(of: "«data "), let end = source[start.upperBound...].firstIndex(of: "»")
        else { return }
        // Four letters name the type; the rest are hexadecimal digits.
        let digits = Array(source[start.upperBound..<end].utf8.dropFirst(4))
        func value(_ digit: UInt8) -> UInt8? { Character(UnicodeScalar(digit)).hexDigitValue.map(UInt8.init) }
        var bytes = Data(capacity: digits.count / 2)
        for index in stride(from: 0, to: digits.count - 1, by: 2) {
            guard let high = value(digits[index]), let low = value(digits[index + 1]) else { return }
            bytes.append(high << 4 | low)
        }
        cover = bytes
    }
}
