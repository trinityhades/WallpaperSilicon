import AppKit
import Metal
import MetalKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import WallpaperSilicon

@MainActor
final class WallpaperSceneRenderTests: XCTestCase {
    func testMarchPhysicsRigHasNoClipAndSupportsAuthoredBoneDragging() async throws {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Steam/steamapps/workshop/content/431960/3731203581")
        let (document, settings) = try await loadScene(projectURL: url)
        let layer = try XCTUnwrap(document.layers.first { if case .puppet = $0.content { return true }; return false })
        guard case .puppet(let puppet) = layer.content else { return XCTFail("Expected March rig") }
        XCTAssertTrue(puppet.model.hasDecodedSkinning)
        XCTAssertFalse(puppet.model.hasAuthoredAnimation, "This rig is controlled by dragging, not a missing MDLA clip.")
        let interaction = try XCTUnwrap(puppet.dragInteraction)
        XCTAssertEqual(interaction.maximumDistance, 100)
        XCTAssertEqual(interaction.maximumRadius, 500)
        let bone = try XCTUnwrap(puppet.model.bones.first)
        let start = SIMD2(Float(bone.translation.x), Float(bone.translation.y))
        var physics = ScenePuppetPhysicsState()
        _ = physics.sample(model: puppet.model, interaction: interaction, cursor: start, isDown: true, time: 0, worldScale: 1)
        let dragged = physics.sample(model: puppet.model, interaction: interaction,
            cursor: start + SIMD2(200, 0), isDown: true, time: 0.1, worldScale: 1)
        XCTAssertEqual(dragged[bone.index]?.x ?? 0, 100, accuracy: 0.001, "Respect the authored maximum distance.")
        let positions = puppet.model.animatedPositions(at: 0, layers: [], boneOffsets: dragged)
        XCTAssertGreaterThan(zip(puppet.model.vertices, positions).map { hypot($0.position.x - $1.x, $0.position.y - $1.y) }.max() ?? 0, 1)
        var settled = dragged
        for step in 2...600 {
            settled = physics.sample(model: puppet.model, interaction: interaction, cursor: start,
                isDown: false, time: Double(step) / 10, worldScale: 1)
        }
        XCTAssertLessThan(abs(settled[bone.index]?.x ?? .infinity), 3, "Authored springs must return toward their rest pose.")

        let geometry = layer.resolvedState(at: 0, settings: settings)
        let sx = geometry.size.width / layer.fallbackSize.width
        let sy = geometry.size.height / layer.fallbackSize.height
        let x = geometry.origin.x + bone.translation.x * sx
        let y = geometry.origin.y - bone.translation.y * sy
        let p = CGPoint(x: x / document.canvasSize.width * 2 - 1, y: 1 - y / document.canvasSize.height * 2)
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        let down = ScenePointerSnapshot(normalizedPosition: p, normalizedPreviousPosition: p, isMouseDown: true, clickPulse: 0)
        let first = readBGRA(try await renderer.renderFrameForTesting(size: CGSize(width: 480, height: 270), elapsed: 0,
            pointerSnapshot: down, applyShaderEffects: false))
        let moved = CGPoint(x: p.x + 160 / document.canvasSize.width, y: p.y)
        let drag = ScenePointerSnapshot(normalizedPosition: moved, normalizedPreviousPosition: p, isMouseDown: true, clickPulse: 0)
        let texture = try await renderer.renderFrameForTesting(size: CGSize(width: 480, height: 270), elapsed: 0.1,
            pointerSnapshot: drag, applyShaderEffects: false)
        XCTAssertGreaterThan(zip(first, readBGRA(texture)).filter { abs(Int($0) - Int($1)) > 5 }.count, 100)
    }

    func testSelfCompositeReferencesDoNotHideTheOnlyImage() async throws {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Steam/steamapps/workshop/content/431960/1642077936")
        let (document, settings) = try await loadScene(projectURL: url)
        XCTAssertTrue(document.layers.contains { $0.debugDisplayName.contains("#12") })
        XCTAssertFalse(document.diagnostics.entries.contains { $0.message.contains("No scene layers were renderable") })
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        let texture = try await renderer.renderFrameForTesting(size: CGSize(width: 480, height: 270), elapsed: 1)
        attachPNG(frame: readBGRA(texture), width: texture.width, height: texture.height, name: "Goku-Ultra-Instinct-Restored")
        XCTAssertFalse(document.diagnostics.entries.contains { $0.message.contains("missing render graph input") })
    }

    func testMotionBlurRetainsPreviousFrameAndResetsForNewDocument() async throws {
        let (sourceDocument, settings) = try await loadScene(example: "3345880922")
        let postprocess = try XCTUnwrap(sourceDocument.layers.first {
            $0.debugDisplayName.contains("938") && $0.effects.contains { $0.source.contains("motionblur") }
        })
        let effect = try XCTUnwrap(postprocess.effects.first)
        XCTAssertEqual(effect.graphCommands.count, 1)
        XCTAssertEqual(effect.persistentTargets["_rt_fullcompobuffer1"], 1)
        let fade = try JSONDecoder().decode(SceneJSONValue.self, from: Data(#"{"animation":{"c0":[{"frame":0,"value":1},{"frame":1,"value":0}],"options":{"fps":1,"length":1,"mode":"single"}},"value":1}"#.utf8))
        let image = NSImage(size: CGSize(width: 8, height: 8), flipped: false) { rect in
            NSColor.red.setFill(); rect.fill(); return true
        }
        let layer = fixtureLayer(content: .image(image), blend: .normal, opacitySource: fade)
        let base = fixtureDocument(layer: layer, background: .black)
        let document = SceneRenderDocument(startedAt: base.startedAt, canvasSize: base.canvasSize,
            backgroundColor: base.backgroundColor, sceneSettings: base.sceneSettings,
            cameraTransforms: nil, perspectiveFocalLength: 1000, layers: [layer, postprocess],
            particleSystems: [], objectCount: 2, particleCount: 0, effectCount: 1, soundCount: 0,
            diagnostics: base.diagnostics)
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        let size = CGSize(width: 8, height: 8)
        let first = readBGRA(try await renderer.renderFrameForTesting(size: size, elapsed: 0))
        let second = readBGRA(try await renderer.renderFrameForTesting(size: size, elapsed: 1))
        let third = readBGRA(try await renderer.renderFrameForTesting(size: size, elapsed: 2))
        XCTAssertEqual(first[2], 255)
        XCTAssertGreaterThan(second[2], 5, "The second frame should retain some red from history.")
        XCTAssertLessThan(third[2], second[2], "The history should decay on each subsequent frame.")
        renderer.update(document: document.restarted(), settings: settings)
        let reset = readBGRA(try await renderer.renderFrameForTesting(size: size, elapsed: 1))
        XCTAssertEqual(reset[2], 0, "A new document must not retain the previous playback's pixels.")
    }

    func testUtilitySolidsRespectPositionScaleTintAndZeroSize() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let json = #"{"general":{"orthogonalprojection":{"width":64,"height":64},"clearenabled":true,"clearcolor":"0 0 0"},"objects":[{"id":1,"image":"models/util/solidlayer.json","name":"Small red solid","origin":"16 48 0","size":"8 8","scale":"2 2 1","color":"1 0 0"},{"id":2,"image":"models/util/solidlayer.json","name":"Zero-size control","origin":"32 32 0","size":"0 0"}]}"#
        try Data(json.utf8).write(to: root.appendingPathComponent("scene.json"))
        let (document, settings) = try await loadScene(projectURL: root)
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        let texture = try await renderer.renderFrameForTesting(size: CGSize(width: 64, height: 64))
        let pixels = readBGRA(texture)
        let center = (16 * 64 + 16) * 4
        XCTAssertEqual(pixels[center], 0)
        XCTAssertEqual(pixels[center + 1], 0)
        XCTAssertEqual(pixels[center + 2], 255)
        let outside = (32 * 64 + 32) * 4
        XCTAssertEqual(Array(pixels[outside..<outside + 3]), [0, 0, 0])
    }

    func testCompilerPaddingPreservesRealUniformOffsets() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct Params { packed_float3 color; char _m1_pad[4]; float gain; };
        vertex float4 vmain(uint id [[vertex_id]]) { return float4(0,0,0,1); }
        fragment float4 fmain(constant Params& p [[buffer(0)]]) {
            return float4(float3(p.color) * p.gain + float(p._m1_pad[0]), 1);
        }
        """
        let library = try await device.makeLibrary(source: source, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "vmain")
        descriptor.fragmentFunction = library.makeFunction(name: "fmain")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        var reflection: MTLRenderPipelineReflection?
        _ = try device.makeRenderPipelineState(descriptor: descriptor,
            options: [.argumentInfo, .bufferTypeInfo], reflection: &reflection)
        let argument = try XCTUnwrap(reflection?.fragmentArguments?.first { $0.type == .buffer })
        let layout = SceneShaderUniformLayout.build(argument: argument, stage: .fragment)
        XCTAssertTrue(layout.diagnostics.isEmpty)
        XCTAssertEqual(layout.totalBufferSize, argument.bufferDataSize)
        XCTAssertEqual(layout.entries.map(\.name), ["color", "gain"])
        XCTAssertEqual(layout.entries.map(\.offset), [0, 16])
    }

    func testAuthoredPuppetKeyframesRetainBindPoseAndLoopContinuously() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for path in ["3324051356/models/fg_puppet.mdl", "3494484288/models/_0021_Lids_puppet.mdl"] {
            let data = try Data(contentsOf: root.appendingPathComponent("examples/" + path))
            let model = try XCTUnwrap(ScenePuppetModel.decode(data, textureSize: CGSize(width: 3840, height: 2160)))
            XCTAssertTrue(model.hasAuthoredAnimation, path)
            XCTAssertTrue(model.vertices.allSatisfy { $0.boneIndices.count == 4 && $0.boneWeights.count == 4 })
            let duration = try XCTUnwrap(model.clips.first?.duration)
            let first = model.animatedPositions(at: 0, layers: [])
            var movement: CGFloat = 0
            for frame in 1..<model.clips[0].frameCount {
                let moved = model.animatedPositions(at: Double(frame) / (model.clips[0].frameRate ?? 30), layers: [])
                movement = max(movement, zip(first, moved).map { hypot($0.x - $1.x, $0.y - $1.y) }.max() ?? 0)
                if movement > 0.1 { break }
            }
            let error = zip(model.vertices, first).map { hypot($0.position.x - $1.x, $0.position.y - $1.y) }.max() ?? .infinity
            XCTAssertLessThan(error, 0.02, "Animation frame zero should reproduce the bind pose: \(path)")
            XCTAssertGreaterThan(movement, 0.1, path)
            let boundary = model.animatedPositions(at: duration, layers: [])
            XCTAssertLessThan(zip(first, boundary).map { hypot($0.x - $1.x, $0.y - $1.y) }.max() ?? .infinity, 0.01)
            XCTAssertNil(ScenePuppetModel.decode(data.prefix(80), textureSize: CGSize(width: 1, height: 1)))
        }
    }

    func testAuthoredPuppetAnimationChangesMetalPixels() async throws {
        let (document, settings) = try await loadScene(example: "3324051356")
        let layer = try XCTUnwrap(document.layers.first { if case .puppet = $0.content { return true }; return false })
        guard case .puppet(let puppet) = layer.content else { return XCTFail("Expected foreground puppet") }
        XCTAssertTrue(puppet.model.hasAuthoredAnimation)
        let positions = puppet.model.animatedPositions(at: 1.4, layers: layer.animationLayers)
        XCTAssertGreaterThan(zip(puppet.model.vertices, positions).map { hypot($0.position.x - $1.x, $0.position.y - $1.y) }.max() ?? 0, 0.1)
        let renderer = MetalSceneCanvasView.Coordinator(document: fixtureDocument(layer: layer,
            size: document.canvasSize, background: .black), settings: settings)
        let size = CGSize(width: 480, height: 270)
        let first = readBGRA(try await renderer.renderFrameForTesting(size: size, elapsed: 0, applyShaderEffects: false))
        let later = try await renderer.renderFrameForTesting(size: size, elapsed: 1.4, applyShaderEffects: false)
        XCTAssertGreaterThan(zip(first, readBGRA(later)).filter { abs(Int($0) - Int($1)) > 5 }.count, 100)
        attachPNG(frame: readBGRA(later), width: later.width, height: later.height, name: "Puppet-Foreground-Animation")
        XCTAssertFalse(document.diagnostics.entries.contains { $0.message.contains("puppet animation") })
    }

    func testGlobalBloomCreatesHaloAndHonorsThreshold() async throws {
        let size = CGSize(width: 64, height: 64)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill(); rect.fill()
            NSColor.white.setFill(); NSRect(x: 28, y: 28, width: 8, height: 8).fill()
            return true
        }
        let layer = fixtureLayer(content: .image(image), blend: .normal, size: size)
        func frame(threshold: Double, strength: Double) async throws -> [UInt8] {
            let renderer = MetalSceneCanvasView.Coordinator(document: fixtureDocument(layer: layer, size: size,
                background: .black, sceneSettings: SceneSceneSettings(bloomEnabled: true,
                    bloomStrength: strength, bloomThreshold: threshold)), settings: fixtureSettings())
            let texture = try await renderer.renderFrameForTesting(size: size)
            return readBGRA(texture)
        }
        let baseline = try await frame(threshold: 0.5, strength: 0)
        let bloom = try await frame(threshold: 0.5, strength: 2)
        let blocked = try await frame(threshold: 1, strength: 2)
        let index = (32 * 64 + 23) * 4
        XCTAssertEqual(baseline[index], 0)
        XCTAssertGreaterThan(bloom[index], 2, "Bloom should spread into pixels outside the bright source.")
        XCTAssertEqual(blocked[index], 0, "Threshold should exclude the source from bloom.")
    }

    func testAffectedScenesRenderWithoutGraphPaddingOrPuppetWarnings() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let steam = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Steam/steamapps/workshop/content/431960")
        for id in ["3731203581", "3494484288", "3345880922", "3579005074", "3479521040", "2982864188", "3721300967"] {
            let example = root.appendingPathComponent("examples/" + id)
            let installed = steam.appendingPathComponent(id)
            let url = FileManager.default.fileExists(atPath: installed.path) ? installed : example
            let (document, settings) = try await loadScene(projectURL: url)
            XCTAssertFalse(document.layers.isEmpty, id)
            let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
            let texture = try await renderer.renderFrameForTesting(size: CGSize(width: 480, height: 270), elapsed: 0)
            let later = try await renderer.renderFrameForTesting(size: CGSize(width: 480, height: 270), elapsed: 1)
            let pixels = readBGRA(later)
            let colored = stride(from: 0, to: pixels.count, by: 4).filter { index in
                abs(Int(pixels[index]) - Int(pixels[index + 1])) + abs(Int(pixels[index + 1]) - Int(pixels[index + 2])) > 20
            }.count
            XCTAssertGreaterThan(colored, 1000, "\(id) should retain authored colored artwork.")
            if id == "3579005074" {
                let sky = (20 * 480 + 240) * 4
                XCTAssertGreaterThan(Int(pixels[sky + 2]), Int(pixels[sky + 1]) + 50,
                    "The bokeh branch must retain the red background; depth targets must not overwrite its color target.")
            }
            attachPNG(frame: pixels, width: later.width, height: later.height, name: id + "-Warning-Fixes-Later")
            attachSceneDiagnostics(document: document, settings: settings, name: id + "-Warning-Fixes")
            attachPNG(frame: readBGRA(texture), width: texture.width, height: texture.height, name: id + "-Warning-Fixes")
            let failures = document.diagnostics.entries.filter { $0.message.contains("missing render graph input")
                || $0.message.contains("unsupported Metal uniform: _m") || $0.message.contains("puppet animation")
                || $0.message.contains("Global scene bloom") || $0.message.contains("could not be decoded")
                || $0.message.contains("Shader compiler helper failed") || $0.message.contains("could not create the Metal pipeline")
                || $0.message.contains("Metal pipeline creation failed") || $0.message.contains("Metal shader compilation failed")
                || $0.message.contains("skipped ") || $0.message.contains("Could not resolve render target") }
            XCTAssertTrue(failures.isEmpty, "\(id): \(failures.map(\.message).joined(separator: "\n"))")
        }
    }

    // Independent batches so the installed library can be scanned in parallel.
    func testVideoTexturesInScenePackagesPlay() async throws {
        let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960")
        var tested = 0
        for id in ["3257420414", "3825951478"] {
            let url = root.appendingPathComponent(id)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            tested += 1
            let (document, settings) = try await loadScene(projectURL: url)
            let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
            var distinct = 0
            for step in 0..<40 where distinct < 200 {
                let frame = try await renderer.renderFrameForTesting(
                    size: CGSize(width: 480, height: 270), elapsed: Double(step) * 0.2)
                let pixels = readBGRA(frame)
                distinct = Set(stride(from: 0, to: pixels.count, by: 16).map {
                    Int(pixels[$0]) << 16 | Int(pixels[$0 + 1]) << 8 | Int(pixels[$0 + 2]) }).count
                if distinct >= 200 {
                    attachPNG(frame: pixels, width: frame.width, height: frame.height, name: "Video-\(id)")
                } else { try await Task.sleep(for: .milliseconds(200)) }
            }
            XCTAssertGreaterThanOrEqual(distinct, 200, "\(id): no video frame arrived")
        }
        if tested == 0 { throw XCTSkip("No installed scene uses a video texture") }
    }

    func testOlderSpriteSheetVersionsAreRead() throws {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
            "Library/Application Support/Steam/steamapps/common/wallpaper_engine/assets/materials/particle/smoke/smoke3.tex")
        guard let data = try? Data(contentsOf: url) else { throw XCTSkip("Wallpaper Engine assets unavailable") }
        let frames = try XCTUnwrap(TexDecoder.spriteFrames(from: data))
        XCTAssertEqual(frames.count, 64)
        XCTAssertEqual(frames[0].rect, CGRect(x: 0, y: 0, width: 128, height: 128))
    }

    func testShaderSettingsMatchByMaterialNameOnly() {
        let metadata = SceneShaderMetadata.parse(source: """
            uniform float g_Size; // {"material":"Scale","default":3}
            uniform float g_Scale; // {"material":"Distortion","default":1}
            uniform sampler2D g_Texture1; // {"default":"util/white"}
            """)
        XCTAssertEqual(metadata.uniform(named: "g_Scale")?.material, "Distortion")
        XCTAssertEqual(metadata.uniform(named: "g_Size")?.defaultValue?.doubleValue, 3)
        XCTAssertNil(metadata.uniform(named: "g_Texture1Resolution"), "A longer name is a different uniform.")
        XCTAssertNil(metadata.value(for: ["g_Texture1Resolution"]))
    }

    func testStockEffectPreviewsRenderBatch0() async throws { try await scanStockEffects(batch: 0) }
    func testStockEffectPreviewsRenderBatch1() async throws { try await scanStockEffects(batch: 1) }

    /// Wallpaper Engine ships one preview scene per effect. Each must compile, draw something and
    /// differ from the same scene without its effects.
    private func scanStockEffects(batch: Int) async throws {
        let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
            "Library/Application Support/Steam/steamapps/common/wallpaper_engine/assets/effects")
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted()
            .filter { FileManager.default.fileExists(atPath: root.appendingPathComponent("\($0)/preview/scene.json").path) }
        guard !names.isEmpty else { throw XCTSkip("Wallpaper Engine assets unavailable") }
        var report: [String] = []
        for (index, name) in names.enumerated() where index % 2 == batch {
            let (document, settings) = try await loadScene(projectURL: root.appendingPathComponent("\(name)/preview"))
            let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
            let longest = max(document.canvasSize.width, document.canvasSize.height)
            let size = CGSize(width: (document.canvasSize.width / longest * 480).rounded(),
                height: (document.canvasSize.height / longest * 480).rounded())
            var last: MTLTexture?
            // The pointer sweeps across so that ripples, fluids and the X-ray lens have input.
            func pointer(_ step: Int) -> CGPoint { CGPoint(x: -0.4 + Double(step) * 0.1, y: 0.2) }
            for step in 0..<8 {
                last = try await renderer.renderFrameForTesting(size: size, elapsed: 2 + Double(step) / 30,
                    pointerSnapshot: ScenePointerSnapshot(normalizedPosition: pointer(step),
                        normalizedPreviousPosition: pointer(max(0, step - 1)), isMouseDown: false, clickPulse: 0))
            }
            let frame = try XCTUnwrap(last), pixels = readBGRA(frame)
            attachPNG(frame: pixels, width: frame.width, height: frame.height, name: "FX-\(name)-on")
            let plain = readBGRA(try await renderer.renderFrameForTesting(size: size, elapsed: 2.2, applyShaderEffects: false))
            attachPNG(frame: plain, width: frame.width, height: frame.height, name: "FX-\(name)-off")
            var change = 0
            for offset in pixels.indices { change += abs(Int(pixels[offset]) - Int(plain[offset])) }
            let mean = Double(change) / Double(pixels.count)
            let unresolved = Set(document.layers.flatMap(\.effects).flatMap(\.shaderPasses).flatMap(\.uniformBindings.diagnostics)).sorted()
            let warnings = Set(document.diagnostics.entries.filter { $0.severity != .info }.map(\.message)).sorted()
            for layer in document.layers { for effect in layer.effects { for pass in effect.shaderPasses {
                if case .sourceTranslated = pass.supportStatus, pass.compiledVertex != nil, pass.compiledFragment != nil { continue }
                report.append("  \(name) \(layer.id) \(effect.source) pass \(pass.index) \(pass.shaderName): \(pass.supportStatus) \(pass.mslTranslation.diagnostics)")
            } } }
            report.append("\(name): change=\(String(format: "%.2f", mean)) \(unresolved) \(warnings)")
            XCTAssertGreaterThan(mean, 0.05, "\(name) has no visible effect.")
            XCTAssertTrue(warnings.isEmpty, "\(name): \(warnings)")
        }
        let attachment = XCTAttachment(string: report.joined(separator: "\n"))
        attachment.name = "FX-report-\(batch)"; attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testInstalledScenesHaveRenderableLayersBatch0() async throws { try await scanInstalledScenes(batch: 0) }
    func testInstalledScenesHaveRenderableLayersBatch1() async throws { try await scanInstalledScenes(batch: 1) }
    func testInstalledScenesHaveRenderableLayersBatch2() async throws { try await scanInstalledScenes(batch: 2) }
    func testInstalledScenesHaveRenderableLayersBatch3() async throws { try await scanInstalledScenes(batch: 3) }

    private func scanInstalledScenes(batch: Int, batchCount: Int = 4) async throws {
        let steam = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Steam/steamapps/workshop/content/431960")
        let urls = try FileManager.default.contentsOfDirectory(at: steam, includingPropertiesForKeys: nil)
        var failures: [String] = []
        var checkedScenes = 0
        var sceneIndex = 0
        for url in urls.sorted(by: { $0.path < $1.path }) {
            guard let project = try? WallpaperProjectLoader.loadProject(at: url), project.kind == .scene else { continue }
            defer { sceneIndex += 1 }
            guard sceneIndex % batchCount == batch else { continue }
            checkedScenes += 1
            let (document, settings) = try await loadScene(projectURL: url)
            let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
            _ = try await renderer.renderFrameForTesting(size: CGSize(width: 240, height: 135), elapsed: 0)
            _ = try await renderer.renderFrameForTesting(size: CGSize(width: 240, height: 135), elapsed: 1)
            // A frame in the authored aspect ratio, for comparison with the author's preview.
            let canvas = document.canvasSize
            let fit = 640 / max(1, max(canvas.width, canvas.height))
            let gallery = try await renderer.renderFrameForTesting(
                size: CGSize(width: max(1, canvas.width * fit), height: max(1, canvas.height * fit)), elapsed: 6)
            attachPNG(frame: readBGRA(gallery), width: gallery.width, height: gallery.height,
                name: "Gallery-" + url.lastPathComponent)
            attachSceneDiagnostics(document: document, settings: settings, name: url.lastPathComponent + "-Installed-Scene")
            let regressions = document.diagnostics.entries.filter {
                $0.message.contains("No scene layers were renderable")
                    || $0.message.contains("missing render graph input")
                    || $0.message.contains("unsupported Metal uniform: _m")
                    || $0.message.contains("puppet animation is not yet rendered")
                    || $0.message.contains("Global scene bloom is not yet implemented")
                    || $0.message.contains("could not be decoded")
                    || $0.message.contains("Shader compiler helper failed")
                    || $0.message.contains("Metal pipeline creation failed")
                    || $0.message.contains("Metal shader compilation failed")
                    || $0.message.contains("could not create the Metal pipeline")
                    || $0.message.contains("skipped ")
                    || $0.message.contains("Could not resolve render target")
            }
            if document.layers.isEmpty || !regressions.isEmpty {
                failures.append("\(url.lastPathComponent) \(project.title): \(document.diagnostics.entries.map(\.message).joined(separator: "; "))")
            }
        }
        let report = XCTAttachment(string: "Rendered three frames from \(checkedScenes) installed scenes in batch \(batch); \(failures.count) shared-warning regressions.")
        report.name = "Installed-Scene-Scan"
        report.lifetime = .keepAlways
        add(report)
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    func testMetalReflectionPacks24ByteBuffersWithoutUnderallocation() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct Params { packed_float3 color; float gain; float2 offset; };
        template<typename T, size_t N> struct spvUnsafeArray { T elements[N]; };
        struct ArrayParams { spvUnsafeArray<float2, 3> points; };
        vertex float4 vmain(uint index [[vertex_id]]) {
            const float2 positions[3] = {float2(-1,-1),float2(3,-1),float2(-1,3)};
            return float4(positions[index],0,1);
        }
        fragment float4 main0(constant Params& _65 [[buffer(0)]], constant ArrayParams& other [[buffer(1)]]) {
            return float4(float3(_65.color) * _65.gain + _65.offset.x + other.points.elements[2].x, 1);
        }
        """
        let library = try await device.makeLibrary(source: source, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "vmain")
        descriptor.fragmentFunction = library.makeFunction(name: "main0")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        var reflection: MTLRenderPipelineReflection?
        let pipeline = try device.makeRenderPipelineState(descriptor: descriptor,
            options: [.argumentInfo, .bufferTypeInfo], reflection: &reflection)
        let arguments = try XCTUnwrap(reflection?.fragmentArguments).filter { $0.type == .buffer }
        XCTAssertEqual(arguments.count, 2)
        let runtime = SceneScriptRuntime()
        runtime.configure(controls: [SceneScriptControlGroup(id: "project-user-properties",
            title: "Properties", target: "", kind: "project", properties: [
                SceneScriptProperty(name: "liveGain", label: "Gain", kind: .slider(min: 0, max: 1, integer: false), defaultValue: .number(0.5))])])
        let renderer = MetalSceneCanvasView.Coordinator(document: fixtureDocument(
            layer: fixtureLayer(content: .image(NSImage(size: CGSize(width: 8, height: 8))), blend: .normal)),
            settings: fixtureSettings(scriptRuntime: runtime))
        let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: 8, height: 8, mipmapped: false)
        textureDescriptor.usage = [.renderTarget]
        textureDescriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: textureDescriptor))
        let renderPass = MTLRenderPassDescriptor()
        renderPass.colorAttachments[0].texture = texture
        renderPass.colorAttachments[0].loadAction = .clear
        renderPass.colorAttachments[0].storeAction = .store
        let command = try XCTUnwrap(device.makeCommandQueue()?.makeCommandBuffer())
        let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: renderPass))
        encoder.setRenderPipelineState(pipeline)
        let values: [String: SceneJSONValue] = ["color": .array([.double(0.2), .double(0.4), .double(0.6)]),
            "gain": .object(["user": .string("liveGain"), "value": .double(0)]), "offset": .array([.double(0.1), .double(0.2)]),
            "points": .array([.array([.double(0), .double(0)]), .array([.double(0), .double(0)]),
                .array([.double(0.1), .double(0)])])]
        for argument in arguments {
            let layout = SceneShaderUniformLayout.build(argument: argument, stage: .fragment)
            XCTAssertEqual(layout.totalBufferSize, 24)
            XCTAssertTrue(layout.diagnostics.isEmpty)
            if argument.index == 0 {
                XCTAssertEqual(layout.entries.map(\.offset), [0, 12, 16])
            } else { XCTAssertEqual(layout.entries.first?.size, 24) }
            let bindings = SceneShaderUniformBindings.build(layout: layout, constants: values,
                combos: [:], metadata: .empty)
            let data = renderer.serializeUniforms(bindings: bindings, layout: layout, elapsed: 0,
                pointerSnapshot: .center, textureSize: CGSize(width: 8, height: 8), textureResolutions: [:])
            XCTAssertEqual(data.count, argument.bufferDataSize)
            if argument.index == 1 {
                XCTAssertEqual(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: Float.self) }, 0.1,
                    "Static array elements must retain their original shader buffer layout.")
            }
            if argument.index == 0 {
                XCTAssertEqual(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: Float.self) }, 0.5)
                runtime.values["project-user-properties"]?["liveGain"] = .number(0.9)
                let changed = renderer.serializeUniforms(bindings: bindings, layout: layout, elapsed: 0,
                    pointerSnapshot: .center, textureSize: CGSize(width: 8, height: 8), textureResolutions: [:])
                XCTAssertEqual(changed.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: Float.self) }, 0.9)
            }
            data.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: data.count, index: argument.index) }
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            command.addCompletedHandler { _ in continuation.resume() }
            command.commit()
        }
        XCTAssertNil(command.error)
        let pixel = readBGRA(texture)
        for (channel, expected) in [128, 102, 77, 255].enumerated() {
            XCTAssertEqual(Int(pixel[channel]), expected, accuracy: 2)
        }
    }

    func testParticleBirthLifetimeAndViewportExit() {
        var system = particlePhysicsFixture()
        system.emissionRate = 1
        XCTAssertEqual(system.snapshot(index: 1, time: 0.5, canvasSize: CGSize(width: 64, height: 64)).opacity, 0)
        XCTAssertGreaterThan(system.snapshot(index: 1, time: 1.1, canvasSize: CGSize(width: 64, height: 64)).opacity, 0)
        XCTAssertEqual(system.snapshot(index: 0, time: 2.5, canvasSize: CGSize(width: 64, height: 64)).opacity, 0)
        XCTAssertGreaterThan(system.snapshot(index: 0, time: 4.1, canvasSize: CGSize(width: 64, height: 64)).opacity, 0)
        let snapshot = system.snapshot(index: 0, time: 1.5, canvasSize: CGSize(width: 64, height: 64))
        XCTAssertEqual(snapshot.position.x, 182, accuracy: 0.001, "Offscreen particles must not wrap into view.")
    }

    func testParticleTrailUsesSpeedAndFadeUsesLifetimePercentages() {
        var system = particlePhysicsFixture(mode: .trail)
        system.emissionRate = 1
        system.trailMaximum = 1.5
        system.trailMinimum = 0
        system.relativeFade = true
        let snapshot = system.snapshot(index: 0, time: 0.1, canvasSize: CGSize(width: 64, height: 64))
        XCTAssertEqual(snapshot.size.height, 30, accuracy: 0.001)
        XCTAssertEqual(snapshot.rotation.radians, .pi / 2, accuracy: 0.001)
        XCTAssertEqual(snapshot.opacity, 0.25, accuracy: 0.001)
    }

    private func particlePhysicsFixture(mode: SceneParticleRenderMode = .sprite) -> SceneParticleSystem {
        SceneParticleSystem(id: "physics", origin: CGPoint(x: 32, y: 32), zIndex: 0,
            style: .ember, maxCount: 4, lifeRange: 2...2, sizeRange: 20...20,
            velocityMin: CGVector(dx: 100, dy: 0), velocityMax: CGVector(dx: 100, dy: 0),
            gravity: .zero, emitterShape: .box, emitterSize: .zero, colorMin: .white,
            colorMax: .white, fadeIn: 0.2, fadeOut: 1, opacity: 1, prewarmTime: 0,
            sizeChange: nil, oscillationMask: .zero, oscillationScaleRange: 0...0,
            oscillationFrequencyRange: 0...0, seed: 1, spriteFrames: [], spriteAspectRatio: 1,
            renderMode: mode, additiveBlending: false, trailLength: 0.02,
            rotationRange: 0...0, angularVelocityRange: 0...0)
    }

    func testKilluaMasksAndAtlasFramesRetainAuthoredSemantics() async throws {
        let (document, _) = try await loadScene(projectURL: killuaProjectURL())
        let masked = document.layers.flatMap(\.effects).flatMap(\.shaderPasses).filter {
            $0.sourceBundle.metadata.property(for: ["g_Texture1"])?.combo?.lowercased() == "mask"
                && $0.textureContentsByIndex[1] != nil
        }
        XCTAssertFalse(masked.isEmpty)
        for pass in masked {
            XCTAssertEqual(pass.combos["mask"]?.doubleValue, 1, pass.shaderName)
            XCTAssertNotNil(pass.compiledFragment, pass.shaderName + ": " + pass.diagnostics.joined(separator: "\n"))
            XCTAssertFalse(pass.preprocessedSources[.fragment]?.contains("#define mask ") ?? true)
            XCTAssertTrue(pass.reflection.samplers.contains { $0.name == "g_Texture1" }, pass.shaderName)
        }
        let front = document.particleSystems.filter { $0.id.contains("MyEmber2") }
        XCTAssertFalse(front.isEmpty)
        for system in front {
            XCTAssertEqual(system.spriteFrames.count, 6)
            XCTAssertEqual(system.spriteFrames.first?.size, CGSize(width: 500, height: 500))
        }
    }

    func testInstalledKilluaPackageUsesNativeAtlasRecords() async throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/3368233298")
        let package = root.appendingPathComponent("scene.pkg")
        guard FileManager.default.fileExists(atPath: package.path) else {
            throw XCTSkip("Installed Killua package is unavailable.")
        }
        let bytes = try Data(contentsOf: package)
        let reader = PackageReader(data: bytes)
        let entries = try reader.readEntries()
        for (name, count, size) in [("materials/particle/killua-Ember.tex", 15, CGSize(width: 319, height: 600)),
            ("materials/workshop/3358709589/particle/DB-Ember.tex", 6, CGSize(width: 500, height: 500))] {
            let entry = try XCTUnwrap(entries.first { $0.name == name })
            let data = try reader.extractEntry(entry)
            let frames = try XCTUnwrap(TexDecoder.spriteFrames(from: data))
            XCTAssertEqual(frames.count, count)
            XCTAssertEqual(frames.first?.rect.size, size)
            XCTAssertNil(TexDecoder.spriteFrames(from: Data(data.dropLast())), "Truncated atlas records must be rejected.")
        }
        let (document, settings) = try await loadScene(projectURL: root)
        XCTAssertTrue(document.particleSystems.filter { $0.id.contains("MyEmber2") }.allSatisfy { $0.spriteFrames.count == 6 })
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        let texture = try await renderer.renderFrameForTesting(size: CGSize(width: 960, height: 405), elapsed: 1)
        attachPNG(frame: readBGRA(texture), width: texture.width, height: texture.height, name: "Killua-native-package")
    }

    func testScriptedMagnifierMovesAndResizesItsCompositionLayers() async throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/3257420414")
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("scene.pkg").path) else {
            throw XCTSkip("Installed scripted magnifier is unavailable.")
        }
        let (document, settings) = try await loadScene(projectURL: root)
        let runtime = try XCTUnwrap(settings.scriptRuntime)
        XCTAssertFalse(document.diagnostics.entries.contains { $0.message.contains("Cursor callback unavailable") },
            document.diagnostics.entries.map(\.message).joined(separator: "; "))
        let lens = try XCTUnwrap(document.layers.first { $0.transformSource?.objectID == 200 })
        XCTAssertTrue(document.layers.contains { $0.captureOnly && $0.transformSource?.objectID == 110 })
        runtime.waitsForScripts = true
        // Scripts see new input on the next frame.
        var time = 0.0
        func lensState() -> SceneLayerResolvedState {
            for _ in 0..<2 { time += 1.0 / 60; runtime.beginFrame(at: time) }
            return lens.resolvedState(at: 1, settings: settings)
        }
        runtime.cursorScenePosition = CGPoint(x: 1000, y: 500)
        let first = lensState()
        runtime.cursorScenePosition = CGPoint(x: 2000, y: 900)
        let second = lensState()
        XCTAssertEqual(second.origin.x - first.origin.x, 1000, accuracy: 0.01)
        XCTAssertEqual(second.origin.y, first.origin.y, "Vertical lens follows only the mouse X axis.")
        runtime.values["project-user-properties"]?["newproperty1"] = .number(0.7)
        let larger = lensState()
        XCTAssertEqual(larger.size.width / first.size.width, 2, accuracy: 0.01)
        runtime.values["project-user-properties"]?["newproperty"] = .number(60)
        XCTAssertEqual(lensState().rotation, Double.pi / 3, accuracy: 0.001)
        XCTAssertFalse(runtime.controls.flatMap(\.properties).contains { $0.name == "shezhi2" })
        if case .choice(let options) = try XCTUnwrap(runtime.controls.flatMap(\.properties).first { $0.name == "newproperty12" }).kind {
            XCTAssertEqual(options.count, 4)
        } else { XCTFail("Display ratio must be a choice control.") }
        runtime.values["project-user-properties"]?["kaiguan"] = .bool(false)
        _ = lensState()
        let fade = try XCTUnwrap(lens.effects.first { $0.source.contains("effects/opacity") })
        XCTAssertTrue(fade.isVisible(settings: settings), "The scene hides the lens with its zero-opacity effect.")
        runtime.values["project-user-properties"]?["kaiguan"] = .bool(true)
        XCTAssertGreaterThan(lensState().opacity, 0)
        XCTAssertFalse(fade.isVisible(settings: settings))
        let imageLayer = try XCTUnwrap(document.layers.first { $0.userTextureProperty == "newproperty9" })
        XCTAssertNotNil(imageLayer)
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        for index in 0..<3 {
            _ = try await renderer.renderFrameForTesting(size: CGSize(width: 480, height: 270), elapsed: Double(index) / 60,
                pointerSnapshot: ScenePointerSnapshot(normalizedPosition: CGPoint(x: -0.5 + Double(index) * 0.5, y: 0),
                    normalizedPreviousPosition: .zero, isMouseDown: false, clickPulse: 0))
        }
        // Replace both authored videos with deterministic images, then verify
        // the actual reveal pixels rather than only the resolved transforms.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func imageFile(_ name: String, _ color: NSColor) throws -> String {
            let rgb = try XCTUnwrap(color.usingColorSpace(.deviceRGB))
            let pixel: [UInt8] = [UInt8(rgb.redComponent * 255), UInt8(rgb.greenComponent * 255), UInt8(rgb.blueComponent * 255),255]
            let data = Data((0..<64).flatMap { _ in pixel })
            let image = try XCTUnwrap(CGImage(width:8,height:8,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:32,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.last.rawValue),
                provider:try XCTUnwrap(CGDataProvider(data:data as CFData)),decode:nil,shouldInterpolate:false,intent:.defaultIntent))
            let bitmap = NSBitmapImageRep(cgImage:image)
            let url = directory.appendingPathComponent(name + ".png")
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
            return url.path
        }
        runtime.values["project-user-properties"]?["newproperty12"] = .text("2")
        runtime.values["project-user-properties"]?["newproperty9"] = .text(try imageFile("background", .green))
        runtime.values["project-user-properties"]?["newproperty10"] = .text(try imageFile("reveal", .red))
        runtime.values["project-user-properties"]?["newproperty"] = .number(0)
        runtime.values["project-user-properties"]?["newproperty8"] = .bool(false)
        let customBackground = try XCTUnwrap(document.layers.first { $0.transformSource?.objectID == 154 })
        XCTAssertTrue(customBackground.isVisible(settings:settings))
        let customState = customBackground.resolvedState(at:1,settings:settings)
        XCTAssertGreaterThan(customState.size.width,100)
        XCTAssertGreaterThan(customState.opacity,0)
        XCTAssertEqual(customBackground.userTextureProperty,"newproperty9")
        XCTAssertNotNil(NSImage(contentsOfFile: try XCTUnwrap(runtime.propertyValue(named:"newproperty9")).textValue))
        let unprocessed = readBGRA(try await renderer.renderFrameForTesting(size:CGSize(width:480,height:270),elapsed:1,
            applyShaderEffects:false))
        attachPNG(frame:unprocessed,width:480,height:270,name:"Magnifier-unprocessed")
        XCTAssertGreaterThan(stride(from:0,to:unprocessed.count,by:4).filter { unprocessed[$0+1] > 180 && unprocessed[$0+2] < 80 }.count,1000,
            "Selected background must reach the compositor; origin \(customState.origin), size \(customState.size).")
        func revealPixels(_ x: Double, enabled: Bool, shape: String = "vertical") async throws -> [Int] {
            runtime.values["project-user-properties"]?["kaiguan"] = .bool(enabled)
            let pixels = readBGRA(try await renderer.renderFrameForTesting(size: CGSize(width:480,height:270), elapsed:1,
                pointerSnapshot: ScenePointerSnapshot(normalizedPosition: CGPoint(x:x,y:0),
                    normalizedPreviousPosition:.zero, isMouseDown:false, clickPulse:0)))
            attachPNG(frame:pixels,width:480,height:270,name:"Magnifier-\(shape)-\(x)-\(enabled)")
            return stride(from:0,to:pixels.count,by:4).filter { pixels[$0+2] > 180 && pixels[$0+1] < 80 && pixels[$0] < 80 }
                .map { ($0 / 4) % 480 }
        }
        let disabled = try await revealPixels(0, enabled:false)
        let left = try await revealPixels(-0.4, enabled:true)
        let right = try await revealPixels(0.4, enabled:true)
        XCTAssertLessThan(disabled.count, 100, "Disabling X-Ray must hide the custom reveal image.")
        XCTAssertGreaterThan(left.count, 1000, "The custom reveal image must be rendered in the lens.")
        XCTAssertGreaterThan(right.count, 1000)
        if !left.isEmpty && !right.isEmpty {
            XCTAssertGreaterThan(Double(right.reduce(0,+))/Double(right.count) - Double(left.reduce(0,+))/Double(left.count), 50,
                "The reveal pixels must follow the pointer.")
        }
        runtime.values["project-user-properties"]?["x"] = .bool(false)
        for shape in ["newproperty3", "newproperty6"] {
            runtime.values["project-user-properties"]?[shape] = .bool(true)
            let shapeLeft = try await revealPixels(-0.4,enabled:true,shape:shape)
            let shapeRight = try await revealPixels(0.4,enabled:true,shape:shape)
            XCTAssertGreaterThan(shapeLeft.count,1000,"\(shape) must reveal the selected image.")
            XCTAssertGreaterThan(shapeRight.count,1000)
            if !shapeLeft.isEmpty && !shapeRight.isEmpty {
                XCTAssertGreaterThan(Double(shapeRight.reduce(0,+))/Double(shapeRight.count)
                    - Double(shapeLeft.reduce(0,+))/Double(shapeLeft.count),50)
            }
            runtime.values["project-user-properties"]?[shape] = .bool(false)
        }
    }

    func testSakuraMouseEmitterLeavesParticlesAtTheirBirthPositions() async throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/2262878512")
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("scene.pkg").path) else {
            throw XCTSkip("Installed Sakura cursor particle preset is unavailable.")
        }
        let (document, _) = try await loadScene(projectURL: root)
        let system = try XCTUnwrap(document.particleSystems.first { $0.id.contains("Cherry_Blossoms_2") })
        XCTAssertNotNil(system.mouseEmitterOffset)
        let interval = 1 / (try XCTUnwrap(system.emissionRate))
        var moving = SceneParticleEmitterHistory()
        var stationary = SceneParticleEmitterHistory()
        for (time, point) in [(0.0, CGPoint.zero), (2 * interval, CGPoint(x: 200, y: 100)),
            (4 * interval, CGPoint(x: 200, y: 100))] {
            moving.record(time: time, position: point, retention: 3)
            stationary.record(time: time, position: .zero, retention: 3)
        }
        let oldMoving = system.snapshot(index: 0, time: 4 * interval, canvasSize: document.canvasSize, emitterHistory: moving)
        let oldStationary = system.snapshot(index: 0, time: 4 * interval, canvasSize: document.canvasSize, emitterHistory: stationary)
        XCTAssertEqual(oldMoving.position.x, oldStationary.position.x, accuracy: 0.001)
        XCTAssertEqual(oldMoving.position.y, oldStationary.position.y, accuracy: 0.001)
        let freshMoving = system.snapshot(index: 3, time: 4 * interval, canvasSize: document.canvasSize, emitterHistory: moving)
        let freshStationary = system.snapshot(index: 3, time: 4 * interval, canvasSize: document.canvasSize, emitterHistory: stationary)
        XCTAssertGreaterThan(freshMoving.opacity, 0)
        XCTAssertEqual(freshMoving.position.x - freshStationary.position.x, 200, accuracy: 0.001)
        XCTAssertEqual(freshMoving.position.y - freshStationary.position.y, 100, accuracy: 0.001)
        XCTAssertEqual(system.snapshot(index: 0, time: 1, canvasSize: document.canvasSize).opacity, 0,
            "A mouse emitter must not invent a stationary cluster before cursor history exists.")
        XCTAssertNil(moving.position(at: -1))
        XCTAssertEqual(moving.position(at: interval)?.x, 100)
    }

    func testZeroTwoParallaxRespondsToPointerAndLiveToggle() async throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/2262878512")
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("scene.pkg").path) else {
            throw XCTSkip("Installed Zero Two scene is unavailable.")
        }
        let (document, settings) = try await loadScene(projectURL: root)
        let runtime = try XCTUnwrap(settings.scriptRuntime)
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        func frame(_ x: Double) async throws -> [UInt8] {
            readBGRA(try await renderer.renderFrameForTesting(size: CGSize(width: 480, height: 270),
                elapsed: 2, pointerSnapshot: ScenePointerSnapshot(normalizedPosition: CGPoint(x: x, y: 0),
                    normalizedPreviousPosition: .zero, isMouseDown: false, clickPulse: 0)))
        }
        runtime.values["project-user-properties"]?["parallax"] = .bool(false)
        let disabledLeft = try await frame(-1)
        let disabledRight = try await frame(1)
        XCTAssertEqual(disabledLeft, disabledRight)
        runtime.values["project-user-properties"]?["parallax"] = .bool(true)
        let left = try await frame(-1)
        let right = try await frame(1)
        XCTAssertGreaterThan(zip(left, right).filter { abs(Int($0) - Int($1)) > 5 }.count, left.count / 100,
            "Authored parallax must visibly move the layers when the pointer crosses the scene.")
        let position = document.sceneSettings.parallaxDisplacement(at: 2, settings: settings,
            pointerPosition: CGPoint(x: 1, y: 1))
        // The authored influence is 0.01; the amount of 0.5 only scales what the layers do with it.
        XCTAssertEqual(position.x, 0.01, accuracy: 0.000001)
        XCTAssertEqual(position.y, 0.01, accuracy: 0.000001)
        let offset = document.sceneSettings.parallaxOffset(depth: CGSize(width: 1, height: 1),
            canvasSize: CGSize(width: 1000, height: 1000), at: 2, settings: settings, displacement: position)
        XCTAssertEqual(offset.width, -2.5, accuracy: 0.0001)
        XCTAssertEqual(offset.height, 2.5, accuracy: 0.0001, "Layers lean away from the pointer on both axes.")
        runtime.values["project-user-properties"]?["parallax"] = .bool(false)
        let disabledAgain = try await frame(-1)
        XCTAssertEqual(disabledAgain, disabledLeft, "Disabling parallax must remove its displacement immediately.")
    }

    private func installedScene(_ id: String) async throws -> (SceneRenderDocument, SceneRenderDebugSettings) {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/" + id)
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("scene.pkg").path) else {
            throw XCTSkip("Installed scene \(id) is unavailable.")
        }
        return try await loadScene(projectURL: root)
    }

    private func pointer(_ x: Double, _ y: Double) -> ScenePointerSnapshot {
        ScenePointerSnapshot(normalizedPosition: CGPoint(x: x, y: y),
            normalizedPreviousPosition: CGPoint(x: x, y: y), isMouseDown: false, clickPulse: 0)
    }

    /// The eyes are another layer's picture blended in at a pixel offset, which used to
    /// drift with the size of the window.
    func testKilluaEyesStayInPlaceAtEveryWindowSize() async throws {
        let (document, settings) = try await installedScene("3368233298")
        var pictures: [[UInt8]] = []
        for scale in [1, 2, 4] {
            let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
            let size = CGSize(width: 640 * scale, height: 270 * scale)
            let texture = try await renderer.renderFrameForTesting(size: size, elapsed: 3)
            let frame = readBGRA(texture)
            attachPNG(frame: frame, width: texture.width, height: texture.height, name: "Killua-Eyes-\(scale)")
            var small = [UInt8](repeating: 0, count: 640 * 270 * 3)
            for y in 0..<270 {
                for x in 0..<640 {
                    for channel in 0..<3 {
                        var sum = 0
                        for dy in 0..<scale { for dx in 0..<scale {
                            sum += Int(frame[((y * scale + dy) * texture.width + x * scale + dx) * 4 + channel])
                        } }
                        small[(y * 640 + x) * 3 + channel] = UInt8(sum / (scale * scale))
                    }
                }
            }
            pictures.append(small)
        }
        func different(_ a: [UInt8], _ b: [UInt8]) -> Int {
            var count = 0
            // The face, where the eyes sit.
            for y in 60..<130 {
                for x in 285..<425 {
                    let i = (y * 640 + x) * 3
                    if (0..<3).contains(where: { abs(Int(a[i + $0]) - Int(b[i + $0])) > 60 }) { count += 1 }
                }
            }
            return count
        }
        XCTAssertLessThan(different(pictures[0], pictures[2]), 400)
        XCTAssertLessThan(different(pictures[1], pictures[2]), 400)
    }

    func testAttachedLayersAndParticlesFollowTheParallaxOfTheirRoot() async throws {
        let (car, settings) = try await installedScene("3544693546")
        let sources = Dictionary(car.layers.compactMap { layer in layer.transformSource?.objectID.map { ($0, layer) } },
            uniquingKeysWith: { first, _ in first })
        // Body, wheels and lights author no depth; the object they all hang on has 0.2.
        for id in [27, 31, 35] {
            let depth = try XCTUnwrap(sources[id]).displayedParallaxDepth(settings: settings)
            XCTAssertEqual(depth.width, 0.2, accuracy: 0.0001, "Layer \(id)")
            XCTAssertEqual(depth.height, 0, accuracy: 0.0001, "Layer \(id)")
        }
        let (bath, bathSettings) = try await installedScene("3716629627")
        XCTAssertFalse(bath.particleSystems.isEmpty)
        for system in bath.particleSystems {
            XCTAssertEqual(try XCTUnwrap(system.parallaxSource).parallaxDepth(settings: bathSettings).height, 0.56, accuracy: 0.0001)
        }
        // Negative influence turns the movement around instead of switching it off.
        let (squidward, squidwardSettings) = try await installedScene("3803547930")
        XCTAssertEqual(squidward.sceneSettings.parallaxDisplacement(at: 0, settings: squidwardSettings,
            pointerPosition: CGPoint(x: 1, y: 0)).x, -1, accuracy: 0.0001)
    }

    func testParallaxMovesTheParticlesOfAScene() async throws {
        let (scene, settings) = try await installedScene("3716629627")
        let document = SceneRenderDocument(startedAt: Date(), canvasSize: scene.canvasSize,
            backgroundColor: scene.backgroundColor, sceneSettings: scene.sceneSettings,
            cameraTransforms: scene.cameraTransforms, perspectiveFocalLength: scene.perspectiveFocalLength,
            layers: [], particleSystems: scene.particleSystems, objectCount: 0, particleCount: 0,
            effectCount: 0, soundCount: 0, diagnostics: scene.diagnostics)
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        func middle(_ y: Double) async throws -> Double {
            var texture: MTLTexture?
            for _ in 0..<2 {
                texture = try await renderer.renderFrameForTesting(size: CGSize(width: 480, height: 270), elapsed: 4,
                    pointerSnapshot: pointer(0, y))
            }
            let pixels = readBGRA(try XCTUnwrap(texture))
            let backdrop = pixels[0]
            var weight = 0.0, total = 0.0
            for i in stride(from: 0, to: pixels.count, by: 4) {
                let value = abs(Double(pixels[i]) - Double(backdrop))
                weight += value; total += value * Double(i / 4 / 480)
            }
            XCTAssertGreaterThan(weight, 100)
            return total / max(1, weight)
        }
        let up = try await middle(0.5), down = try await middle(-0.5)
        XCTAssertGreaterThan(up - down, 3, "Particles must lean away from the pointer with the layers.")
    }

    func testInstalledPointerScenesRespondAtDesktopSize() async throws {
        for (id, x) in [("2262867800", 0.35), ("2820157916", 0.25), ("3731203581", 0.8), ("3803547930", 0.8), ("3544693546", 0.8)] {
            let (document, settings) = try await installedScene(id)
            if id == "2820157916" {
                // Every picture is on by default and the last one covers the X-ray layer.
                for name in ["nsfw", "sfwversion2", "nsfwversion1", "nsfwversion2"] {
                    settings.scriptRuntime?.values["project-user-properties"]?[name] = .bool(false)
                }
            }
            let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
            var frames: [[UInt8]] = []
            for side in [-x, x] {
                // Two steps with time between them let a delayed camera catch up.
                var texture: MTLTexture?
                for _ in 0..<2 {
                    texture = try await renderer.renderFrameForTesting(size: CGSize(width: 1512, height: 982),
                        elapsed: 3, pointerSnapshot: pointer(side, 0.2))
                }
                let result = try XCTUnwrap(texture)
                let frame = readBGRA(result)
                attachPNG(frame: frame, width: result.width, height: result.height, name: "Pointer-\(id)-\(side)")
                frames.append(frame)
            }
            let changed = stride(from: 0, to: frames[0].count, by: 4).filter { i in
                (0..<3).contains { abs(Int(frames[0][i + $0]) - Int(frames[1][i + $0])) > 6 }
            }.count
            print("POINTER \(id) changed \(changed)")
            XCTAssertGreaterThan(changed, 1512 * 982 / 500, "\(id) must react to the pointer.")
        }
    }

    /// Wallpapers reuse property names such as `newproperty`, and the desktop keeps one runtime.
    func testPropertyValuesBelongToOneWallpaperAndAreSaved() throws {
        let suite = "WallpaperSiliconTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func controls(_ value: Double) -> [SceneScriptControlGroup] {
            [SceneScriptControlGroup(id: "project-user-properties", title: "Properties", target: "", kind: "project",
                properties: [SceneScriptProperty(name: "newproperty", label: "Size",
                    kind: .slider(min: 0, max: 100, integer: false), defaultValue: .number(value))])]
        }
        let runtime = SceneScriptRuntime()
        runtime.valueStore = defaults
        runtime.configure(controls: controls(28), project: "magnifier")
        runtime.values["project-user-properties"]?["newproperty"] = .number(40)
        runtime.configure(controls: controls(0.5), project: "xray")
        XCTAssertEqual(runtime.propertyValue(named: "newproperty"), .number(0.5))
        runtime.configure(controls: controls(28), project: "magnifier")
        XCTAssertEqual(runtime.propertyValue(named: "newproperty"), .number(40), "The choice comes back with its wallpaper.")
        let other = SceneScriptRuntime()
        other.valueStore = defaults
        other.configure(controls: controls(28), project: "magnifier")
        XCTAssertEqual(other.propertyValue(named: "newproperty"), .number(40), "The choice survives a restart.")
        other.values["project-user-properties"]?["newproperty"] = .number(12)
        XCTAssertEqual(runtime.propertyValue(named: "newproperty"), .number(12), "Preview and desktop stay in step.")
        runtime.resetControlValues()
        XCTAssertEqual(other.propertyValue(named: "newproperty"), .number(28))
        XCTAssertNil(defaults.data(forKey: "sceneProperties.magnifier"))
    }

    func testXRayLensSitsUnderThePointerWithParallax() async throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/")
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("2820157916/scene.pkg").path) else {
            throw XCTSkip("Installed X-ray scene is unavailable.")
        }
        // Coming from the magnifier on the same runtime, as on the desktop.
        let runtime = SceneScriptRuntime()
        var document: SceneRenderDocument?
        for id in ["3257420414", "2820157916"] {
            let model = SceneWallpaperModel()
            await model.load(project: try WallpaperProjectLoader.loadProject(at: root.appendingPathComponent(id)),
                textureSelectionMode: .automatic, scriptRuntime: runtime, audioSettings: SceneAudioSettings())
            if case .loaded(let loaded) = model.state { document = loaded }
        }
        let scene = try XCTUnwrap(document)
        for name in ["nsfw", "sfwversion2", "nsfwversion1", "nsfwversion2"] {
            runtime.values["project-user-properties"]?[name] = .bool(false)
        }
        XCTAssertEqual(runtime.propertyValue(named: "newproperty"), .number(0.5))
        let width = 756, height = 491
        var report: [String] = []
        for strength in [1.0, 1.67] {
            let properties = SceneWallpaperPropertySettings.default
            let settings = fixtureSettings(scriptRuntime: runtime, properties: properties, parallaxStrength: strength)
            for spot in [CGPoint(x: -0.3, y: 0), CGPoint(x: 0.3, y: 0), CGPoint(x: 0, y: 0.5), CGPoint(x: 0, y: -0.5)] {
                var frames: [[UInt8]] = []
                for size in [0.0, 0.5] {
                    runtime.values["project-user-properties"]?["newproperty"] = .number(size)
                    let renderer = MetalSceneCanvasView.Coordinator(document: scene, settings: settings)
                    frames.append(readBGRA(try await renderer.renderFrameForTesting(size: CGSize(width: width, height: height),
                        elapsed: 3, pointerSnapshot: pointer(spot.x, spot.y))))
                }
                var weight = 0.0, sx = 0.0, sy = 0.0, count = 0, farthest = 0.0
                let px = (spot.x + 1) / 2 * Double(width), py = (1 - spot.y) / 2 * Double(height)
                for i in stride(from: 0, to: frames[0].count, by: 4) {
                    let d = (0..<3).map { abs(Double(frames[0][i + $0]) - Double(frames[1][i + $0])) }.max() ?? 0
                    guard d > 8 else { continue }
                    let x = Double(i / 4 % width), y = Double(i / 4 / width)
                    weight += d; sx += d * x; sy += d * y; count += 1
                    farthest = max(farthest, hypot(x - px, y - py))
                }
                report.append(String(format: "strength %.2f pointer %.0f,%.0f changed %d centre %.0f,%.0f farthest %.0f",
                    strength, px, py, count, sx / max(1, weight), sy / max(1, weight), farthest))
                XCTAssertGreaterThan(count, 50, report.last ?? "")
                XCTAssertLessThan(farthest, 230, report.last ?? "")
            }
        }
        add(XCTAttachment(string: report.joined(separator: "\n")))
    }

    func testParticleFlockingNoiseAndRopeTrails() throws {
        let calm = SceneParticleForceState(seed: 1, age: 1, position: SIMD2(10, 0), velocity: SIMD2(0, 100))
        let flock = SceneParticleForce.boids(neighborhood: 50, separation: 0, cohesion: 2, alignment: 3)
        XCTAssertEqual(flock.acceleration(position: .zero, time: 0, seed: 0, pointer: nil, neighbors: [calm]), SIMD2(20, 300))
        let distant = SceneParticleForceState(seed: 1, age: 1, position: SIMD2(80, 0), velocity: .zero)
        XCTAssertEqual(flock.acceleration(position: .zero, time: 0, seed: 0, pointer: nil, neighbors: [distant]), .zero)
        let remap = SceneParticleVelocityRemap.velocity(from: SIMD2(-100, 50), to: SIMD2(100, 500), inputScale: 10)
        let samples = (0..<40).map { remap.apply(to: .zero, progress: Double($0) / 40, seed: 5) }
        XCTAssertTrue(samples.allSatisfy { abs($0.x) <= 100 && $0.y >= 50 && $0.y <= 500 })
        XCTAssertGreaterThan(try XCTUnwrap(samples.map(\.y).max()) - (try XCTUnwrap(samples.map(\.y).min())), 50)
        let pause = SceneParticleVelocityRemap.speed(from: -5, to: 0, inputScale: 1)
        XCTAssertEqual(pause.apply(to: SIMD2(0, 100), progress: 0.5, seed: 2), .zero)
    }

    func testDrippingWaterDrawsRopeTrails() async throws {
        let (document, _) = try await installedScene("3716629627")
        let drops = try XCTUnwrap(document.particleSystems.first { $0.renderMode == .ropeTrail })
        XCTAssertEqual(drops.ropeTrail.segments, 6)
        XCTAssertEqual(drops.ropeTrail.duration, 0.5, accuracy: 0.0001)
        XCTAssertTrue(drops.ropeTrail.fadesOpacity)
        let history = SceneParticleTrailHistory(), cache = SceneParticleForceCache()
        var longest: [SceneParticleSnapshot] = []
        for frame in 0..<120 {
            let time = Double(frame) / 60
            let drop = drops.snapshot(index: 0, time: time, canvasSize: document.canvasSize, cache: cache)
            let links = history.links(system: drops, index: 0, newest: drop, time: time)
            func length(_ path: [SceneParticleSnapshot]) -> Double { (path.first?.position.y ?? 0) - (path.last?.position.y ?? 0) }
            if length(links) > length(longest) { longest = links }
        }
        XCTAssertEqual(longest.count, 7)
        let first = try XCTUnwrap(longest.first), last = try XCTUnwrap(longest.last)
        XCTAssertGreaterThan(first.position.y, last.position.y, "The trail stays above a falling drop.")
        XCTAssertEqual(last.opacity, 0, accuracy: 0.0001)
        XCTAssertFalse(document.diagnostics.entries.contains { $0.message.contains("not simulated yet") },
            document.diagnostics.entries.map(\.message).filter { $0.contains("not simulated") }.joined())
    }

    /// Clear water shows what is behind it: moved by its normal map, without dark edges.
    func testRefractiveParticlesBendTheBackgroundWithoutDarkEdges() async throws {
        func image(_ size: Int, _ pixel: (Int, Int) -> [UInt8]) throws -> NSImage {
            var bytes: [UInt8] = []
            for y in 0..<size { for x in 0..<size { bytes += pixel(x, y) } }
            let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
            let cg = try XCTUnwrap(CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
                decode: nil, shouldInterpolate: true, intent: .defaultIntent))
            return NSImage(cgImage: cg, size: CGSize(width: size, height: size))
        }
        let white = ParticleColor(red: 1, green: 1, blue: 1, alpha: 1)
        func render(sprite: NSImage, amount: Double, backdrop: NSImage) async throws -> [UInt8] {
            // Packed as in the engine's normal maps: x in alpha, y in green, strength in red. This one points up.
            let packed = try image(8) { _, _ in [255, 255, 0, 128] }
            let normal = try XCTUnwrap(SceneWallpaperModel.canonicalParticleNormal(packed, format: "dxt5n"))
            let system = SceneParticleSystem(id: "water", origin: CGPoint(x: 32, y: 32),
                zIndex: 1, style: .generic, maxCount: 1, lifeRange: 100...100, sizeRange: 32...32,
                velocityMin: .zero, velocityMax: .zero, gravity: .zero, emitterShape: .box,
                emitterSize: .zero, colorMin: white, colorMax: white, fadeIn: 0, fadeOut: 0,
                opacity: 1, prewarmTime: 0, sizeChange: nil, oscillationMask: .zero,
                oscillationScaleRange: 0...0, oscillationFrequencyRange: 0...0, seed: 1,
                spriteFrames: [sprite], spriteAspectRatio: 1, renderMode: .sprite, additiveBlending: false,
                trailLength: 1, rotationRange: 0...0, angularVelocityRange: 0...0,
                refraction: SceneParticleRefraction(normalFrames: [normal], amount: amount))
            let size = CGSize(width: 64, height: 64)
            let document = SceneRenderDocument(startedAt: Date(), canvasSize: size,
                backgroundColor: .black, sceneSettings: SceneSceneSettings(), cameraTransforms: nil,
                perspectiveFocalLength: 1000,
                layers: [fixtureLayer(content: .image(backdrop), blend: .normal, size: size)],
                particleSystems: [system], objectCount: 2, particleCount: 1, effectCount: 0, soundCount: 0,
                diagnostics: ScenePlayerDiagnostics())
            let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: fixtureSettings())
            return readBGRA(try await renderer.renderFrameForTesting(size: size, elapsed: 1))
        }
        let ramp = try image(64) { _, y in [UInt8(240 - y * 3), UInt8(240 - y * 3), UInt8(240 - y * 3), 255] }
        let solid = try image(8) { _, _ in [255, 255, 255, 255] }
        let bent = try await render(sprite: solid, amount: 0.125, backdrop: ramp)
        XCTAssertEqual(Int(bent[(32 * 64 + 32) * 4]), 240 - 40 * 3, accuracy: 4,
            "A normal that points up shows the background below it, an eighth of the picture away.")
        XCTAssertEqual(Int(bent[(32 * 64 + 4) * 4]), 240 - 32 * 3, accuracy: 2, "Outside the drop nothing moves.")

        let gray = try image(64) { _, _ in [128, 128, 128, 255] }
        let drop = try image(8) { x, y in [255, 255, 255, (2...5).contains(x) && (2...5).contains(y) ? 255 : 0] }
        let edges = try await render(sprite: drop, amount: 0, backdrop: gray)
        let darkest = stride(from: 0, to: edges.count, by: 4).map { edges[$0] }.min() ?? 0
        XCTAssertGreaterThanOrEqual(darkest, 126, "A clear drop has no dark outline.")
    }

    func testZeroTwoToolsChangeRenderedColorAndHairLive() async throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/2262878512")
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("scene.pkg").path) else {
            throw XCTSkip("Installed Zero Two scene is unavailable.")
        }
        let (document, settings) = try await loadScene(projectURL: root)
        let runtime = try XCTUnwrap(settings.scriptRuntime)
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        let size = CGSize(width: 480, height: 270)
        func frame() async throws -> [UInt8] {
            readBGRA(try await renderer.renderFrameForTesting(size: size, elapsed: 2))
        }
        runtime.values["project-user-properties"]?["zerotwocoloralpha"] = .number(0)
        let baseline = try await frame()
        runtime.values["project-user-properties"]?["zerotwocolor"] = .text("0 1 0")
        let transparentTint = try await frame()
        XCTAssertEqual(baseline, transparentTint, "Changing tint at alpha zero must not recolor the character.")
        runtime.values["project-user-properties"]?["zerotwocoloralpha"] = .number(1)
        let tinted = try await frame()
        XCTAssertGreaterThan(zip(baseline, tinted).filter { abs(Int($0) - Int($1)) > 10 }.count,
            baseline.count / 100, "Color alpha must affect rendered pixels immediately.")
        runtime.values["project-user-properties"]?["zerotwocoloralpha"] = .number(0)
        runtime.values["project-user-properties"]?["hair"] = .number(0)
        let stillHair = try await frame()
        runtime.values["project-user-properties"]?["hair"] = .number(9)
        let movingHair = try await frame()
        XCTAssertGreaterThan(zip(stillHair, movingHair).filter { abs(Int($0) - Int($1)) > 5 }.count,
            20, "Hair physics must change the authored deformation without reloading the scene.")
    }

    func testKilluaMotionUsesFullSineCycleAndRepeatingNormalMaps() async throws {
        let (document, _) = try await loadScene(projectURL: killuaProjectURL())
        let passes = document.layers.flatMap(\.effects).flatMap(\.shaderPasses)
        let shakes = passes.filter { $0.shaderName == "effects/shake" }
        XCTAssertFalse(shakes.isEmpty)
        for pass in shakes {
            XCTAssertTrue(pass.preprocessedSources[.fragment]?.contains("#define M_PI_2 6.28318530718") ?? false)
        }
        let ripples = passes.filter { $0.shaderName == "effects/waterripple" }
        XCTAssertFalse(ripples.isEmpty)
        for pass in ripples {
            let flags = try XCTUnwrap(pass.textureFlagsByIndex[2], "Normal map sampler flags missing.")
            XCTAssertEqual(flags & 2, 0, "The authored normal map must repeat rather than clamp.")
        }
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: fixtureSettings(showParticles: false))
        let size = CGSize(width: 640, height: 270)
        let boundary = Double.pi / 3 // Where the incorrect PI/2 constant reset speed=1.5.
        let before = readBGRA(try await renderer.renderFrameForTesting(size: size, elapsed: boundary - 0.001))
        let after = readBGRA(try await renderer.renderFrameForTesting(size: size, elapsed: boundary + 0.001))
        let averageChange = zip(before, after).reduce(0.0) { $0 + Double(abs(Int($1.0) - Int($1.1))) } / Double(before.count)
        XCTAssertLessThan(averageChange, 1, "Breathing snaps across the former broken loop boundary.")
        let first = readBGRA(try await renderer.renderFrameForTesting(size: size, elapsed: 2))
        let laterTexture = try await renderer.renderFrameForTesting(size: size, elapsed: 20)
        let later = readBGRA(laterTexture)
        let changed = zip(first, later).filter { abs(Int($0.0) - Int($0.1)) > 5 }.count
        XCTAssertGreaterThan(changed, first.count / 100, "The scene's deformation must keep moving after the first texture tile.")
        attachPNG(frame: later, width: laterTexture.width, height: laterTexture.height, name: "Killua-authored-motion-20s")
    }

    func testLayerBlendModesRespectAlphaAndAuthoredComposition() async throws {
        let settings = fixtureSettings()
        let samples: [(BlendMode, [Int])] = [
            (.normal, [128, 77, 128]),
            (.plusLighter, [153, 128, 204]),
            (.multiply, [46, 61, 107]),
            (.screen, [133, 117, 173]),
        ]
        let rgba = Data([204, 51, 102, 128])
        let provider = try XCTUnwrap(CGDataProvider(data: rgba as CFData))
        let cgImage = try XCTUnwrap(CGImage(width: 1, height: 1, bitsPerComponent: 8,
            bitsPerPixel: 32, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        for (mode, expectedRGB) in samples {
            let layer = fixtureLayer(content: .image(NSImage(cgImage: cgImage,
                size: CGSize(width: 8, height: 8))), blend: mode)
            let renderer = MetalSceneCanvasView.Coordinator(
                document: fixtureDocument(layer: layer), settings: settings)
            let texture = try await renderer.renderFrameForTesting(size: CGSize(width: 8, height: 8))
            let frame = readBGRA(texture)
            let offset = (4 * 8 + 4) * 4
            for channel in 0..<3 {
                XCTAssertEqual(Int(frame[offset + 2 - channel]), expectedRGB[channel], accuracy: 3,
                    "Incorrect \(mode) composition channel \(channel).")
            }
        }
    }

    func testTextLayersRenderVisibleGlyphsInMetal() async throws {
        let settings = fixtureSettings()
        let text = SceneTextContent(value: "Wallpaper", pointSize: 8)
        let layer = fixtureLayer(content: .text(text), blend: .normal,
            size: CGSize(width: 256, height: 64))
        let renderer = MetalSceneCanvasView.Coordinator(document: fixtureDocument(layer: layer,
            size: CGSize(width: 256, height: 64), background: .black), settings: settings)
        let texture = try await renderer.renderFrameForTesting(size: CGSize(width: 256, height: 64))
        assertVisibleFrame(readBGRA(texture), texture: texture)
    }

    func testTextVisualizersExecuteShadersInsteadOfShowingEditorLabels() async throws {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Steam/steamapps/workshop/content/431960/3579005074")
        let (document, settings) = try await loadScene(projectURL: url)
        let layer = try XCTUnwrap(document.layers.first { $0.id == "329-text" })
        XCTAssertFalse(layer.rasterizedEffects(showEffectOverlays: true, settings: settings).isEmpty)
        let isolated = fixtureDocument(layer: layer, size: document.canvasSize, background: .black)
        let renderer = MetalSceneCanvasView.Coordinator(document: isolated, settings: settings)
        let size = CGSize(width: 960, height: 540)
        let before = readBGRA(try await renderer.renderFrameForTesting(size: size, applyShaderEffects: false))
        let after = readBGRA(try await renderer.renderFrameForTesting(size: size))
        func whitePixels(_ pixels: [UInt8]) -> Int {
            stride(from: 0, to: pixels.count, by: 4).filter {
                pixels[$0] > 180 && pixels[$0 + 1] > 180 && pixels[$0 + 2] > 180
            }.count
        }
        XCTAssertGreaterThan(whitePixels(before), 10, "The unprocessed source contains the editor label.")
        XCTAssertLessThan(whitePixels(after), whitePixels(before) / 2,
            "The visualizer must generate its output rather than display the source glyphs.")
    }

    func testViewportCoverPreservesAspectRatioAndFitLeavesMargins() async throws {
        let image = NSImage(size: CGSize(width: 16, height: 8), flipped: false) { rect in
            NSColor.white.setFill(); rect.fill(); return true
        }
        let layer = fixtureLayer(content: .image(image), blend: .normal,
            size: CGSize(width: 16, height: 8))
        for (mode, shouldFill) in [(SceneWallpaperScaleMode.cover, true), (.fill, false)] {
            let properties = SceneWallpaperPropertySettings(schemeColor: .white,
                scaleMode: mode, position: 50, flipHorizontally: false,
                imageFilter: .none, showColorOptions: false)
            let renderer = MetalSceneCanvasView.Coordinator(document: fixtureDocument(layer: layer,
                size: CGSize(width: 16, height: 8), background: .black),
                settings: fixtureSettings(properties: properties))
            let texture = try await renderer.renderFrameForTesting(size: CGSize(width: 16, height: 16))
            let frame = readBGRA(texture)
            XCTAssertEqual(Int(frame[(1 * 16 + 8) * 4]), shouldFill ? 255 : 0, accuracy: 2)
            XCTAssertEqual(Int(frame[(8 * 16 + 8) * 4]), 255, accuracy: 2)
        }
    }

    func testLayerTintAndMaskAreAppliedToComposition() async throws {
        let image = NSImage(size: CGSize(width: 8, height: 8), flipped: false) { rect in
            NSColor.white.setFill(); rect.fill(); return true
        }
        let mask = NSImage(size: CGSize(width: 8, height: 8), flipped: false) { rect in
            NSColor.black.setFill(); rect.fill(); return true
        }
        for (maskImage, expectedRGB) in [(Optional<NSImage>.none, [255, 0, 0]), (Optional(mask), [0, 0, 0])] {
            let layer = fixtureLayer(content: .image(image), blend: .normal, tint: Color(.sRGB, red: 1, green: 0, blue: 0, opacity: 1), mask: maskImage)
            let renderer = MetalSceneCanvasView.Coordinator(document: fixtureDocument(layer: layer,
                background: .black), settings: fixtureSettings())
            let texture = try await renderer.renderFrameForTesting(size: CGSize(width: 8, height: 8))
            let frame = readBGRA(texture)
            for channel in 0..<3 {
                XCTAssertEqual(Int(frame[(4 * 8 + 4) * 4 + 2 - channel]), expectedRGB[channel], accuracy: 2)
            }
        }
    }

    func testWaterParticlesUseRefractionWithoutRectangularTint() async throws {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/3324051356")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("Rain workshop fixture is unavailable")
        }
        let (scene, settings) = try await loadScene(projectURL: url)
        let fullRenderer = MetalSceneCanvasView.Coordinator(document: scene, settings: settings)
        let fullFrame = try await fullRenderer.renderFrameForTesting(
            size: CGSize(width: 432, height: 768), elapsed: 20)
        attachPNG(frame: readBGRA(fullFrame), width: 432, height: 768, name: "Rain-Refractive-Particles")
        var drops = try XCTUnwrap(scene.particleSystems.first { $0.id.contains("2587") })
        XCTAssertEqual(drops.lifeRange.lowerBound, 2, accuracy: 0.001)
        XCTAssertEqual(drops.lifeRange.upperBound, 6, accuracy: 0.001)
        let runtime = try XCTUnwrap(settings.scriptRuntime)
        runtime.values["project-user-properties"]?["dropsonscreenenabled"] = .bool(true)
        XCTAssertTrue(drops.isVisible(settings: settings))
        let enabled = try await fullRenderer.renderFrameForTesting(
            size: CGSize(width: 432, height: 768), elapsed: 20)
        let enabledPixels = readBGRA(enabled)
        runtime.values["project-user-properties"]?["dropsonscreenenabled"] = .bool(false)
        XCTAssertFalse(drops.isVisible(settings: settings))
        let disabled = try await fullRenderer.renderFrameForTesting(
            size: CGSize(width: 432, height: 768), elapsed: 20)
        let disabledPixels = readBGRA(disabled)
        attachPNG(frame: enabledPixels, width: 432, height: 768, name: "Rain-Drops-Enabled")
        attachPNG(frame: disabledPixels, width: 432, height: 768, name: "Rain-Drops-Disabled")
        XCTAssertGreaterThan(zip(enabledPixels, disabledPixels).filter { abs(Int($0) - Int($1)) > 3 }.count, 100,
            "The drops toggle must visibly change the refractive water particles")
        let refraction = try XCTUnwrap(drops.refraction)
        XCTAssertFalse(refraction.normalFrames.isEmpty)
        XCTAssertEqual(refraction.normalFrames.count, drops.spriteFrames.count)
        XCTAssertEqual(drops.colorMin.red, 1, accuracy: 0.001)
        XCTAssertEqual(drops.colorMin.green, 1, accuracy: 0.001)
        for (name, image) in [("Water-Normal", refraction.normalFrames[0]), ("Water-Albedo", drops.spriteFrames[0])] {
            if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: UTType.png.identifier)
                attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
            }
        }
        drops.visibilityBinding = nil
        drops.refraction = SceneParticleRefraction(normalFrames: refraction.normalFrames, amount: 0)
        let background = Color(.sRGB, red: 0.2, green: 0.4, blue: 0.6, opacity: 1)
        func document(_ systems: [SceneParticleSystem]) -> SceneRenderDocument {
            SceneRenderDocument(startedAt: Date(), canvasSize: scene.canvasSize,
                backgroundColor: background, sceneSettings: SceneSceneSettings(), cameraTransforms: nil,
                perspectiveFocalLength: 1000, layers: [], particleSystems: systems, objectCount: 1,
                particleCount: systems.count, effectCount: 0, soundCount: 0,
                diagnostics: ScenePlayerDiagnostics())
        }
        // Isolate the toggle from time-dependent VHS/noise and other particle systems.
        let backdrop = fixtureLayer(content: try XCTUnwrap(scene.layers.first).content,
            blend: .normal, size: scene.canvasSize)
        func isolated() -> SceneRenderDocument {
            SceneRenderDocument(startedAt: Date(), canvasSize: scene.canvasSize,
                backgroundColor: background, sceneSettings: SceneSceneSettings(), cameraTransforms: nil,
                perspectiveFocalLength: 1000, layers: [backdrop], particleSystems: [drops], objectCount: 2,
                particleCount: 1, effectCount: 0, soundCount: 0, diagnostics: ScenePlayerDiagnostics())
        }
        drops.refraction = refraction
        drops.visibilityBinding = scene.particleSystems.first { $0.id.contains("2587") }?.visibilityBinding
        let isolatedRenderer = MetalSceneCanvasView.Coordinator(document: isolated(), settings: settings)
        runtime.values["project-user-properties"]?["dropsonscreenenabled"] = .bool(true)
        let isolatedOn = readBGRA(try await isolatedRenderer.renderFrameForTesting(
            size: CGSize(width: 432, height: 768), elapsed: 20))
        runtime.values["project-user-properties"]?["dropsonscreenenabled"] = .bool(false)
        let isolatedOff = readBGRA(try await isolatedRenderer.renderFrameForTesting(
            size: CGSize(width: 432, height: 768), elapsed: 20))
        attachPNG(frame: isolatedOn, width: 432, height: 768, name: "Isolated-Drops-On")
        attachPNG(frame: isolatedOff, width: 432, height: 768, name: "Isolated-Drops-Off")
        let deltaCount = zip(isolatedOn, isolatedOff).filter { abs(Int($0) - Int($1)) > 3 }.count
        let active = (0..<drops.maxCount).map { drops.snapshot(index: $0, time: 20, canvasSize: scene.canvasSize) }.filter { $0.opacity > 0 }
        let report = XCTAttachment(string: "amount=\(refraction.amount) count=\(drops.maxCount) active=\(active.count) size=\(drops.sizeRange) frames=\(refraction.normalFrames.count) changedChannels=\(deltaCount) origins=\(active.prefix(5).map { $0.position })")
        report.name = "Water-Toggle-Measurements"; report.lifetime = .keepAlways; add(report)
        XCTAssertGreaterThan(zip(isolatedOn, isolatedOff).filter { abs(Int($0) - Int($1)) > 3 }.count, 100)
        drops.visibilityBinding = nil
        drops.refraction = SceneParticleRefraction(normalFrames: refraction.normalFrames, amount: 0)
        let size = CGSize(width: 216, height: 384)
        let baseline = try await MetalSceneCanvasView.Coordinator(document: document([]),
            settings: fixtureSettings()).renderFrameForTesting(size: size, elapsed: 20)
        let rendered = try await MetalSceneCanvasView.Coordinator(document: document([drops]),
            settings: fixtureSettings()).renderFrameForTesting(size: size, elapsed: 20)
        let expected = readBGRA(baseline), actual = readBGRA(rendered)
        XCTAssertEqual(expected.count, actual.count)
        let maximumDifference = zip(expected, actual).map { abs(Int($0) - Int($1)) }.max() ?? 0
        XCTAssertLessThanOrEqual(maximumDifference, 2,
            "A neutral water sprite with no distortion must not paint a rectangle over the scene")
    }

    func testParticlesRenderAndHonorVisibilityToggle() async throws {
        let color = ParticleColor(red: 1, green: 1, blue: 1, alpha: 1)
        var system = SceneParticleSystem(id: "fixture-particles", origin: CGPoint(x: 32, y: 32),
            zIndex: 1, style: .generic, maxCount: 1, lifeRange: 100...100, sizeRange: 16...16,
            velocityMin: .zero, velocityMax: .zero, gravity: .zero, emitterShape: .box,
            emitterSize: .zero, colorMin: color, colorMax: color, fadeIn: 0, fadeOut: 0,
            opacity: 1, prewarmTime: 0, sizeChange: nil, oscillationMask: .zero,
            oscillationScaleRange: 0...0, oscillationFrequencyRange: 0...0, seed: 1,
            spriteFrames: [], spriteAspectRatio: 1, renderMode: .sprite, additiveBlending: false,
            trailLength: 1, rotationRange: 0...0, angularVelocityRange: 0...0)
        let hidden = SceneVisibilityBinding(value: .object(["user": .string("hide-particles"), "value": .bool(false)]))
        for (visible, binding, expected) in [(true, Optional<SceneVisibilityBinding>.none, 255),
            (false, nil, 0), (true, hidden, 0)] {
            system.visibilityBinding = binding
            let document = SceneRenderDocument(startedAt: Date(), canvasSize: CGSize(width: 64, height: 64),
            backgroundColor: .black, sceneSettings: SceneSceneSettings(), cameraTransforms: nil,
            perspectiveFocalLength: 1000, layers: [], particleSystems: [system], objectCount: 1,
            particleCount: 1, effectCount: 0, soundCount: 0, diagnostics: ScenePlayerDiagnostics())
            let renderer = MetalSceneCanvasView.Coordinator(document: document,
                settings: fixtureSettings(showParticles: visible))
            let texture = try await renderer.renderFrameForTesting(size: CGSize(width: 64, height: 64), elapsed: 1)
            let frame = readBGRA(texture)
            XCTAssertEqual(Int(frame[(32 * 64 + 32) * 4]), expected, accuracy: 2)
        }
    }

    private func solidImage(red: Double, green: Double, blue: Double) throws -> NSImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [red, green, blue, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return NSImage(cgImage: try XCTUnwrap(context.makeImage()), size: CGSize(width: 8, height: 8))
    }

    func testLayerColorBlendModesMatchWallpaperEngineFormulas() async throws {
        let image = try solidImage(red: 0.8, green: 0.4, blue: 0.2)
        let base = [0.2, 0.4, 0.6], blend = [0.8, 0.4, 0.2]
        let peak = 0.6
        let formulas: [(Int, (Double, Double) -> Double)] = [
            (1, { min($0, $1) }), (2, { $0 * $1 }), (6, { max($0, $1) }), (7, { 1 - (1 - $0) * (1 - $1) }),
            (9, { min(1, $0 + $1) }),
            (11, { $0 < 0.5 ? 2 * $0 * $1 : 1 - 2 * (1 - $0) * (1 - $1) }),
            (13, { $1 < 0.5 ? 2 * $0 * $1 : 1 - 2 * (1 - $0) * (1 - $1) }),
            (18, { abs($0 - $1) }), (24, { ($0 + $1) / 2 }), (30, { _, b in peak * b }),
            (31, { min(1, $0 + $1) }), (32, { $0 + $0 * $1 }),
        ]
        for (mode, formula) in formulas {
            var layer = fixtureLayer(content: .image(image), blend: .normal)
            layer.colorBlendMode = mode
            let renderer = MetalSceneCanvasView.Coordinator(document: fixtureDocument(layer: layer), settings: fixtureSettings())
            let pixels = readBGRA(try await renderer.renderFrameForTesting(size: CGSize(width: 8, height: 8), elapsed: 0))
            let offset = (4 * 8 + 4) * 4
            for channel in 0..<3 {
                XCTAssertEqual(Double(pixels[offset + 2 - channel]) / 255, formula(base[channel], blend[channel]),
                    accuracy: 0.02, "mode \(mode), channel \(channel)")
            }
        }
    }

    func testPositiveLayerAnglesTurnCounterClockwise() async throws {
        let layer = fixtureLayer(content: .image(try solidImage(red: 1, green: 1, blue: 1)), blend: .normal,
            size: CGSize(width: 64, height: 64), layerSize: CGSize(width: 60, height: 8), rotation: .pi / 4)
        let document = fixtureDocument(layer: layer, size: CGSize(width: 64, height: 64), background: .black)
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: fixtureSettings())
        let pixels = readBGRA(try await renderer.renderFrameForTesting(size: CGSize(width: 64, height: 64), elapsed: 0))
        XCTAssertGreaterThan(pixels[(18 * 64 + 46) * 4], 200, "upper right")
        XCTAssertLessThan(pixels[(46 * 64 + 46) * 4], 20, "lower right")
    }

    func testParticleOperatorsFollowAuthoredMotion() {
        let canvas = CGSize(width: 64, height: 64)
        var system = particlePhysicsFixture()
        system.emissionRate = 1
        system.drag = 2
        let dragged = system.snapshot(index: 0, time: 1, canvasSize: canvas)
        XCTAssertEqual(dragged.position.x, 32 + 100 * (1 - exp(-2)) / 2, accuracy: 0.001)
        XCTAssertEqual(dragged.velocity.dx, 100 * exp(-2), accuracy: 0.001)

        system.moves = false
        XCTAssertEqual(system.snapshot(index: 0, time: 1, canvasSize: canvas).position.x, 32, accuracy: 0.001,
            "Velocity has no effect without a movement operator.")

        system.moves = true; system.drag = 0
        system.transformRotation = .pi / 2
        system.transformScale = CGSize(width: 0.5, height: 1)
        let turned = system.snapshot(index: 0, time: 1, canvasSize: canvas)
        XCTAssertEqual(turned.position.x, 32, accuracy: 0.001)
        XCTAssertEqual(turned.position.y, 82, accuracy: 0.001, "The object's rotation and scale carry its particles.")
        XCTAssertEqual(turned.size.width, 10, accuracy: 0.001)

        system.alphaRamps = [SceneParticleRamp(start: 1, end: 0, startTime: 0, endTime: 1)]
        XCTAssertEqual(system.snapshot(index: 0, time: 0.5, canvasSize: canvas).opacity, 0.75, accuracy: 0.001)
    }

    func testParticleBurstEmitsOnceAndForcesAreFrameRateIndependent() {
        let canvas = CGSize(width: 64, height: 64)
        var burst = particlePhysicsFixture()
        burst.emissionRate = 0
        burst.burstCount = 2
        func alive(_ time: Double) -> Int {
            (0..<burst.maxCount).filter { burst.snapshot(index: $0, time: time, canvasSize: canvas).size.width > 0 }.count
        }
        XCTAssertEqual(alive(0.5), 2)
        XCTAssertEqual(alive(2.5), 0, "A burst must not repeat.")

        var pulled = particlePhysicsFixture()
        pulled.emissionRate = 1
        pulled.forces = [.attract(center: .zero, followsPointer: false, strength: 100, threshold: 1000)]
        let direct = pulled.snapshot(index: 0, time: 1, canvasSize: canvas)
        XCTAssertLessThan(direct.velocity.dx, 20, "Attraction slows a particle that is leaving.")
        let cache = SceneParticleForceCache()
        for frame in 1...59 { _ = pulled.snapshot(index: 0, time: Double(frame) / 60, canvasSize: canvas, cache: cache) }
        let stepped = pulled.snapshot(index: 0, time: 1, canvasSize: canvas, cache: cache)
        XCTAssertEqual(stepped.position.x, direct.position.x, accuracy: 3)
    }

    func testSpawnedChildParticlesStartWhereTheirParentWasBorn() {
        let canvas = CGSize(width: 64, height: 64)
        var parent = particlePhysicsFixture()
        parent.emissionRate = 1
        var child = particlePhysicsFixture()
        child.emissionRate = 0
        child.burstCount = 1
        child.moves = false
        child.parentLink = SceneParticleParentLink(parent: parent, event: .spawn, probability: 1, countPerParent: 1)
        XCTAssertEqual(child.snapshot(index: 1, time: 0.5, canvasSize: canvas).size.width, 0, "The parent is not born yet.")
        let spawned = child.snapshot(index: 0, time: 1, canvasSize: canvas)
        XCTAssertGreaterThan(spawned.size.width, 0)
        XCTAssertEqual(spawned.position.x, 32, accuracy: 0.001)
        XCTAssertEqual(parent.snapshot(index: 0, time: 1, canvasSize: canvas).position.x, 132, accuracy: 0.001)
    }

    func testInstalledEnderGokuFogIsBlackAsAuthored() async throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/3345880922")
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("scene.pkg").path) else {
            throw XCTSkip("Ender Goku unavailable")
        }
        let (document, _) = try await loadScene(projectURL: root)
        let fog = try XCTUnwrap(document.particleSystems.first { $0.id.hasPrefix("787-") })
        XCTAssertEqual(fog.colorMin.red + fog.colorMax.red, 0, accuracy: 0.001)
        XCTAssertTrue(document.layers.contains { $0.colorBlendMode == 31 })
    }

    private func fixtureLayer(content: SceneRenderLayer.Content, blend: BlendMode,
        size: CGSize = CGSize(width: 8, height: 8), tint: Color? = nil,
        mask: NSImage? = nil, opacitySource: SceneJSONValue? = nil,
        layerSize: CGSize? = nil, rotation: Double = 0) -> SceneRenderLayer {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        return SceneRenderLayer(id: "fixture", debugDisplayName: "Fixture", debugAssetPath: nil,
            debugMaskPaths: [], visibilityBinding: nil, content: content,
            defaultTransform: SceneObjectTransform(origin: center, displayOrigin: center,
                scale: CGSize(width: 1, height: 1), rotation: rotation, depth: 0),
            transformSource: nil, fallbackSize: layerSize ?? size, sizeSource: nil, opacityMultiplier: 1,
            opacitySource: opacitySource, baseMaskImage: mask, baseTint: tint, baseBrightness: 0,
            blendMode: blend, copyBackground: false, cropOffset: .zero, puppetPath: nil,
            parallaxDepth: .zero, perspectiveProjection: nil, effects: [], animationLayers: [], zIndex: 0)
    }

    private func fixtureDocument(layer: SceneRenderLayer,
        size: CGSize = CGSize(width: 8, height: 8),
        background: Color = Color(.sRGB, red: 0.2, green: 0.4, blue: 0.6, opacity: 1),
        sceneSettings: SceneSceneSettings = SceneSceneSettings()
    ) -> SceneRenderDocument {
        SceneRenderDocument(startedAt: Date(), canvasSize: size, backgroundColor: background,
            sceneSettings: sceneSettings, cameraTransforms: nil, perspectiveFocalLength: 1000,
            layers: [layer], particleSystems: [], objectCount: 1, particleCount: 0, effectCount: 0,
            soundCount: 0, diagnostics: ScenePlayerDiagnostics())
    }

    func testOnScreenDrawableTracksLaidOutViewSize() async throws {
        let (document, settings) = try await loadScene(example: "1192018382")
        let renderer = MetalSceneCanvasView.Coordinator(
            document: document,
            settings: settings)
        let view = MTKView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 180),
            device: MTLCreateSystemDefaultDevice())
        view.autoResizeDrawable = false
        view.drawableSize = CGSize(width: 1, height: 1)

        renderer.updateDrawableSize(for: view, resolutionScale: 1)

        XCTAssertGreaterThan(view.drawableSize.width, 1)
        XCTAssertGreaterThan(view.drawableSize.height, 1)
        XCTAssertEqual(
            view.drawableSize.width / view.drawableSize.height,
            16.0 / 9.0,
            accuracy: 0.01)
    }

    func testNarutoSceneProducesVisiblePixels() async throws {
        try await assertSceneRenders(example: "1192018382")
    }

    func testNarutoSceneProducesVisiblePixelsThroughMTKViewDrawable() async throws {
        let (document, settings) = try await loadScene(example: "1192018382")
        let renderer = MetalSceneCanvasView.Coordinator(
            document: document,
            settings: settings)
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw SceneTestError.renderFailed("Metal device unavailable.")
        }
        let view = MTKView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 180),
            device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = false
        view.autoResizeDrawable = false
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.layoutSubtreeIfNeeded()

        renderer.updateDrawableSize(for: view, resolutionScale: 1)
        guard let drawable = view.currentDrawable else {
            throw SceneTestError.renderFailed("MTKView did not provide a drawable.")
        }
        renderer.draw(in: view)

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: drawable.texture.width,
            height: drawable.texture.height,
            mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead]
        guard let capture = device.makeTexture(descriptor: descriptor),
            let queue = MetalRenderContext.shared.commandQueue,
            let commandBuffer = queue.makeCommandBuffer(),
            let blit = commandBuffer.makeBlitCommandEncoder()
        else {
            throw SceneTestError.renderFailed("Could not allocate the drawable capture.")
        }
        blit.copy(
            from: drawable.texture,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(
                width: drawable.texture.width,
                height: drawable.texture.height,
                depth: 1),
            to: capture,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        commandBuffer.commit()
        await commandBuffer.completed()
        guard commandBuffer.status == .completed else {
            throw SceneTestError.renderFailed(
                commandBuffer.error?.localizedDescription ?? "Drawable capture failed.")
        }

        let frame = readBGRA(capture)
        attachPNG(
            frame: frame,
            width: capture.width,
            height: capture.height,
            name: "1192018382-MTKView")
        assertVisibleFrame(frame, texture: capture)
    }

    func testLofiCafeResourceProfile() async throws {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/2370927443")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Lofi Cafe unavailable") }
        let (document, settings) = try await loadScene(projectURL: url)
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        var durations: [Double] = []
        for frame in 0..<60 {
            let start = Date()
            let texture = try await renderer.renderFrameForTesting(size: CGSize(width: 1920, height: 1080),
                elapsed: 20 + Double(frame) / 60)
            durations.append(Date().timeIntervalSince(start) * 1000)
            if frame == 59 { attachPNG(frame: readBGRA(texture), width: 1920, height: 1080, name: "Lofi-Profile") }
        }
        let usage = renderer.resourceUsageForTesting()
        XCTAssertLessThan(usage.sourceBytes, 512 * 1024 * 1024,
            "Repeated images must share GPU uploads")
        XCTAssertLessThan(usage.scratchBytes, 256 * 1024 * 1024,
            "Effects should follow the displayed pixel footprint")
        renderer.update(document: try await loadScene(example: "1192018382").0, settings: settings)
        XCTAssertEqual(renderer.resourceUsageForTesting().scratchBytes, 0,
            "Changing wallpapers must release the old scratch banks")
        let report = XCTAttachment(string: "sourceBytes=\(usage.sourceBytes) sourceTextures=\(usage.sourceCount) scratchBytes=\(usage.scratchBytes) frameMilliseconds=\(durations)")
        report.name = "Lofi-Resource-Profile"; report.lifetime = .keepAlways; add(report)
    }

    func testLofiCafeDustUsesDefaultEmissionInsteadOfFullCapacity() async throws {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/2370927443")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Lofi Cafe unavailable") }
        let (document, settings) = try await loadScene(projectURL: url)
        let dust = try XCTUnwrap(document.particleSystems.first { $0.id.hasPrefix("21193-") })
        XCTAssertEqual(try XCTUnwrap(dust.emissionRate), 10)
        let active = (0..<dust.maxCount).filter {
            dust.snapshot(index: $0, time: 20, canvasSize: document.canvasSize).opacity > 0
        }.count
        XCTAssertGreaterThan(active, 0)
        XCTAssertLessThanOrEqual(active, 101)
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        let texture = try await renderer.renderFrameForTesting(size: CGSize(width: 640, height: 360), elapsed: 20)
        attachPNG(frame: readBGRA(texture), width: 640, height: 360, name: "Lofi-Cafe-Corrected-Emission")
    }

    func testSquidwardAudioBarsCompileAndRender() async throws {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/3803547930")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Squidward unavailable") }
        let (document, settings) = try await loadScene(projectURL: url)
        let bars = document.layers.filter { $0.id.hasPrefix("204-") || $0.id.hasPrefix("209-") }
        XCTAssertEqual(bars.count, 2)
        for bar in bars {
            XCTAssertTrue(bar.effects.contains { $0.source.contains("Simple_Audio_Bars") && $0.hasAuthoritativeShaderPasses })
        }
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        let texture = try await renderer.renderFrameForTesting(size: CGSize(width: 640, height: 360), elapsed: 1)
        attachPNG(frame: readBGRA(texture), width: 640, height: 360, name: "Squidward-Audio-Bars")
        XCTAssertFalse(document.diagnostics.entries.contains { $0.message.contains("Shader compiler helper failed") })
    }

    func testHyugaBirdsKeepTheirLifetimeAndPuppetsRender() async throws {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/3479521040")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Hyuga unavailable") }
        let (document, settings) = try await loadScene(projectURL: url)
        let birds = try XCTUnwrap(document.particleSystems.first { $0.id.hasPrefix("718-") })
        let oldResetTime = Double(birds.maxCount) / (try XCTUnwrap(birds.emissionRate))
        let beforeReset = birds.snapshot(index: 0, time: oldResetTime - 0.0001, canvasSize: document.canvasSize)
        let afterReset = birds.snapshot(index: 0, time: oldResetTime + 0.0001, canvasSize: document.canvasSize)
        XCTAssertLessThan(hypot(afterReset.position.x - beforeReset.position.x,
            afterReset.position.y - beforeReset.position.y), 1,
            "A living bird must not teleport when the emitter fills its capacity")
        let a = birds.snapshot(index: 0, time: 0.3, canvasSize: document.canvasSize)
        let b = birds.snapshot(index: 0, time: 0.7, canvasSize: document.canvasSize)
        XCTAssertGreaterThan(a.opacity, 0); XCTAssertGreaterThan(b.opacity, 0)
        XCTAssertGreaterThan(hypot(b.position.x - a.position.x, b.position.y - a.position.y), 10)
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        for time in [0.0, 2.0] {
            let frame = try await renderer.renderFrameForTesting(size: CGSize(width: 960, height: 540), elapsed: time)
            let pixels = readBGRA(frame)
            attachPNG(frame: pixels, width: 960, height: 540, name: "Hyuga-\(time)")
            if time == 2 {
                for point in [(604, 222), (594, 74)] {
                    let offset = (point.1 * 960 + point.0) * 4
                    XCTAssertGreaterThan(Int(pixels[offset + 2]), Int(pixels[offset]) + 60,
                        "The face and balloon must not be erased by transparent mesh regions")
                }
            }
        }
    }

    func testItadoriAudioVisualizerCompilesAndRenders() async throws {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/2262867800")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Itadori unavailable") }
        let (document, settings) = try await loadScene(projectURL: url)
        let visualizer = try XCTUnwrap(document.layers.first { $0.id.hasPrefix("127-") })
        XCTAssertTrue(visualizer.effects.contains { $0.source.contains("Simple_Audio_Bars") && $0.hasAuthoritativeShaderPasses })
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        let frame = try await renderer.renderFrameForTesting(size: CGSize(width: 640, height: 360), elapsed: 1)
        attachPNG(frame: readBGRA(frame), width: 640, height: 360, name: "Itadori-Audio-Bars")
        XCTAssertFalse(document.diagnostics.entries.contains { $0.message.contains("Shader compiler helper failed") })
    }

    /// Its effect's visibility script returns 0 instead of a boolean, which must not hide the effect.
    func testVoronoiEffectStaysVisible() async throws {
        let (document, settings) = try await installedScene("3526405521")
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        let frame = readBGRA(try await renderer.renderFrameForTesting(size: CGSize(width: 3840, height: 2160), elapsed: 2))
        attachPNG(frame: frame, width: 3840, height: 2160, name: "Voronoi")
        XCTAssertGreaterThan(stride(from: 0, to: frame.count, by: 4).filter { frame[$0] > 25 }.count, 1_000)
    }

    private func average(_ frame: [UInt8]) -> Double {
        var sum = 0
        for index in stride(from: 0, to: frame.count, by: 4) { sum += Int(frame[index]) + Int(frame[index + 1]) + Int(frame[index + 2]) }
        return Double(sum) / Double(frame.count / 4 * 3)
    }

    /// Older puppets store shorter vertices. Unread, their picture shows as the unassembled sheet of parts.
    func testOlderPuppetFormatIsRead() throws {
        var data = Data("MDLV0016\0".utf8)
        func words(_ values: UInt32...) { for value in values { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } } }
        func floats(_ values: Float...) { for value in values { words(value.bitPattern) } }
        words(0x01800009, 1, 1)
        data.append(Data("m.json\0".utf8))
        words(0, 0x01800009, 3 * 52)
        for corner in [(Float(0), Float(0)), (10, 0), (0, 10)] {
            floats(corner.0, corner.1, 0)
            words(0, 0, 0, 0)
            floats(1, 0, 0, 0, corner.0 / 10, corner.1 / 10)
        }
        words(6)
        data.append(contentsOf: [0, 0, 1, 0, 2, 0])
        let end = UInt32(data.count + 9 + 9 + 12 + 64 + 2)
        data.append(Data("MDLS0002\0".utf8))
        words(end, 1)
        data.append(0)
        words(1, .max, 64)
        floats(1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1)
        data.append(contentsOf: [0, 0])
        let model = try XCTUnwrap(ScenePuppetModel.decode(data, textureSize: CGSize(width: 10, height: 10)))
        XCTAssertTrue(model.hasDecodedSkinning)
        XCTAssertEqual(model.vertices.map(\.position), [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 0, y: 10)])
        XCTAssertEqual(model.vertices.map(\.uv), [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1)])
        XCTAssertEqual(model.triangles.count, 1)
    }

    func testInstalledSceneAssemblesItsOlderPuppets() async throws {
        let (document, settings) = try await installedScene("2963605825")
        let puppets = document.layers.compactMap { layer -> ScenePuppetModel? in
            if case .puppet(let puppet) = layer.content { return puppet.model }
            return nil
        }
        XCTAssertEqual(puppets.count, 3)
        XCTAssertTrue(puppets.allSatisfy { $0.hasDecodedSkinning && !$0.clips.isEmpty })
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        for time in [2.0, 3.0] {
            let frame = readBGRA(try await renderer.renderFrameForTesting(size: CGSize(width: 1280, height: 720), elapsed: time))
            attachPNG(frame: frame, width: 1280, height: 720, name: "Lucy-\(Int(time))")
        }
    }

    /// These scenes rely on numbers being spread over colors in nitro, hue shift, lens and grading effects.
    func testInstalledScenesTranslateMixedWidthEffects() async throws {
        for id in ["3575790438", "3375169697", "3437894876"] {
            let (document, settings) = try await installedScene(id)
            for layer in document.layers { for effect in layer.effects { for pass in effect.shaderPasses {
                XCTAssertTrue(pass.compiledFragment != nil && pass.compiledVertex != nil,
                    "\(id) \(layer.id) \(pass.shaderName): \(pass.supportStatus)")
            } } }
            let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
            var texture: MTLTexture?
            for step in 0..<30 {
                texture = try await renderer.renderFrameForTesting(size: CGSize(width: 1280, height: 720), elapsed: 2 + Double(step) / 30)
            }
            attachPNG(frame: readBGRA(try XCTUnwrap(texture)), width: 1280, height: 720, name: "Mixed-\(id)")
        }
    }

    /// The sun is a light object whose intensity follows a slider.
    func testInstalledSceneFollowsItsSunSlider() async throws {
        var brightness: [Double] = []
        for sun in [0.0, 34, 60] {
            let (document, settings) = try await installedScene("3559330480")
            XCTAssertEqual(document.lights.count, 4)
            settings.scriptRuntime?.values["project-user-properties"]?["sunintensity"] = .number(sun)
            let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
            let frame = readBGRA(try await renderer.renderFrameForTesting(size: CGSize(width: 1280, height: 720), elapsed: 2))
            attachPNG(frame: frame, width: 1280, height: 720, name: "Sun-\(Int(sun))")
            brightness.append(average(frame))
        }
        XCTAssertGreaterThan(brightness[1], brightness[0] + 5, "\(brightness)")
        XCTAssertGreaterThan(brightness[2], brightness[1] + 5, "\(brightness)")
    }

    func testInstalledSceneShowsTheCoverFromMusic() async throws {
        let monitor = SceneMediaMonitor.shared, ask = monitor.askMusic
        defer { monitor.askMusic = ask; monitor.receive(["", "", "", "", "", "Stopped"]) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for x in 0..<64 { for y in 0..<64 { bitmap.setColor(NSColor(deviceRed: 0, green: 1, blue: y < 32 ? 0 : 1, alpha: 1), atX: x, y: y) } }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        monitor.askMusic = {
            var reply = MusicAppReply(source: #"{"Song", "Artist", "Album", "", "", "Playing", ""}"#)
            reply?.cover = png
            return reply
        }
        // Forget what the person's own Music app announced while the tests ran.
        monitor.receive(["", "", "", "", "", "Stopped"])
        let (document, settings) = try await installedScene("3742935404")
        settings.scriptRuntime?.waitsForScripts = true
        for _ in 0..<100 where monitor.cover == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(monitor.cover)
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        var frame: [UInt8] = []
        for step in 0..<90 {
            frame = readBGRA(try await renderer.renderFrameForTesting(size: CGSize(width: 1280, height: 720), elapsed: 1 + Double(step) / 30))
        }
        attachPNG(frame: frame, width: 1280, height: 720, name: "Cover")
        let green = stride(from: 0, to: frame.count, by: 4).filter { frame[$0 + 1] > 200 && frame[$0 + 2] < 60 }.count
        XCTAssertGreaterThan(green, 2_000)
    }

    func testVerticalPositionMovesThePictureWithoutUncoveringTheScreen() {
        let view = CGSize(width: 1600, height: 900)
        func place(_ vertical: Double, _ content: CGSize) -> (scale: CGFloat, offset: CGSize) {
            var properties = SceneWallpaperPropertySettings.default
            properties.verticalPosition = vertical
            return properties.placement(viewport: view, content: content)
        }
        for content in [CGSize(width: 1600, height: 900), CGSize(width: 2133, height: 900), CGSize(width: 1600, height: 1200)] {
            XCTAssertEqual(place(50, content).scale, 1)
            XCTAssertEqual(place(50, content).offset.height, 0)
            var last = CGFloat.infinity
            for vertical in stride(from: 0.0, through: 100, by: 10) {
                let (scale, offset) = place(vertical, content)
                XCTAssertLessThan(offset.height, last)
                last = offset.height
                XCTAssertGreaterThanOrEqual(content.height * scale / 2 - abs(offset.height), view.height / 2 - 0.01)
            }
        }
        // With bars above and below, the picture moves between the edges at its own size.
        let bars = place(100, CGSize(width: 1600, height: 600))
        XCTAssertEqual(bars.scale, 1)
        XCTAssertEqual(abs(bars.offset.height), 150)
    }

    func testVerticalPositionMovesARenderedScene() async throws {
        let image = NSImage(size: CGSize(width: 64, height: 64), flipped: false) { rect in
            NSColor.white.setFill(); rect.fill()
            NSColor.black.setFill(); CGRect(x: 0, y: 0, width: 64, height: 32).fill()
            return true
        }
        let layer = fixtureLayer(content: .image(image), blend: .normal, size: CGSize(width: 64, height: 64))
        var whiteRows: [Int] = []
        for vertical in [0.0, 50, 100] {
            var properties = SceneWallpaperPropertySettings.default
            properties.verticalPosition = vertical
            let renderer = MetalSceneCanvasView.Coordinator(document: fixtureDocument(layer: layer,
                size: CGSize(width: 64, height: 64), background: .black), settings: fixtureSettings(properties: properties))
            let frame = readBGRA(try await renderer.renderFrameForTesting(size: CGSize(width: 64, height: 64)))
            whiteRows.append((0..<64).filter { frame[($0 * 64 + 32) * 4] > 128 }.count)
        }
        // The white half is on top: 0% shows more of the top, 100% more of the bottom.
        XCTAssertEqual(whiteRows[1], 32, accuracy: 1)
        XCTAssertGreaterThan(whiteRows[0], 38, "\(whiteRows)")
        XCTAssertLessThan(whiteRows[2], 26, "\(whiteRows)")
    }

    func testMusicReplyIsRead() throws {
        let reply = try XCTUnwrap(MusicAppReply(source: #"{"A \"B\", «c»", "Artist", "Album", "", "Pop", "Paused", «data tdtaFFD80a»}"#))
        XCTAssertEqual(reply.texts, [#"A "B", «c»"#, "Artist", "Album", "", "Pop", "Paused"])
        XCTAssertEqual(reply.cover, Data([0xFF, 0xD8, 0x0A]))
        XCTAssertNil(MusicAppReply(source: "\"\""))
    }

    /// This scene has its sound effect behind an option that is off by default.
    func testInstalledAudioSceneMovesWithSound() async throws {
        for id in ["3472320337"] {
            func frame(_ level: Double) async throws -> [UInt8] {
                let (document, settings) = try await installedScene(id)
                XCTAssertTrue(document.usesAudioSpectrum, id)
                let runtime = try XCTUnwrap(settings.scriptRuntime)
                runtime.waitsForScripts = true
                runtime.values["project-user-properties"]?["soundresponsive"] = .bool(true)
                runtime.wallClockProvider = { Date(timeIntervalSince1970: 1_700_000_000) }
                let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
                let bands = [Double](repeating: level, count: SceneAudioSpectrum.bandCount)
                var pixels: [UInt8] = []
                for step in 0..<10 {
                    runtime.setAudioSpectrum(SceneAudioSpectrum(left: bands, right: bands))
                    pixels = readBGRA(try await renderer.renderFrameForTesting(
                        size: CGSize(width: 960, height: 540), elapsed: 1 + Double(step) / 30))
                }
                attachPNG(frame: pixels, width: 960, height: 540, name: "\(id)-sound-\(level)")
                return pixels
            }
            let quiet = try await frame(0), loud = try await frame(1)
            XCTAssertGreaterThan(zip(quiet, loud).filter { abs(Int($0) - Int($1)) > 12 }.count, 500, id)
        }
    }

    func testUnclePandaClocksClickAndAuthoredAnimationOffsets() async throws {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/3811154012")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Uncle Panda unavailable") }
        let (document, settings) = try await loadScene(projectURL: url)
        let runtime = try XCTUnwrap(settings.scriptRuntime)
        let date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 10, day: 28,
            hour: 10, minute: 20, second: 30)))
        runtime.waitsForScripts = true
        runtime.wallClockProvider = { date }; runtime.beginFrame(at: 0)
        let second = try XCTUnwrap(document.layers.first { $0.id.hasPrefix("61-") })
        let hour = try XCTUnwrap(document.layers.first { $0.id.hasPrefix("55-") })
        let minute = try XCTUnwrap(document.layers.first { $0.id.hasPrefix("58-") })
        XCTAssertEqual(hour.resolvedState(at: 0, settings: settings).rotation, -5 * .pi / 3, accuracy: 0.0001)
        XCTAssertEqual(minute.resolvedState(at: 0, settings: settings).rotation, -2 * .pi / 3, accuracy: 0.0001)
        let before = second.resolvedState(at: 0, settings: settings).rotation
        runtime.wallClockProvider = { date.addingTimeInterval(1) }; runtime.beginFrame(at: 1)
        let after = second.resolvedState(at: 1, settings: settings).rotation
        XCTAssertEqual(after - before, -.pi / 30, accuracy: 0.0001)
        let body = try XCTUnwrap(document.layers.first { $0.id.hasPrefix("158-") })
        XCTAssertEqual(body.animationLayers[1].initialProgress, 0.91, accuracy: 0.001)
        XCTAssertEqual(body.animationLayers[2].initialProgress, 0.85, accuracy: 0.001)
        let click = try XCTUnwrap(document.layers.first { $0.id.hasPrefix("329-") })
        XCTAssertTrue(runtime.handlesCursor(objectID: 329))
        XCTAssertFalse(click.isVisible(settings: settings), "The click area itself is authored as hidden.")
        XCTAssertNotNil(click.transformSource?.attachmentMatrix)
        let hair = try XCTUnwrap(document.layers.first { $0.id.hasPrefix("261-") })
        XCTAssertNotNil(hair.transformSource?.attachmentMatrix)
        runtime.values["project-user-properties"]?["newproperty4"] = .number(1.6)
        XCTAssertEqual(try XCTUnwrap(body.animationLayers[0].rateSource?.sampledDouble(at: 1, settings: settings)), 1.6)
        let speedControl = try XCTUnwrap(runtime.controls.first { $0.properties.contains { $0.name == "speed" } })
        runtime.values[speedControl.id]?["speed"] = .number(2)
        let speedValue = try XCTUnwrap(document.layers.flatMap(\.effects).compactMap { $0.values["speed"] }
            .first { $0.scriptBinding != nil })
        let authoredSpeed = try XCTUnwrap(speedValue.sampledDouble(at: 1, settings: settings))
        runtime.beginFrame(at: 1.05)
        // The script multiplies its base by `speed`; the control replaces the project's own 1.38.
        XCTAssertEqual(try XCTUnwrap(speedValue.sampledDouble(at: 1.05, settings: settings)), authoredSpeed / 1.38 * 2, accuracy: 0.0001)

        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        let initial = try await renderer.renderFrameForTesting(size: CGSize(width: 960, height: 540), elapsed: 1)
        attachPNG(frame: readBGRA(initial), width: 960, height: 540, name: "Panda-Before-Click")
        let origin = body.resolvedState(at: 1, settings: settings).origin
        let pointer = renderer.layerCenterForTesting(click, at: 1)
        _ = try await renderer.renderFrameForTesting(size: CGSize(width: 960, height: 540), elapsed: 1.1,
            pointerSnapshot: ScenePointerSnapshot(normalizedPosition: pointer, normalizedPreviousPosition: pointer,
                isMouseDown: true, clickPulse: 0))
        _ = try await renderer.renderFrameForTesting(size: CGSize(width: 960, height: 540), elapsed: 1.2,
            pointerSnapshot: ScenePointerSnapshot(normalizedPosition: pointer, normalizedPreviousPosition: pointer,
                isMouseDown: false, clickPulse: 1))
        _ = try await renderer.renderFrameForTesting(size: CGSize(width: 960, height: 540), elapsed: 2.3)
        let moved = try await renderer.renderFrameForTesting(size: CGSize(width: 960, height: 540), elapsed: 3.3)
        attachPNG(frame: readBGRA(moved), width: 960, height: 540, name: "Panda-After-Click")
        XCTAssertGreaterThan(body.resolvedState(at: 3.3, settings: settings).origin.x - origin.x, 100)
        let pulse = try XCTUnwrap(document.particleSystems.first { $0.id.hasPrefix("469-") })
        // The scene decides once per second of frame time whether the pulse shows.
        func advance(from start: Double, to end: Double) {
            let frames = max(1, Int((end - start) * 30))
            for step in 1...frames { runtime.beginFrame(at: start + (end - start) * Double(step) / Double(frames)) }
        }
        advance(from: 3.3, to: 3.4)
        XCTAssertFalse(pulse.isVisible(settings: settings))
        let slow = renderer.particleSimulationTime(pulse, elapsed: 3.4)
        let slowNext = renderer.particleSimulationTime(pulse, elapsed: 3.5)
        runtime.setAudioLevel(1, peak: 1)
        advance(from: 3.5, to: 4.7)
        XCTAssertTrue(pulse.isVisible(settings: settings))
        let fastNext = renderer.particleSimulationTime(pulse, elapsed: 4.7)
        XCTAssertGreaterThan(fastNext - slowNext, (slowNext - slow) * 20)
        runtime.values["project-user-properties"]?["newproperty5"] = .bool(false)
        XCTAssertFalse(pulse.isVisible(settings: settings))
        runtime.values["project-user-properties"]?["newproperty5"] = .bool(true)
        let reversePointer = renderer.layerCenterForTesting(click, at: 4.8)
        _ = try await renderer.renderFrameForTesting(size: CGSize(width: 960, height: 540), elapsed: 4.8,
            pointerSnapshot: ScenePointerSnapshot(normalizedPosition: reversePointer, normalizedPreviousPosition: reversePointer,
                isMouseDown: true, clickPulse: 0))
        _ = try await renderer.renderFrameForTesting(size: CGSize(width: 960, height: 540), elapsed: 4.9,
            pointerSnapshot: ScenePointerSnapshot(normalizedPosition: reversePointer, normalizedPreviousPosition: reversePointer,
                isMouseDown: false, clickPulse: 1))
        // The scene waits a second, then eases the 315 pixels back.
        advance(from: 4.9, to: 8.9)
        XCTAssertEqual(body.resolvedState(at: 8.9, settings: settings).origin.x, origin.x, accuracy: 1)
        let report = XCTAttachment(string: document.layers.compactMap { layer -> String? in
            guard case .puppet(let puppet) = layer.content else { return nil }
            return "\(layer.id) clips=\(puppet.model.clips.map(\.name)) bonePhysics=\(puppet.model.usesBonePhysics)"
        }.joined(separator: "\n"))
        report.name = "Panda-Rig-Diagnostics"; report.lifetime = .keepAlways; add(report)
    }

    func testPorcoRossoSceneProducesVisiblePixels() async throws {
        try await assertSceneRenders(
            example: "2092411216",
            maximumNearBlackFraction: 0.04)
    }

    func testKilluaSceneProducesVisiblePixels() async throws {
        let projectURL = try killuaProjectURL()
        try await assertSceneRenders(
            projectURL: projectURL,
            attachmentName: "3368233298")
    }

    func testConditionalXRayTargetsArePreparedBeforeEffectVisibilityChanges() async throws {
        executionTimeAllowance = 300
        let (document, _) = try await loadScene(example: "2112262451")
        let unresolvedTargets = document.diagnostics.entries.filter {
            $0.stage == "X-Ray" && $0.message.contains("Could not resolve render target")
        }

        XCTAssertTrue(
            unresolvedTargets.isEmpty,
            unresolvedTargets.map(\.message).joined(separator: "\n"))
    }

    func testBelfastXRayTargetsRetainAuthoredSizeAndSharedEffects() async throws {
        executionTimeAllowance = 300
        let (document, settings) = try await loadScene(example: "2112262451")
        let targets = document.layers
            .filter { $0.isVisible(settings: settings) }
            .flatMap { $0.effects }
            .filter { $0.kind == .xray }
            .flatMap(\.shaderPasses)
            .flatMap { $0.textureContentsByIndex.values }
            .compactMap { content -> SceneEffectRenderTargetContent? in
                guard case .renderTarget(let target) = content else { return nil }
                return target
            }

        XCTAssertFalse(targets.isEmpty, "Belfast's X-Ray layers were flattened to static images.")
        for target in targets {
            XCTAssertEqual(target.targetSize.width, 3500, accuracy: 0.5)
            XCTAssertEqual(target.targetSize.height, 2967, accuracy: 0.5)
            XCTAssertTrue(target.effects.contains { $0.kind == .blend })
            XCTAssertTrue(target.effects.contains { $0.kind == .water })
            XCTAssertTrue(target.effects.contains { $0.kind == .shake })
        }
    }

    func testBelfastXRayMovesWithMetalPointerUniforms() async throws {
        executionTimeAllowance = 300
        let (document, settings) = try await loadScene(example: "2112262451")
        let activeXRayEffects = document.layers
            .filter { $0.isVisible(settings: settings) }
            .flatMap { $0.rasterizedEffects(
                showEffectOverlays: settings.showEffectOverlays,
                settings: settings) }
            .filter { $0.kind == .xray }
        XCTAssertFalse(activeXRayEffects.isEmpty, "Belfast has no active X-Ray effect.")
        XCTAssertTrue(
            activeXRayEffects.contains { effect in
                effect.shaderPasses.contains { pass in
                    pass.compiledVertex != nil
                        && pass.compiledFragment != nil
                        && pass.uniformBindings.entries.contains {
                            $0.layout.name.caseInsensitiveCompare("g_PointerPosition") == .orderedSame
                        }
                }
            },
            "Belfast's X-Ray pass did not compile with its pointer uniform.")

        let renderer = MetalSceneCanvasView.Coordinator(
            document: document,
            settings: settings)
        let leftTexture = try await renderer.renderFrameForTesting(
            size: CGSize(width: 320, height: 180),
            elapsed: 1,
            pointerSnapshot: ScenePointerSnapshot(
                normalizedPosition: CGPoint(x: -0.65, y: 0),
                normalizedPreviousPosition: CGPoint(x: -0.65, y: 0),
                isMouseDown: false,
                clickPulse: 0))
        let leftFrame = readBGRA(leftTexture)
        let rightTexture = try await renderer.renderFrameForTesting(
            size: CGSize(width: 320, height: 180),
            elapsed: 1,
            pointerSnapshot: ScenePointerSnapshot(
                normalizedPosition: CGPoint(x: 0.65, y: 0),
                normalizedPreviousPosition: CGPoint(x: 0.65, y: 0),
                isMouseDown: false,
                clickPulse: 0))
        let rightFrame = readBGRA(rightTexture)
        attachPNG(
            frame: leftFrame,
            width: leftTexture.width,
            height: leftTexture.height,
            name: "2112262451-XRay-Left")
        attachPNG(
            frame: rightFrame,
            width: rightTexture.width,
            height: rightTexture.height,
            name: "2112262451-XRay-Right")
        var changedPixels = 0
        for offset in stride(from: 0, to: leftFrame.count, by: 4) {
            if (0..<4).contains(where: {
                abs(Int(leftFrame[offset + $0]) - Int(rightFrame[offset + $0])) > 3
            }) {
                changedPixels += 1
            }
        }

        XCTAssertGreaterThan(
            changedPixels,
            leftTexture.width * leftTexture.height / 1000,
            "Moving the pointer did not move the rendered Belfast X-Ray reveal.")
    }

    func testKilluaMultipassBlurRetainsWallpaperEngineRenderGraph() async throws {
        executionTimeAllowance = 300
        let (document, _) = try await loadScene(projectURL: killuaProjectURL())
        guard let blur = document.layers
            .flatMap(\.effects)
            .first(where: { $0.source.lowercased() == "effects/blur/effect.json" })
        else {
            return XCTFail("The real Killua fixture did not resolve its blur effect.")
        }

        XCTAssertEqual(blur.shaderPasses.count, 4)
        XCTAssertEqual(
            blur.shaderPasses.map(\.outputTarget),
            [
                "_rt_quartercompobuffer1",
                "_rt_quartercompobuffer2",
                "_rt_quartercompobuffer1",
                nil,
            ])
        XCTAssertEqual(blur.shaderPasses.map(\.outputBuffer.scale), [4, 4, 4, 1])
        XCTAssertEqual(blur.shaderPasses[0].inputBindings[0], .previous)
        XCTAssertEqual(
            blur.shaderPasses[1].inputBindings[0],
            .target("_rt_quartercompobuffer1"))
        XCTAssertEqual(
            blur.shaderPasses[2].inputBindings[0],
            .target("_rt_quartercompobuffer2"))
        XCTAssertEqual(
            blur.shaderPasses[3].inputBindings[0],
            .target("_rt_quartercompobuffer1"))
        XCTAssertEqual(blur.shaderPasses[3].inputBindings[2], .previous)
    }

    func testKilluaTranslatedEffectsChangePixelsWithoutFlatteningScene() async throws {
        executionTimeAllowance = 300
        let (document, settings) = try await loadScene(projectURL: killuaProjectURL())
        let renderer = MetalSceneCanvasView.Coordinator(
            document: document,
            settings: settings)
        let size = CGSize(width: 320, height: 180)
        let baseTexture = try await renderer.renderFrameForTesting(
            size: size,
            elapsed: 1,
            applyShaderEffects: false)
        let effectTexture = try await renderer.renderFrameForTesting(
            size: size,
            elapsed: 1,
            applyShaderEffects: true)
        let baseFrame = readBGRA(baseTexture)
        let effectFrame = readBGRA(effectTexture)

        attachPNG(
            frame: baseFrame,
            width: baseTexture.width,
            height: baseTexture.height,
            name: "3368233298-effects-disabled")
        attachPNG(
            frame: effectFrame,
            width: effectTexture.width,
            height: effectTexture.height,
            name: "3368233298-effects-enabled")
        assertVisibleFrame(effectFrame, texture: effectTexture)

        var changedPixels = 0
        for offset in stride(from: 0, to: effectFrame.count, by: 4) {
            let largestChannelDifference = (0..<4).map {
                abs(Int(effectFrame[offset + $0]) - Int(baseFrame[offset + $0]))
            }.max() ?? 0
            if largestChannelDifference > 3 { changedPixels += 1 }
        }
        XCTAssertGreaterThan(
            changedPixels,
            effectTexture.width * effectTexture.height / 100,
            "Translated effects compiled but did not materially alter the rendered scene.")
    }

    private func assertSceneRenders(
        example: String,
        applyShaderEffects: Bool = true,
        maximumNearBlackFraction: Double? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        executionTimeAllowance = 300
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let projectURL = repositoryRoot
            .appendingPathComponent("examples", isDirectory: true)
            .appendingPathComponent(example, isDirectory: true)
        try await assertSceneRenders(
            projectURL: projectURL,
            attachmentName: example,
            applyShaderEffects: applyShaderEffects,
            maximumNearBlackFraction: maximumNearBlackFraction,
            file: file,
            line: line)
    }

    private func assertSceneRenders(
        projectURL: URL,
        attachmentName: String,
        applyShaderEffects: Bool = true,
        maximumNearBlackFraction: Double? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        executionTimeAllowance = 300
        let (document, settings) = try await loadScene(projectURL: projectURL)
        XCTAssertFalse(document.layers.isEmpty, "Scene has no render layers.", file: file, line: line)
        attachSceneDiagnostics(document: document, settings: settings, name: attachmentName)

        let renderer = MetalSceneCanvasView.Coordinator(
            document: document,
            settings: settings)
        let texture = try await renderer.renderFrameForTesting(
            size: CGSize(width: 320, height: 180),
            elapsed: 1,
            applyShaderEffects: applyShaderEffects)
        let frame = readBGRA(texture)
        attachPNG(
            frame: frame,
            width: texture.width,
            height: texture.height,
            name: attachmentName)

        assertVisibleFrame(
            frame,
            texture: texture,
            maximumNearBlackFraction: maximumNearBlackFraction,
            file: file,
            line: line)
    }

    private func attachSceneDiagnostics(
        document: SceneRenderDocument,
        settings: SceneRenderDebugSettings,
        name: String
    ) {
        var lines = [
            "canvas=\(document.canvasSize.width)x\(document.canvasSize.height)",
            "layers=\(document.layers.count) effects=\(document.effectCount) particles=\(document.particleCount)",
        ]
        lines.append(contentsOf: document.diagnostics.entries.map {
            "[\($0.severity.rawValue)] \($0.stage): \($0.message)"
        })
        for layer in document.layers {
            let geometry = layer.resolvedState(at: 1, settings: settings)
            let content: String
            switch layer.content {
            case .image(let image):
                content = "image \(image.size.width)x\(image.size.height)"
            case .puppet(let puppet):
                content = "puppet \(puppet.textureImage.size.width)x\(puppet.textureImage.size.height)"
            case .video(let url):
                content = "video \(url.lastPathComponent)"
            case .text:
                content = "text"
            }
            let passes = layer.effects.flatMap(\.shaderPasses)
            lines.append(
                "layer \(layer.id) visible=\(layer.isVisible(settings: settings)) "
                    + "name=\(layer.debugDisplayName) asset=\(layer.debugAssetPath ?? "nil") "
                    + "content=\(content) origin=\(geometry.origin) size=\(geometry.size) "
                    + "effects=\(layer.effects.count) passes=\(passes.count) "
                    + "compiled=\(passes.filter { $0.compiledVertex != nil && $0.compiledFragment != nil }.count)")
            for effect in layer.effects {
                for pass in effect.shaderPasses {
                    lines.append(
                        "  effect=\(effect.source) shader=\(pass.shaderName) index=\(pass.index) "
                            + "samplers=\(pass.samplerBindings.map { "\($0.name):\($0.textureIndex)" }) "
                            + "uniforms=\(pass.uniformBindings.entries.map { $0.layout.name })")
                    if let vertex = pass.compiledVertex {
                        lines.append(
                            "    vertex entry=\(vertex.entryPoint) inputs=\(vertex.reflection.stageInputs) "
                                + "buffers=\(vertex.reflection.buffers)")
                    }
                    if let fragment = pass.compiledFragment {
                        lines.append(
                            "    fragment entry=\(fragment.entryPoint) textures=\(fragment.reflection.textures) "
                                + "samplers=\(fragment.reflection.samplers) buffers=\(fragment.reflection.buffers)")
                    }
                }
            }
        }
        let attachment = XCTAttachment(string: lines.joined(separator: "\n"))
        attachment.name = "Rendered-Scene-\(name)-Diagnostics.txt"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func assertVisibleFrame(
        _ frame: [UInt8],
        texture: MTLTexture,
        maximumNearBlackFraction: Double? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var visiblePixelCount = 0
        var nearBlackPixelCount = 0
        var colors = Set<UInt16>()
        var luminanceTotal = 0
        for offset in stride(from: 0, to: frame.count, by: 4) {
            let blue = Int(frame[offset])
            let green = Int(frame[offset + 1])
            let red = Int(frame[offset + 2])
            let alpha = Int(frame[offset + 3])
            let luminance = (red * 54 + green * 183 + blue * 19) / 256
            luminanceTotal += luminance
            if alpha > 8 && luminance > 8 { visiblePixelCount += 1 }
            if alpha > 240 && red < 8 && green < 8 && blue < 8 {
                nearBlackPixelCount += 1
            }
            colors.insert(
                UInt16((red >> 4) << 8 | (green >> 4) << 4 | (blue >> 4)))
        }

        let pixelCount = texture.width * texture.height
        XCTAssertGreaterThan(
            visiblePixelCount,
            pixelCount / 100,
            "Rendered frame is effectively black (\(visiblePixelCount)/\(pixelCount) visible pixels).",
            file: file,
            line: line)
        XCTAssertGreaterThan(
            colors.count,
            8,
            "Rendered frame has no meaningful image/texture variation.",
            file: file,
            line: line)
        XCTAssertGreaterThan(
            luminanceTotal / max(1, pixelCount),
            2,
            "Rendered frame has negligible average luminance.",
            file: file,
            line: line)
        if let maximumNearBlackFraction {
            XCTAssertLessThan(
                Double(nearBlackPixelCount) / Double(max(1, pixelCount)),
                maximumNearBlackFraction,
                "Rendered frame contains an implausibly large opaque-black region; verify texture alpha channels.",
                file: file,
                line: line)
        }
    }

    private func loadScene(
        example: String
    ) async throws -> (SceneRenderDocument, SceneRenderDebugSettings) {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try await loadScene(
            projectURL: repositoryRoot
                .appendingPathComponent("examples", isDirectory: true)
                .appendingPathComponent(example, isDirectory: true))
    }

    private func loadScene(
        projectURL: URL
    ) async throws -> (SceneRenderDocument, SceneRenderDebugSettings) {
        let project: WallpaperProject
        if FileManager.default.fileExists(
            atPath: projectURL.appendingPathComponent("project.json").path)
        {
            project = try WallpaperProjectLoader.loadProject(at: projectURL)
        } else {
            project = WallpaperProject(
                rootURL: projectURL,
                projectJSONURL: nil,
                packageURL: nil,
                title: projectURL.lastPathComponent,
                kind: .scene,
                projectFile: "scene.json",
                previewURL: nil)
        }
        let model = SceneWallpaperModel()
        let scriptRuntime = SceneScriptRuntime()
        await model.load(
            project: project,
            textureSelectionMode: .automatic,
            scriptRuntime: scriptRuntime,
            audioSettings: SceneAudioSettings())
        guard case .loaded(let document) = model.state else {
            if case .failed(let message) = model.state {
                throw SceneTestError.loadFailed(message)
            }
            throw SceneTestError.loadFailed("Scene did not finish loading.")
        }
        return (document, fixtureSettings(scriptRuntime: scriptRuntime))
    }

    private func fixtureSettings(
        scriptRuntime: SceneScriptRuntime = SceneScriptRuntime(),
        properties: SceneWallpaperPropertySettings = .default,
        showParticles: Bool = true,
        parallaxStrength: Double = 1
    ) -> SceneRenderDebugSettings {
        SceneRenderDebugSettings(
            showBaseContent: true,
            showEffectOverlays: true,
            showParticles: showParticles,
            showHoverInspector: false,
            showLayerLab: false,
            layerLabTargetID: "",
            layerLabEffectIndex: 0,
            forceNormalBlend: false,
            overlayStrength: 1,
            rayBlur: 1,
            cursorParallaxStrength: parallaxStrength,
            colorAdjustmentStrength: 1,
            textScale: 1,
            playbackSpeed: 1,
            wallpaperProperties: properties,
            enableDirectMetalShake: true,
            directMetalAnimationRate: 1,
            scriptRuntime: scriptRuntime,
            effectTimingProfiler: nil,
            frameTimingProfiler: nil)
    }

    private func killuaProjectURL() throws -> URL {
        let example = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("examples/3368233298", isDirectory: true)
        if FileManager.default.fileExists(atPath: example.appendingPathComponent("scene.json").path) {
            return example
        }
        let projectURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Application Support/Steam/steamapps/workshop/content/431960")
            .appendingPathComponent("3368233298", isDirectory: true)
        guard FileManager.default.fileExists(
            atPath: projectURL.appendingPathComponent("scene.pkg").path)
        else {
            throw XCTSkip("Steam fixture 3368233298 is not installed.")
        }
        return projectURL
    }

    private func readBGRA(_ texture: MTLTexture) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        texture.getBytes(
            &bytes,
            bytesPerRow: texture.width * 4,
            from: MTLRegionMake2D(0, 0, texture.width, texture.height),
            mipmapLevel: 0)
        return bytes
    }

    private func attachPNG(frame: [UInt8], width: Int, height: Int, name: String) {
        guard let provider = CGDataProvider(data: Data(frame) as CFData),
            let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue:
                    CGImageAlphaInfo.premultipliedFirst.rawValue
                        | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent),
            let png = NSBitmapImageRep(cgImage: image).representation(
                using: .png,
                properties: [:])
        else { return }
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: UTType.png.identifier)
        attachment.name = "Rendered-Scene-\(name).png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private enum SceneTestError: LocalizedError {
    case loadFailed(String)
    case renderFailed(String)

    var errorDescription: String? {
        switch self {
        case .loadFailed(let message): return message
        case .renderFailed(let message): return message
        }
    }
}
