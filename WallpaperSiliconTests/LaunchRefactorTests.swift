import Foundation
import XCTest
@testable import WallpaperSilicon

final class LaunchRefactorTests: XCTestCase {
    func testShaderPreprocessorExpandsIncludesCombosAndLegacySyntax() throws {
        let request = WallpaperShaderCompileRequest(
            stage: .fragment,
            source: "#include \"common.inc\"\nvoid main() { gl_FragColor = texture2D(tex, uv); }",
            sourcePath: "effects/test.frag",
            entryPoint: "main",
            comboValues: ["QUALITY": 2],
            includeSources: ["common.inc": "uniform sampler2D tex;\nin vec2 uv;"])

        let output = try WallpaperShaderPreprocessor().preprocess(request)

        XCTAssertTrue(output.contains("#version 450"))
        XCTAssertTrue(output.contains("#define QUALITY 2"))
        XCTAssertTrue(output.contains("uniform sampler2D tex"))
        XCTAssertTrue(output.contains("wallpaperSiliconFragmentColor"))
        XCTAssertFalse(output.contains("texture2D"))
    }

    func testShaderPreprocessorRejectsIncludeCycles() {
        let request = WallpaperShaderCompileRequest(
            stage: .vertex,
            source: "#include \"a.inc\"",
            sourcePath: "root.vert",
            entryPoint: "main",
            comboValues: [:],
            includeSources: ["a.inc": "#include \"a.inc\""])

        XCTAssertThrowsError(try WallpaperShaderPreprocessor().preprocess(request)) { error in
            guard case WallpaperShaderCompilerError.includeCycle = error else {
                return XCTFail("Expected an include-cycle error, got \(error)")
            }
        }
    }

    func testPlaylistDefaultsAndDisplayTargetRoundTrip() throws {
        let playlist = PlaylistRecord(
            name: "Focus",
            wallpaperIDs: ["one", "two"],
            order: .shuffled,
            target: .display("display-1"))

        XCTAssertEqual(playlist.intervalSeconds, 30 * 60)
        let data = try JSONEncoder().encode(playlist)
        let restored = try JSONDecoder().decode(PlaylistRecord.self, from: data)
        XCTAssertEqual(restored, playlist)
    }

    func testPlaybackSnapshotPreservesStoppedAtQuitState() throws {
        let snapshot = PlaybackSnapshot(
            isActive: false,
            defaultWallpaperID: "cached",
            displayWallpaperIDs: ["display-1": "cached"],
            displayPlaylistIDs: [:],
            savedAt: Date(timeIntervalSince1970: 1_700_000_000))

        let restored = try JSONDecoder().decode(
            PlaybackSnapshot.self,
            from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(restored, snapshot)
        XCTAssertFalse(restored.isActive)
    }

    func testMalformedPackageIndexIsRejected() {
        XCTAssertThrowsError(try PackageReader(data: Data([0, 0, 0])).readEntries())
    }

    func testMalformedTextureHeaderIsRejected() {
        XCTAssertNil(TexDecoder.header(from: Data("not-a-texture".utf8)))
    }

    func testContentHashDeduplicatesIdenticalProjectsAtDifferentPaths() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first", isDirectory: true)
        let second = root.appendingPathComponent("second", isDirectory: true)
        for folder in [first, second] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(#"{"file":"wallpaper.png","title":"Same","type":"image"}"#.utf8)
                .write(to: folder.appendingPathComponent("project.json"))
            try Data([0, 1, 2, 3]).write(to: folder.appendingPathComponent("wallpaper.png"))
        }

        let firstRecord = try await WallpaperLibraryScanner.shared.record(
            for: first, source: .localProject)
        let secondRecord = try await WallpaperLibraryScanner.shared.record(
            for: second, source: .localProject)
        XCTAssertEqual(firstRecord.contentHash, secondRecord.contentHash)
        XCTAssertEqual(firstRecord.id, secondRecord.id)
    }

    func testAppleSiliconMetalContextIsAvailable() {
        XCTAssertNotNil(MetalRenderContext.shared.device)
        XCTAssertNotNil(MetalRenderContext.shared.commandQueue)
    }

    func testSteamProcessOutputRedactsCredentials() async throws {
        let secret = "launch-test-password"
        let result = try await SteamSubprocessRunner().run(
            executable: URL(fileURLWithPath: "/usr/bin/printf"),
            currentDirectory: nil,
            arguments: ["credential=%s", secret],
            redacting: [secret])

        XCTAssertEqual(result.terminationStatus, 0)
        XCTAssertTrue(result.output.contains("credential=<redacted>"))
        XCTAssertFalse(result.output.contains(secret))
    }
}
