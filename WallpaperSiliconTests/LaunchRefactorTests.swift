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

    func testShaderPreprocessorDoesNotDuplicateExpandedWallpaperEngineHelpers() throws {
        let source = """
        #version 330
        #define BlendOpacity(base, blend, F, O) mix(base, F(base, blend), O)
        float saturate(float value) { return clamp(value, 0.0, 1.0); }
        vec4 BlendLinearDodge(vec4 base, vec4 blend) { return base + blend; }
        void main() {
            gl_FragColor = BlendOpacity(vec4(0.0), vec4(1.0), BlendLinearDodge, saturate(0.5));
        }
        """
        let request = WallpaperShaderCompileRequest(
            stage: .fragment,
            source: source,
            sourcePath: "effects/expanded.frag",
            entryPoint: "main",
            comboValues: [:],
            includeSources: [:])

        let output = try WallpaperShaderPreprocessor().preprocess(request)
        XCTAssertEqual(output.components(separatedBy: "float saturate(float value)").count - 1, 1)
        XCTAssertEqual(output.components(separatedBy: "#define BlendOpacity").count - 1, 1)
        XCTAssertTrue(output.hasPrefix("#version 450\n"))
        XCTAssertLessThan(
            output.range(of: "#version 450")!.lowerBound,
            output.range(of: "layout(location = 0) out")!.lowerBound)
    }

    @MainActor
    func testSceneShaderPreprocessorPreservesNumericComboDefaults() {
        let source = """
        // [COMBO] {"combo":"RESOLUTION","type":"options","default":32}
        #if RESOLUTION == 16
        #define SELECTED_RESOLUTION 16
        #elif RESOLUTION == 32;
        #define SELECTED_RESOLUTION 32
        #endif
        void main() { gl_FragColor = vec4(float(SELECTED_RESOLUTION)); }
        """
        let bundle = SceneShaderSourceBundle(
            shaderName: "numeric-combo",
            materialPath: "effects/numeric-combo.json",
            files: [SceneShaderSourceFile(stage: .fragment, path: "test.frag", source: source)],
            metadata: .parse(source: source))

        let output = SceneShaderPreprocessor.preprocess(
            bundle: bundle,
            combos: [:],
            headerLookup: { _, _ in nil })
            .sourcesByStage[.fragment] ?? ""

        XCTAssertTrue(output.contains("#define RESOLUTION 32"))
        XCTAssertTrue(output.contains("#define SELECTED_RESOLUTION 32"))
        XCTAssertFalse(output.contains("#define SELECTED_RESOLUTION 16"))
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

    func testShaderCompilerRunsOutOfProcessAndCompilesValidShader() async throws {
        let request = WallpaperShaderCompileRequest(
            stage: .fragment,
            source: """
            #version 450
            layout(location = 0) out vec4 fragColor;
            layout(set = 0, binding = 0) uniform sampler2D tex;
            layout(set = 0, binding = 1) uniform Uniforms {
                vec4 color;
            };
            void main() {
                fragColor = texture(tex, vec2(0.5, 0.5)) * color;
            }
            """,
            sourcePath: "effects/test.frag",
            entryPoint: "main",
            comboValues: [:],
            includeSources: [:])

        let result = try await WallpaperShaderCompilerClient.shared.compile(request)
        XCTAssertNotNil(result.metalSource)
        XCTAssertTrue(result.metalSource.contains("main0") || result.metalSource.contains("main"))
        XCTAssertEqual(result.reflection.stageInputs.count, 0)
        XCTAssertTrue(result.reflection.buffers.keys.contains("Uniforms"))
    }

    func testShaderCompilerReturnsCompilationErrorForInvalidShader() async {
        let request = WallpaperShaderCompileRequest(
            stage: .fragment,
            source: """
            #version 450
            void main() {
                this is syntax error;
            }
            """,
            sourcePath: "effects/error.frag",
            entryPoint: "main",
            comboValues: [:],
            includeSources: [:])

        do {
            _ = try await WallpaperShaderCompilerClient.shared.compile(request)
            XCTFail("Expected compilation error to be thrown")
        } catch {
            guard let compilerError = error as? WallpaperShaderCompilerError,
                  case .rejected(let details) = compilerError else {
                XCTFail("Expected rejected error, got: \(error)")
                return
            }
            XCTAssertTrue(details.contains("syntax error") || details.contains("error"))
        }
    }
}
