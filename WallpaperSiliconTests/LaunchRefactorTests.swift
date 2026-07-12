import Foundation
import Metal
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
