import Foundation
import Metal
import XCTest
@testable import WallpaperSilicon

final class LaunchRefactorTests: XCTestCase {
    @MainActor
    func testScenePointerSnapshotUsesWallpaperEngineZeroToOneCoordinates() {
        let snapshot = ScenePointerSnapshot(
            normalizedPosition: CGPoint(x: -0.5, y: 0.75),
            normalizedPreviousPosition: CGPoint(x: -1, y: -0.5),
            isMouseDown: true,
            clickPulse: 0.25)

        XCTAssertEqual(snapshot.shaderPosition.x, 0.25, accuracy: 0.0001)
        XCTAssertEqual(snapshot.shaderPosition.y, 0.125, accuracy: 0.0001)
        XCTAssertEqual(snapshot.shaderPreviousPosition.x, 0, accuracy: 0.0001)
        XCTAssertEqual(snapshot.shaderPreviousPosition.y, 0.75, accuracy: 0.0001)
        XCTAssertEqual(snapshot.shaderPointerState, [0.25, 0.125, 1, 0.25])
    }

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

    func testShaderPreprocessorRewritesWallpaperEngineImplicitVectorConversions() throws {
        let request = WallpaperShaderCompileRequest(
            stage: .fragment,
            source: """
            in vec4 v_TexCoord;
            uniform sampler2D g_Texture0;
            uniform sampler2D g_Texture1;
            void main() {
                vec2 uv = v_TexCoord;
                float mask = texture(g_Texture1, v_TexCoord);
                gl_FragColor = texture(g_Texture0, v_TexCoord) * mask;
            }
            """,
            sourcePath: "effects/implicit.frag",
            entryPoint: "main",
            comboValues: [:],
            includeSources: [:])

        let output = try WallpaperShaderPreprocessor().preprocess(request)
        XCTAssertTrue(output.contains("vec2 uv = v_TexCoord.xy;"))
        XCTAssertTrue(output.contains("float mask = texture(g_Texture1, v_TexCoord.xy).r;"))
        XCTAssertTrue(output.contains("texture(g_Texture0, v_TexCoord.xy)"))
    }

    func testShaderCompilerAcceptsHeaderHelpersBeforeSamplerDeclarations() async throws {
        let request = WallpaperShaderCompileRequest(stage: .fragment, source: """
            vec4 sampleBlur(vec2 uv) { return texSample2D(g_Texture0, uv); }
            vec2 rotateVec2(vec2 v, float r) { return v * cos(r); }
            vec3 mul(vec3 v, mat3 m) { return m * v; }
            uniform sampler2D g_Texture0;
            varying vec4 v_TexCoord;
            void main() { gl_FragColor = mul(sampleBlur(rotateVec2(v_TexCoord, 0.2)), mat4(1.0)); }
            """, sourcePath: "effects/header-order.frag", entryPoint: "main",
            comboValues: [:], includeSources: [:])
        let compiled = try await WallpaperShaderCompilerClient.shared.compile(request)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let library = try await device.makeLibrary(source: compiled.metalSource, options: nil)
        XCTAssertNotNil(library.makeFunction(name: compiled.entryPoint))
    }

    func testShaderCompilerConvertsNestedMatrixCalls() async throws {
        let request = WallpaperShaderCompileRequest(stage: .fragment, source: """
            uniform mat4 viewMatrix;
            void main() { gl_FragColor = mul(mul(vec4(1.0), viewMatrix), viewMatrix); }
            """, sourcePath: "effects/nested-mul.frag", entryPoint: "main",
            comboValues: [:], includeSources: [:])
        let compiled = try await WallpaperShaderCompilerClient.shared.compile(request)
        let library = try await XCTUnwrap(MTLCreateSystemDefaultDevice()).makeLibrary(source: compiled.metalSource, options: nil)
        XCTAssertNotNil(library.makeFunction(name: compiled.entryPoint))
    }

    func testShaderPreprocessorPacksUniformArraysIntoOneBuffer() throws {
        let source = (0..<40).map { "uniform float value\($0);" }.joined(separator: "\n")
            + "\nuniform float spectrum[64];\nvoid main() { gl_FragColor = vec4(value39 + spectrum[0]); }"
        let request = WallpaperShaderCompileRequest(
            stage: .fragment,
            source: source,
            sourcePath: "effects/large-uniforms.frag",
            entryPoint: "main",
            comboValues: [:],
            includeSources: [:])

        let output = try WallpaperShaderPreprocessor().preprocess(request)
        XCTAssertEqual(
            output.components(separatedBy: "uniform WallpaperSiliconUniforms").count - 1,
            1)
        XCTAssertTrue(output.contains("float spectrum[64];"))
        XCTAssertFalse(output.contains("uniform float value39;"))
    }

    func testShaderPreprocessorNormalizesWallpaperEngineIntegerExpressions() throws {
        let request = WallpaperShaderCompileRequest(
            stage: .fragment,
            source: """
            #define RESOLUTION 32
            uniform float u_MinFreqRange;
            uniform float u_MaxFreqRange;
            void main() {
                float frequency = 12.5;
                uint barFreq1 = frequency % RESOLUTION;
                uint barFreq2 = (barFreq1 + 1) % RESOLUTION;
                float total = 0.0;
                for (int i = u_MinFreqRange; i < u_MaxFreqRange; i++) {
                    total += float(i);
                }
                gl_FragColor = vec4(float(barFreq2) + total);
            }
            """,
            sourcePath: "effects/audio-bars.frag",
            entryPoint: "main",
            comboValues: [:],
            includeSources: [:])

        let output = try WallpaperShaderPreprocessor().preprocess(request)
        XCTAssertTrue(output.contains("uint barFreq1 = uint(frequency) % uint(RESOLUTION);"))
        XCTAssertTrue(output.contains("uint barFreq2 = uint((barFreq1 + 1)) % uint(RESOLUTION);"))
        XCTAssertTrue(output.contains("for (int i = int(u_MinFreqRange); i < int(u_MaxFreqRange); i++)"))
    }

    func testShaderPreprocessorCopiesAssignedFragmentInputsToMutableLocals() throws {
        let request = WallpaperShaderCompileRequest(
            stage: .fragment,
            source: """
            layout(location = 0) in vec2 v_TexCoord;
            void main() {
                v_TexCoord = v_TexCoord.yx;
                v_TexCoord.y = 1.0 - v_TexCoord.y;
                gl_FragColor = vec4(v_TexCoord, 0.0, 1.0);
            }
            """,
            sourcePath: "effects/mutable-varying.frag",
            entryPoint: "main",
            comboValues: [:],
            includeSources: [:])

        let output = try WallpaperShaderPreprocessor().preprocess(request)
        XCTAssertTrue(output.contains("layout(location = 0) in vec2 _wp_input_v_TexCoord;"))
        XCTAssertTrue(output.contains("vec2 v_TexCoord = _wp_input_v_TexCoord;"))
    }

    @MainActor
    func testShaderCompilerHandlesShadowedVaryingsAndFloatingModulo() async throws {
        let request = WallpaperShaderCompileRequest(stage: .fragment, source: """
            layout(location = 0) in vec4 timer;
            layout(location = 1) in vec4 rotation;
            void main() {
                float timer = 0.5;
                vec2 rotation = vec2(0.25);
                float fragLV = 3.0;
                fragLV %= 2;
                gl_FragColor = vec4(timer, rotation, fragLV);
            }
            """, sourcePath: "effects/shadow-and-modulo.frag", entryPoint: "main",
            comboValues: [:], includeSources: [:])
        let result = try await WallpaperShaderCompilerClient.shared.compile(request)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let library = try await device.makeLibrary(source: result.metalSource, options: nil)
        XCTAssertNotNil(library.makeFunction(name: result.entryPoint))
    }

    @MainActor
    func testPackedVaryingShiftUsesOnlyTheWrittenAudioRegisters() {
        let linked = SceneShaderInterfaceLinker.link(vertex: """
            #define RESOLUTION 32
            attribute vec3 a_Position;
            varying vec4 audioValue[RESOLUTION];
            varying vec2 v_TexCoord;
            void main() {
                for (int i=0; i<RESOLUTION; i+=4) audioValue[i >> int(2)] = vec4(0.5);
                v_TexCoord=vec2(0.5); gl_Position=vec4(a_Position,1);
            }
            """, fragment: """
            varying vec4 audioValue[RESOLUTION];
            varying vec2 v_TexCoord;
            void main() { gl_FragColor=audioValue[int(v_TexCoord.x) >> 2]; }
            """)
        XCTAssertTrue(linked.vertex.contains("audioValue[8]"))
        XCTAssertTrue(linked.fragment.contains("audioValue[8]"))
        XCTAssertTrue(linked.fragment.contains("layout(location = 8) in vec2 v_TexCoord;"))
    }

    @MainActor
    func testVertexInputMutationAndComponentwiseScalarTruncationCompile() async throws {
        let request = WallpaperShaderCompileRequest(stage: .vertex, source: """
            layout(location=0) in vec3 a_Position;
            layout(location=1) in vec2 a_TexCoord;
            uniform vec2 offset;
            uniform vec2 scale;
            layout(location=0) out vec2 uv;
            void main() {
                float factor = (1 + abs(offset) * 2) * max(1, abs(scale));
                float magnitude = length(offset);
                float scalarBound = max(0, magnitude);
                a_TexCoord *= factor;
                a_TexCoord += 0.5 - 0.5 * factor;
                uv = a_TexCoord + scalarBound;
                gl_Position = vec4(a_Position, 1);
            }
            """, sourcePath: "effects/mutable-vertex.frag", entryPoint: "main",
            comboValues: [:], includeSources: [:])
        let result = try await WallpaperShaderCompilerClient.shared.compile(request)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let library = try await device.makeLibrary(source: result.metalSource, options: nil)
        XCTAssertNotNil(library.makeFunction(name: result.entryPoint))
    }

    @MainActor
    func testBuiltinShaderHeadersProvideRuntimeCompatibilityHelpers() throws {
        let blur = try XCTUnwrap(SceneBuiltinShaderHeaders.source(named: "common_blur.h"))
        let fragment = try XCTUnwrap(
            SceneBuiltinShaderHeaders.source(named: "common_fragment.h"))
        let blending = try XCTUnwrap(
            SceneBuiltinShaderHeaders.source(named: "common_blending.h"))

        XCTAssertTrue(blur.contains("#define blurRadial13a"))
        XCTAssertTrue(fragment.contains("DecompressNormal(vec4 normal)"))
        XCTAssertTrue(blending.contains("ContrastSaturationBrightness"))
    }

    @MainActor
    func testAudioSpectrumUniformArraysReceiveSystemDefaults() {
        let reflection = SceneShaderReflection.build(
            from: [
                .fragment: """
                uniform float g_AudioSpectrum32Left[32];
                uniform float g_AudioSpectrum64Right[64];
                """
            ])
        let layout = SceneShaderUniformLayout.build(reflection: reflection)
        let bindings = SceneShaderUniformBindings.build(
            layout: layout,
            constants: [:],
            combos: [:],
            metadata: .empty)

        XCTAssertTrue(bindings.diagnostics.isEmpty)
        XCTAssertEqual(
            bindings.entries.first { $0.layout.name == "g_AudioSpectrum32Left" }?
                .value?.arrayValue?.count,
            32)
        XCTAssertEqual(
            bindings.entries.first { $0.layout.name == "g_AudioSpectrum64Right" }?
                .value?.arrayValue?.count,
            64)
    }

    @MainActor
    func testSceneAnimationPlayheadUsesAuthoredFPSAndMirrorsAtTheEnd() {
        XCTAssertEqual(
            sceneAnimationPlayhead(
                elapsed: 1, framesPerSecond: 30, length: 60, mode: "loop"),
            30,
            accuracy: 0.0001)
        XCTAssertEqual(
            sceneAnimationPlayhead(
                elapsed: 2.5, framesPerSecond: 30, length: 60, mode: "mirror"),
            45,
            accuracy: 0.0001)
        XCTAssertEqual(
            sceneAnimationPlayhead(
                elapsed: 3.5, framesPerSecond: 30, length: 60, mode: "mirror"),
            15,
            accuracy: 0.0001)
    }

    @MainActor
    func testShaderCompilerCompilesReportedWallpaperEngineCompatibilityPatterns() async throws {
        let compatibilityHeaders = [
            "common_fragment.h": try XCTUnwrap(
                SceneBuiltinShaderHeaders.source(named: "common_fragment.h")),
            "common_blur.h": try XCTUnwrap(
                SceneBuiltinShaderHeaders.source(named: "common_blur.h")),
            "common_blending.h": try XCTUnwrap(
                SceneBuiltinShaderHeaders.source(named: "common_blending.h")),
        ]
        let requests = [
            WallpaperShaderCompileRequest(
                stage: .fragment,
                source: """
                #define RESOLUTION 32
                layout(location = 0) in vec2 v_TexCoord;
                uniform float u_MinFreqRange;
                uniform float u_MaxFreqRange;
                void main() {
                    v_TexCoord = v_TexCoord.yx;
                    float frequency = v_TexCoord.x * RESOLUTION;
                    uint barFreq1 = frequency % RESOLUTION;
                    uint barFreq2 = (barFreq1 + 1) % RESOLUTION;
                    float value = 0.0;
                    for (int i = u_MinFreqRange; i < u_MaxFreqRange; i++) {
                        value += float(i);
                    }
                    gl_FragColor = vec4(float(barFreq2) + value);
                }
                """,
                sourcePath: "effects/reported-audio-bars.frag",
                entryPoint: "main",
                comboValues: [:],
                includeSources: [:]),
            WallpaperShaderCompileRequest(
                stage: .fragment,
                source: """
                #include "common_fragment.h"
                #include "common_blur.h"
                #include "common_blending.h"
                uniform sampler2D g_Texture0;
                uniform sampler2D g_Texture1;
                void main() {
                    vec2 uv = vec2(0.5);
                    vec4 blurred = blurRadial13a(uv, vec2(0.5), 1.0);
                    vec3 normal = DecompressNormal(texture(g_Texture1, uv));
                    gl_FragColor = vec4(
                        ContrastSaturationBrightness(blurred.rgb + normal * 0.01, 1.0, 1.0, 1.0),
                        blurred.a);
                }
                """,
                sourcePath: "effects/reported-builtin-helpers.frag",
                entryPoint: "main",
                comboValues: [:],
                includeSources: compatibilityHeaders),
        ]

        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        for request in requests {
            let result = try await WallpaperShaderCompilerClient.shared.compile(request)
            let library = try await device.makeLibrary(source: result.metalSource, options: nil)
            XCTAssertNotNil(library.makeFunction(name: result.entryPoint))
        }
    }

    @MainActor
    func testSceneShaderInterfaceLinkerAlignsAndSynthesizesVaryings() {
        let linked = SceneShaderInterfaceLinker.link(
            vertex: """
            attribute vec3 a_Position;
            varying vec2 v_TexCoord;
            void main() { v_TexCoord = vec2(0.5); gl_Position = vec4(a_Position, 1.0); }
            """,
            fragment: """
            varying vec2 v_TexCoord;
            varying vec2 v_Scroll;
            void main() { gl_FragColor = vec4(v_TexCoord + v_Scroll, 0.0, 1.0); }
            """)

        XCTAssertTrue(linked.vertex.contains("layout(location = 0) out vec2 v_TexCoord;"))
        XCTAssertTrue(linked.vertex.contains("layout(location = 1) out vec2 v_Scroll;"))
        XCTAssertTrue(linked.vertex.contains("v_Scroll = vec2(0);"))
        XCTAssertTrue(linked.fragment.contains("layout(location = 1) in vec2 v_Scroll;"))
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

    func testGrayscaleTextureKeepsShaderAndTransparencyChannels() throws {
        var data = Data("TEXV0005\0TEXI0001\0".utf8)
        func integer(_ value: Int32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        for value in [9, 2, 2, 1, 2, 1, 0] { integer(Int32(value)) }
        data.append(Data("TEXB0001\0".utf8))
        for value in [1, 1, 2, 1, 2] { integer(Int32(value)) }
        data.append(contentsOf: [64, 192])
        for (mode, expected) in [(TexDecoder.Options.ChannelMode.shaderResource, [64,64,64,255,192,192,192,255]),
            (.alphaMaskCompatibility, [255,255,255,64,255,255,255,192])] {
            let image = try XCTUnwrap(TexDecoder.decode(data,
                options: TexDecoder.Options(premultiplyAlpha: false, channelMode: mode)))
            let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            let bytes = try XCTUnwrap(cg.dataProvider?.data) as Data
            XCTAssertEqual(Array(bytes.prefix(8)).map(Int.init), expected)
        }
    }

    func testMalformedTextureHeaderIsRejected() {
        XCTAssertNil(TexDecoder.header(from: Data("not-a-texture".utf8)))
    }

    func testDiscoverDownloadTargetsOnlyTheCurrentWorkshopItemPage() {
        XCTAssertEqual(SteamCMDManager.workshopItemID(at: URL(string:
            "https://steamcommunity.com/sharedfiles/filedetails/?id=2360329512&searchtext=rain")), "2360329512")
        XCTAssertEqual(SteamCMDManager.workshopItemID(at: URL(string:
            "https://steamcommunity.com/workshop/filedetails/?id=2360329512")), "2360329512")
        for value in [
            "https://steamcommunity.com/app/431960/workshop/",
            "https://steamcommunity.com/profiles/123?id=2360329512",
            "https://example.com/sharedfiles/filedetails/?id=2360329512",
            "https://steamcommunity.com/sharedfiles/filedetails/?id=abc",
            "https://steamcommunity.com/sharedfiles/filedetails/?id="
        ] {
            XCTAssertNil(SteamCMDManager.workshopItemID(at: URL(string: value)), value)
        }
        XCTAssertNil(SteamCMDManager.workshopItemID(at: nil))
    }

    func testLibraryHidesMissingFilesAndPreservesMetadataWhenRestored() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(#"{"file":"wallpaper.png","title":"Local","type":"image"}"#.utf8)
            .write(to: folder.appendingPathComponent("project.json"))
        let image = folder.appendingPathComponent("wallpaper.png")
        try Data([0, 1, 2, 3]).write(to: image)
        var record = try await WallpaperLibraryScanner.shared.record(for: folder, source: .localProject)
        record.isFavorite = true
        record.lastPlayedAt = Date(timeIntervalSince1970: 1234)
        let before = await WallpaperLibraryScanner.shared.availableRecords([record])
        XCTAssertEqual(before, [record])
        try FileManager.default.removeItem(at: image)
        let missing = await WallpaperLibraryScanner.shared.availableRecords([record])
        XCTAssertTrue(missing.isEmpty)
        try Data([0, 1, 2, 3]).write(to: image)
        let restored = await WallpaperLibraryScanner.shared.availableRecords([record])
        XCTAssertEqual(restored, [record])
        try FileManager.default.removeItem(at: folder)
        let deleted = await WallpaperLibraryScanner.shared.availableRecords([record])
        XCTAssertTrue(deleted.isEmpty)
    }

    func testLibraryHidesDeletedStandalonePackage() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let package = folder.appendingPathComponent("wallpaper.pkg")
        try Data([0, 1, 2, 3]).write(to: package)
        let record = try await WallpaperLibraryScanner.shared.record(for: package, source: .package)
        try FileManager.default.removeItem(at: package)
        let available = await WallpaperLibraryScanner.shared.availableRecords([record])
        XCTAssertTrue(available.isEmpty)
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

    func testShaderCompilerConvertsStepResultToInteger() async throws {
        let request = WallpaperShaderCompileRequest(stage: .fragment, source: """
        #version 450
        layout(location = 0) out vec4 fragColor;
        void main() {
            int bar = step(0.5, mix(0.2, 0.8, smoothstep(0.0, 1.0, gl_FragCoord.x)));
            vec3 color = bar * vec3(1, 0, 0);
            fragColor = vec4(color, bar * 0.5);
        }
        """, sourcePath: "effects/step-integer.frag", entryPoint: "main", comboValues: [:], includeSources: [:])
        let result = try await WallpaperShaderCompilerClient.shared.compile(request)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let library = try await device.makeLibrary(source: result.metalSource, options: nil)
        XCTAssertNotNil(library.makeFunction(name: result.entryPoint))
    }

    func testXRayPlusIsIdentifiedAsAnEffectAsset() throws {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/3027130169")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("X-ray plus unavailable") }
        XCTAssertThrowsError(try WallpaperProjectLoader.loadProject(at: url)) { error in
            guard case WallpaperProjectError.effectAsset(let title) = error else {
                return XCTFail("Expected a clear effect-asset explanation: \(error)")
            }
            XCTAssertEqual(title, "X-ray plus")
        }
    }

    func testShaderCompilerConvertsNamedBooleanArithmetic() async throws {
        let request = WallpaperShaderCompileRequest(stage: .fragment, source: """
        #version 450
        layout(location = 0) out vec4 fragColor;
        void main() {
            bool isLeftChannel = gl_FragCoord.x < 32.0;
            bool isRightChannel = !isLeftChannel;
            float barLeft = 0.8; float barRight = 0.6;
            barLeft *= isLeftChannel; barRight *= isRightChannel;
            float combined = isLeftChannel * barLeft + barRight * isRightChannel;
            if (isLeftChannel || isRightChannel) { fragColor = vec4(combined); }
        }
        """, sourcePath: "effects/boolean-flags.frag", entryPoint: "main", comboValues: [:], includeSources: [:])
        let result = try await WallpaperShaderCompilerClient.shared.compile(request)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let library = try await device.makeLibrary(source: result.metalSource, options: nil)
        XCTAssertNotNil(library.makeFunction(name: result.entryPoint))
    }

    func testShaderCompilerRunsInEmbeddedXPCServiceAndCompilesValidShader() async throws {
        let serviceURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/XPCServices/ShaderCompiler.xpc")
        XCTAssertTrue(FileManager.default.fileExists(atPath: serviceURL.path))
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
        XCTAssertTrue(result.metalSource.contains(result.entryPoint))
        XCTAssertEqual(result.reflection.stageInputs.count, 0)
        XCTAssertTrue(result.reflection.buffers.keys.contains("Uniforms"))
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let library = try await device.makeLibrary(source: result.metalSource, options: nil)
        XCTAssertNotNil(library.makeFunction(name: result.entryPoint))
    }

    func testShaderCompilerKeepsLargeUniformSetsBelowMetalBufferLimit() async throws {
        let uniforms = (0..<40).map { "uniform float value\($0);" }.joined(separator: "\n")
        let request = WallpaperShaderCompileRequest(
            stage: .fragment,
            source: uniforms + "\nuniform float spectrum[64];\nvoid main() { gl_FragColor = vec4(value39 + spectrum[0]); }",
            sourcePath: "effects/large-uniforms.frag",
            entryPoint: "main",
            comboValues: [:],
            includeSources: [:])

        let result = try await WallpaperShaderCompilerClient.shared.compile(request)
        XCTAssertEqual(result.reflection.buffers.count, 1)
        XCTAssertLessThanOrEqual(result.reflection.buffers.values.max() ?? 0, 30)
        XCTAssertFalse(result.metalSource.contains("[[buffer(31)]]"))
        XCTAssertFalse(result.metalSource.contains("[[buffer(32)]]"))
    }

    func testShaderCompilerReflectsGeneratedMetalResourceIndices() async throws {
        let request = WallpaperShaderCompileRequest(
            stage: .fragment,
            source: """
                uniform sampler2D g_Texture2;
                uniform sampler2D g_Texture0;
                uniform sampler2D g_Texture1;
                void main() {
                    gl_FragColor = texture(g_Texture0, vec2(0.25))
                        + texture(g_Texture1, vec2(0.75));
                }
                """,
            sourcePath: "effects/resource-remap.frag",
            entryPoint: "main",
            comboValues: [:],
            includeSources: [:])

        let result = try await WallpaperShaderCompilerClient.shared.compile(request)
        for (name, index) in result.reflection.textures {
            XCTAssertTrue(
                result.metalSource.contains("\(name) [[texture(\(index))]]"),
                "Texture reflection must match the generated MSL entry point.")
        }
        for (name, index) in result.reflection.samplers {
            XCTAssertTrue(
                result.metalSource.contains("\(name) [[sampler(\(index))]]"),
                "Sampler reflection must match the generated MSL entry point.")
        }
        XCTAssertFalse(result.reflection.samplers.isEmpty)
    }

    @MainActor
    func testMetalUniformLayoutUsesCompiledMemberOrder() throws {
        let layout = try XCTUnwrap(SceneShaderUniformLayout.build(
            metalSource: """
                struct WallpaperSiliconUniforms {
                    float g_CloudFeather;
                    float g_CloudThreshold;
                    float3 g_Color1;
                    float4x4 g_ModelViewProjectionMatrix;
                };
                """,
            stage: .fragment))

        XCTAssertEqual(layout.entries.map(\.name), [
            "g_CloudFeather", "g_CloudThreshold", "g_Color1",
            "g_ModelViewProjectionMatrix",
        ])
        XCTAssertEqual(layout.entries.map(\.offset), [0, 4, 16, 32])
        XCTAssertEqual(layout.totalBufferSize, 96)
    }

    @MainActor
    func testMetalTextureResolutionUniformPreservesPaddedTextureDimensions() {
        let metadata = SceneTextureResolutionMetadata(
            textureSize: CGSize(width: 256, height: 128),
            imageSize: CGSize(width: 192, height: 96))

        XCTAssertEqual(
            MetalSceneCanvasView.Coordinator.shaderTextureResolutionVector(
                index: 1,
                fallbackSize: CGSize(width: 640, height: 360),
                metadataByIndex: [1: metadata]),
            [256, 128, 192, 96])
        XCTAssertEqual(
            MetalSceneCanvasView.Coordinator.shaderTextureResolutionVector(
                index: 0,
                fallbackSize: CGSize(width: 640, height: 360),
                metadataByIndex: [:]),
            [640, 360, 640, 360])
    }

    func testGeneratedMSLExecutesInOffscreenMetalRenderPass() async throws {
        let vertex = try await WallpaperShaderCompilerClient.shared.compile(
            WallpaperShaderCompileRequest(
                stage: .vertex,
                source: """
                in vec3 a_Position;
                void main() { gl_Position = vec4(a_Position, 1.0); }
                """,
                sourcePath: "runtime/offscreen.vert",
                entryPoint: "main",
                comboValues: [:],
                includeSources: [:]))
        let fragment = try await WallpaperShaderCompilerClient.shared.compile(
            WallpaperShaderCompileRequest(
                stage: .fragment,
                source: "void main() { gl_FragColor = vec4(1.0, 0.0, 0.0, 1.0); }",
                sourcePath: "runtime/offscreen.frag",
                entryPoint: "main",
                comboValues: [:],
                includeSources: [:]))

        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let vertexLibrary = try await device.makeLibrary(source: vertex.metalSource, options: nil)
        let fragmentLibrary = try await device.makeLibrary(source: fragment.metalSource, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = try XCTUnwrap(
            vertexLibrary.makeFunction(name: vertex.entryPoint))
        descriptor.fragmentFunction = try XCTUnwrap(
            fragmentLibrary.makeFunction(name: fragment.entryPoint))
        descriptor.colorAttachments[0].pixelFormat = .rgba8Unorm
        let location = try XCTUnwrap(vertex.reflection.stageInputs["a_Position"])
        let vertexDescriptor = MTLVertexDescriptor()
        vertexDescriptor.attributes[location].format = .float3
        vertexDescriptor.attributes[location].offset = 0
        vertexDescriptor.attributes[location].bufferIndex = 30
        vertexDescriptor.layouts[30].stride = MemoryLayout<SIMD3<Float>>.stride
        descriptor.vertexDescriptor = vertexDescriptor
        let pipeline = try await device.makeRenderPipelineState(descriptor: descriptor)

        let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: 4,
            height: 4,
            mipmapped: false)
        textureDescriptor.storageMode = .shared
        textureDescriptor.usage = [.renderTarget]
        let target = try XCTUnwrap(device.makeTexture(descriptor: textureDescriptor))
        let vertices: [SIMD3<Float>] = [
            SIMD3(-1, -1, 0), SIMD3(3, -1, 0), SIMD3(-1, 3, 0),
        ]
        let vertexBuffer = vertices.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        let encoder = try XCTUnwrap(commandBuffer.makeRenderCommandEncoder(descriptor: pass))
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 30)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commandBuffer.commit()
        await commandBuffer.completed()
        XCTAssertEqual(commandBuffer.status, .completed)

        var pixel = [UInt8](repeating: 0, count: 4)
        target.getBytes(
            &pixel,
            bytesPerRow: 4,
            from: MTLRegionMake2D(2, 2, 1, 1),
            mipmapLevel: 0)
        XCTAssertGreaterThan(pixel[0], 250)
        XCTAssertLessThan(pixel[1], 5)
        XCTAssertLessThan(pixel[2], 5)
        XCTAssertGreaterThan(pixel[3], 250)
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
