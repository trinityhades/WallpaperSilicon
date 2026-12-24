import AVFoundation
import AVKit
import SwiftUI
import WebKit
import XCTest
@testable import WallpaperSilicon

/// The mute buttons only change a setting, so every kind of wallpaper has to follow it while it plays.
@MainActor
final class PlaybackMuteTests: XCTestCase {
    private var defaults: UserDefaults!
    private var folder: URL!

    override func setUp() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: "PlaybackMuteTests"))
        defaults.removePersistentDomain(forName: "PlaybackMuteTests")
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: "PlaybackMuteTests")
        try FileManager.default.removeItem(at: folder)
    }

    private func window(kind: WallpaperProjectKind, file: String, isSilentCopy: Bool = false) throws -> NSWindow {
        try Data("<p>Test</p>".utf8).write(to: folder.appendingPathComponent(file))
        let project = WallpaperProject(rootURL: folder, projectJSONURL: nil, packageURL: nil, title: "Mute",
            kind: kind, projectFile: file, previewURL: nil)
        let view = WallpaperProjectPlayerView(project: project, showChrome: false, isSilentCopy: isSilentCopy,
            displayID: "test-display").defaultAppStorage(defaults)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 320, height: 180), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        return view as? T ?? view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    private func waitUntil(_ message: String, _ condition: () -> Bool) async throws {
        for _ in 0..<60 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), message)
    }

    private func setMuted(_ muted: Bool) { defaults.set(muted, forKey: "wallpaperPlayerMuted") }

    func testVideoFollowsTheMuteButtonWhilePlaying() async throws {
        let window = try window(kind: .video, file: "video.mp4")
        defer { window.close() }
        func isMuted() -> Bool? { find(AVPlayerView.self, in: window.contentView)?.player?.isMuted }
        try await waitUntil("starts with sound") { isMuted() == false }
        setMuted(true)
        try await waitUntil("mutes") { isMuted() == true }
        setMuted(false)
        try await waitUntil("unmutes") { isMuted() == false }
    }

    func testSecondDisplayWithTheSameWallpaperStaysSilent() async throws {
        let window = try window(kind: .video, file: "video.mp4", isSilentCopy: true)
        defer { window.close() }
        try await waitUntil("silent") { find(AVPlayerView.self, in: window.contentView)?.player?.isMuted == true }
    }

    func testWebPageFollowsTheMuteButtonWhilePlaying() async throws {
        let window = try window(kind: .web, file: "index.html")
        defer { window.close() }
        func state() -> UInt? {
            find(WKWebView.self, in: window.contentView)?.value(forKey: "_mediaMutedState") as? UInt
        }
        try await waitUntil("starts with sound") { state() == 0 }
        setMuted(true)
        try await waitUntil("mutes") { state() == 1 }
        setMuted(false)
        try await waitUntil("unmutes") { state() == 0 }
    }

    func testSceneMusicFollowsTheMuteButton() async throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/3568379401")
        guard FileManager.default.fileExists(atPath: root.path) else { throw XCTSkip("Scene is unavailable.") }
        let model = SceneWallpaperModel()
        defer { model.stopAudio() }
        func players() -> [AVAudioPlayer] {
            Mirror(reflecting: model).children.first { $0.label == "audioPlayers" }?.value as? [AVAudioPlayer] ?? []
        }
        model.setMuted(true)
        await model.load(project: try WallpaperProjectLoader.loadProject(at: root), textureSelectionMode: .automatic,
            scriptRuntime: SceneScriptRuntime(), audioSettings: SceneAudioSettings())
        XCTAssertFalse(players().isEmpty)
        XCTAssertFalse(players().contains(where: \.isPlaying), "A muted scene starts silent.")
        players().forEach { $0.volume = 0 }
        model.setMuted(false)
        XCTAssertTrue(players().allSatisfy(\.isPlaying))
        model.setMuted(true)
        XCTAssertFalse(players().contains(where: \.isPlaying))
    }
}
