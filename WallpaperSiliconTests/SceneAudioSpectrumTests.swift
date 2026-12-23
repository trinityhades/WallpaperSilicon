import AppKit
import Metal
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import WallpaperSilicon

/// Every spectrum here is synthetic. Nothing in this file records sound.
@MainActor
final class SceneAudioSpectrumTests: XCTestCase {
    // MARK: - Spectrum and response

    func testCoarseSpectraKeepTheLouderNeighbour() {
        var left = [Double](repeating: 0, count: 64)
        left[5] = 0.8
        let spectrum = SceneAudioSpectrum(left: left, right: [])
        XCTAssertEqual(spectrum.bands(64, .left)[5], 0.8)
        XCTAssertEqual(spectrum.bands(32, .left)[2], 0.8)
        XCTAssertEqual(spectrum.bands(16, .left)[1], 0.8)
        XCTAssertEqual(spectrum.bands(16, .average)[1], 0.4)
        XCTAssertEqual(spectrum.bands(forUniform: "g_AudioSpectrum32Left")?.count, 32)
        XCTAssertEqual(spectrum.bands(forUniform: "g_AudioSpectrum64Right")?.max(), 0)
        XCTAssertNil(spectrum.bands(forUniform: "g_AudioFrequencyMax"))
        XCTAssertEqual(SceneAudioSpectrum(left: [.nan, -1], right: [.infinity]), .silent)
    }

    func testResponseHonorsBoundsExponentChannelAndFrequencyRange() {
        func level(_ value: Double, bounds: [Double], exponent: Double) -> Double {
            SceneAudioResponse(mode: 3, bounds: bounds, exponent: exponent).level(in: uniform(value))
        }
        XCTAssertEqual(level(0.8, bounds: [0.5, 1], exponent: 2), 0.4199, accuracy: 0.0001)
        XCTAssertEqual(level(0.9, bounds: [0.8, 1], exponent: 2), 0.25, accuracy: 0.0001)
        XCTAssertEqual(level(0.5, bounds: [0, 1], exponent: 1), 0.5, accuracy: 0.0001)
        XCTAssertEqual(level(0.4, bounds: [0.5, 1], exponent: 2), 0)
        XCTAssertEqual(level(3, bounds: [0.5, 1], exponent: 2), 1)

        var treble = [Double](repeating: 0, count: 64)
        treble[40] = 1  // Band 10 of 16.
        let spectrum = SceneAudioSpectrum(left: treble, right: [])
        func level(mode: Int, first: Int, last: Int) -> Double {
            SceneAudioResponse(mode: mode, bounds: [0, 1], exponent: 1, firstBand: first, lastBand: last)
                .level(in: spectrum)
        }
        XCTAssertEqual(level(mode: 1, first: 0, last: 1), 0, "The authored range excludes this frequency.")
        XCTAssertEqual(level(mode: 1, first: 8, last: 12), 1)
        XCTAssertEqual(level(mode: 1, first: 12, last: 8), 1, "A reversed range means the same bands.")
        XCTAssertEqual(level(mode: 2, first: 0, last: 15), 0, "The right channel is silent.")
        XCTAssertEqual(level(mode: 3, first: 0, last: 99), 0.5, accuracy: 0.0001)
        XCTAssertEqual(SceneAudioResponse(mode: 3, bounds: [0, 0]).level(in: nil), 0)
    }

    // MARK: - Analysis

    func testAnalyzerPlacesTonesInTheirBandsAtCommonSampleRates() {
        let analyzer = SceneAudioAnalyzer()
        for rate in [44_100.0, 48_000, 96_000] {
            for (frequency, band) in [(60.0, 0), (1_000.0, 8), (4_000.0, 11), (8_000.0, 13)] {
                let bands = SceneAudioSpectrum(
                    left: analyzer.bands(samples: tone(frequency, rate: rate), sampleRate: rate), right: [])
                    .bands(16, .left)
                XCTAssertEqual(bands.firstIndex(of: bands.max() ?? 0), band, "\(frequency) Hz at \(rate) Hz")
            }
        }
        XCTAssertEqual(analyzer.bands(samples: [Float](repeating: 0, count: 1400), sampleRate: 48_000).max(), 0)
        XCTAssertEqual(analyzer.bands(samples: [Float](repeating: 0.5, count: 1400), sampleRate: 48_000).max() ?? 1, 0,
            accuracy: 0.0001, "A constant offset is not sound.")
    }

    func testNormalizerLiftsQuietMusicSmoothlyAndCutsToSilence() {
        var normalizer = SceneAudioNormalizer()
        var raw = [Double](repeating: 0, count: 64)
        raw[2] = 0.2
        let silence = [Double](repeating: 0, count: 64)
        XCTAssertEqual(normalizer.next(left: silence, right: silence, interval: 1.0 / 60), .silent)
        var values: [Double] = []
        for _ in 0..<240 {
            values.append(normalizer.next(left: raw, right: silence, interval: 1.0 / 60).bands(64, .left)[2])
        }
        XCTAssertLessThan(values[0], 0.15, "The first frame must not jump to full height.")
        XCTAssertEqual(values[239], 1, accuracy: 0.05)
        XCTAssertLessThan(zip(values, values.dropFirst()).map { abs($1 - $0) }.max() ?? 1, 0.1)
        XCTAssertEqual(normalizer.next(left: silence, right: silence, interval: 1.0 / 60), .silent)
    }

    func testRingBufferReturnsTheNewestSamplesAndExpires() throws {
        let buffer = SystemAudioRingBuffer()
        buffer.reset(sampleRate: 1000)
        let interleaved: [Float] = (0..<200).flatMap { [Float($0), -Float($0)] }
        interleaved.withUnsafeBufferPointer {
            buffer.write(left: $0.baseAddress!, right: $0.baseAddress! + 1, stride: 2, count: 200, now: 10)
        }
        let samples = try XCTUnwrap(buffer.latest(duration: 0.01, now: 10.1))
        XCTAssertEqual(samples.left, (190..<200).map(Float.init))
        XCTAssertEqual(samples.right, (190..<200).map { -Float($0) })
        XCTAssertNil(buffer.latest(duration: 0.01, now: 11), "Playback stopped, so old sound must not linger.")
    }

    // MARK: - Capture lifecycle

    func testCaptureIsOffByDefaultAndFollowsVisibleDemand() throws {
        let name = "SceneAudioSpectrumTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let source = SyntheticAudioSource(samples: tone(1_000, rate: 48_000), sampleRate: 48_000)
        let monitor = SystemAudioMonitor(source: source, defaults: defaults)

        XCTAssertFalse(monitor.isEnabled)
        XCTAssertNil(monitor.spectrum(isVisible: true, at: 1))
        XCTAssertEqual(source.starts, 0)

        monitor.isEnabled = true
        XCTAssertNil(monitor.spectrum(isVisible: false, at: 1))
        XCTAssertEqual(source.starts, 0, "A hidden wallpaper must not start capture.")

        var spectrum: SceneAudioSpectrum?
        for frame in 0..<240 { spectrum = monitor.spectrum(isVisible: true, at: 1 + Double(frame) / 60) }
        XCTAssertEqual(source.starts, 1)
        XCTAssertEqual(monitor.status, .listening)
        XCTAssertGreaterThan(try XCTUnwrap(spectrum).bands(16, .left)[8], 0.5)

        monitor.stopIfIdle(at: 5.5)
        XCTAssertEqual(source.stops, 0)
        _ = monitor.spectrum(isVisible: false, at: 8)
        monitor.stopIfIdle(at: 8)
        XCTAssertEqual(source.stops, 1, "Frames of a hidden wallpaper do not keep capture alive.")
        XCTAssertEqual(monitor.status, .waiting)

        _ = monitor.spectrum(isVisible: true, at: 9)
        XCTAssertEqual(source.starts, 2)
        monitor.isEnabled = false
        XCTAssertEqual(source.stops, 2)
        XCTAssertNil(monitor.spectrum(isVisible: true, at: 10))
        XCTAssertFalse(defaults.bool(forKey: SystemAudioMonitor.defaultsKey))
    }

    func testSharedMonitorNeverCapturesDuringTests() {
        XCTAssertNil(SystemAudioMonitor.shared.spectrum(isVisible: true))
        XCTAssertNotEqual(SystemAudioMonitor.shared.status, .listening)
    }

    // MARK: - Scripts

    func testScriptsReadTheirOwnResolutionAndBand() throws {
        let runtime = SceneScriptRuntime()
        let value: SceneJSONValue = .object([
            "script": .string("""
                let frequencyResolution = 64;
                let sourceFrequency = 41;
                let audioBuffer = engine.registerAudioBuffers(frequencyResolution);
                export function update() { return audioBuffer.average[sourceFrequency]; }
                """),
            "value": .double(1),
        ])
        func settled() throws -> Double {
            var result = 0.0
            for frame in 0..<120 { result = try XCTUnwrap(runtime.scriptedDouble(from: value, at: clock + Double(frame) / 60)) }
            clock += 2
            return result
        }
        var clock = 0.0
        XCTAssertEqual(try settled(), 0.8, accuracy: 0.001)
        runtime.setAudioSpectrum(uniform(1, bands: 0..<41))
        XCTAssertEqual(try settled(), 0.8, accuracy: 0.001, "Other bands must not move this script.")
        runtime.setAudioSpectrum(uniform(1, bands: 41..<42))
        XCTAssertEqual(try settled(), 1.2, accuracy: 0.001)
        runtime.setAudioSpectrum(nil)
        XCTAssertEqual(try settled(), 0.8, accuracy: 0.001)
    }

    // MARK: - Particles

    func testAudioEmissionFollowsLoudnessAndStopsInSilence() {
        var system = particleFixture(maxCount: 400)
        system.emissionRate = 60
        system.audioEmission = SceneAudioResponse(mode: 3, bounds: [0, 1], exponent: 1)
        func alive(_ value: Double?) -> Int {
            let audio = SceneParticleAudioState()
            for frame in 0...60 {
                audio.advance(system, to: Double(frame) / 60, spectrum: value.map { uniform($0) })
            }
            return living(system, at: 1, audio: audio)
        }
        XCTAssertEqual(alive(nil), 0)
        XCTAssertEqual(alive(0), 0)
        XCTAssertEqual(alive(0.5), 30, accuracy: 1)
        XCTAssertEqual(alive(1), 60, accuracy: 1)

        let audio = SceneParticleAudioState()
        for frame in 0...60 { audio.advance(system, to: Double(frame) / 60, spectrum: uniform(1)) }
        let slot = (0..<system.maxCount).first { audio.birth(system: system.id, slot: $0) != nil } ?? 0
        let before = system.snapshot(index: slot, time: 1, canvasSize: canvas, audio: audio)
        for frame in 61...90 { audio.advance(system, to: Double(frame) / 60, spectrum: .silent) }
        let after = system.snapshot(index: slot, time: 1.5, canvasSize: canvas, audio: audio)
        XCTAssertEqual(after.position.x - before.position.x, 50, accuracy: 0.01,
            "Particles already in the air keep flying.")
        for frame in 91...240 { audio.advance(system, to: Double(frame) / 60, spectrum: .silent) }
        XCTAssertEqual(living(system, at: 4, audio: audio), 0)
        audio.advance(system, to: 100, spectrum: uniform(1))
        XCTAssertLessThanOrEqual(living(system, at: 100, audio: audio), 15, "A long pause must not cause a burst.")
    }

    func testAudioEmissionNeverExceedsCapacity() {
        var system = particleFixture(maxCount: 10)
        system.emissionRate = 600
        system.audioEmission = SceneAudioResponse(mode: 3, bounds: [0, 1], exponent: 1)
        let audio = SceneParticleAudioState()
        for frame in 0...300 { audio.advance(system, to: Double(frame) / 60, spectrum: uniform(1)) }
        XCTAssertEqual(living(system, at: 5, audio: audio), 10)
    }

    func testAudioDrivenVortexPushesInProportionToLoudness() {
        let vortex = SceneParticleForce.vortex(center: .zero, followsPointer: false, inner: 0, outer: 100,
            speedInner: 200, speedOuter: 200)
        let force = SceneParticleForce.audioDriven(vortex, SceneAudioResponse(mode: 3, bounds: [0, 1], exponent: 1))
        func push(_ spectrum: SceneAudioSpectrum?) -> Double {
            force.acceleration(position: SIMD2(10, 0), time: 0, seed: 1, pointer: nil, spectrum: spectrum).y
        }
        XCTAssertEqual(push(nil), 0)
        XCTAssertEqual(push(.silent), 0)
        XCTAssertEqual(push(uniform(0.5)), -100, accuracy: 0.001)
        XCTAssertEqual(push(uniform(1)), -200, accuracy: 0.001)
    }

    func testTurbulentVelocityKeepsTheLevelFromBirth() {
        var system = particleFixture(maxCount: 4)
        system.emissionRate = 1
        system.turbulentVelocities = [SceneParticleTurbulentVelocity(speed: 100...100, deviation: .pi,
            forwardAngle: 0, timeScale: 1, phase: 0...3,
            audio: SceneAudioResponse(mode: 3, bounds: [0, 1], exponent: 1))]
        let audio = SceneParticleAudioState()
        for frame in 0...30 { audio.advance(system, to: Double(frame) / 60, spectrum: uniform(1)) }
        let before = system.snapshot(index: 0, time: 0.5, canvasSize: canvas, audio: audio).velocity
        for frame in 31...60 { audio.advance(system, to: Double(frame) / 60, spectrum: .silent) }
        let after = system.snapshot(index: 0, time: 1, canvasSize: canvas, audio: audio).velocity
        XCTAssertEqual(before.dx, after.dx, accuracy: 0.0001)
        XCTAssertEqual(before.dy, after.dy, accuracy: 0.0001)
    }

    // MARK: - Installed scenes

    func testSquidwardBarsFollowAnInjectedSpectrum() async throws {
        let (document, settings) = try await loadInstalledScene("3803547930")
        XCTAssertTrue(document.usesAudioSpectrum)
        let size = CGSize(width: 640, height: 360)
        let off = try await frame(document, settings, nil, size)
        let silent = try await frame(document, settings, .silent, size)
        XCTAssertEqual(changedColumns(off, silent, size).count, 0, "Silence must look like capture being off.")

        let bass = try await frame(document, settings, uniform(1, bands: 0..<16), size)
        let treble = try await frame(document, settings, uniform(1, bands: 48..<64), size)
        let half = try await frame(document, settings, uniform(0.5), size)
        let loud = try await frame(document, settings, uniform(1), size)
        attach(loud, size, "Squidward-Loud")
        attach(silent, size, "Squidward-Silent")
        let bassColumns = changedColumns(silent, bass, size), trebleColumns = changedColumns(silent, treble, size)
        let halfColumns = changedColumns(silent, half, size), loudColumns = changedColumns(silent, loud, size)
        XCTAssertGreaterThan(bassColumns.count, 20)
        XCTAssertGreaterThan(trebleColumns.count, 20)
        XCTAssertLessThan(bassColumns.min() ?? 999, trebleColumns.min() ?? 0, "Bass bars are on the left.")
        XCTAssertGreaterThan(loudColumns.count, halfColumns.count, "Louder sound draws taller bars.")
        XCTAssertGreaterThan(halfColumns.count, 0)
    }

    func testItadoriBarsFollowAnInjectedSpectrum() async throws {
        let (document, settings) = try await loadInstalledScene("2262867800")
        XCTAssertTrue(document.usesAudioSpectrum)
        let size = CGSize(width: 640, height: 360)
        let off = try await frame(document, settings, nil, size)
        let silent = try await frame(document, settings, .silent, size)
        XCTAssertEqual(changedColumns(off, silent, size).count, 0)
        let half = try await frame(document, settings, uniform(0.5), size)
        let loud = try await frame(document, settings, uniform(1), size)
        attach(loud, size, "Itadori-Loud")
        attach(silent, size, "Itadori-Silent")
        XCTAssertGreaterThan(changedColumns(silent, half, size).count, 0)
        XCTAssertGreaterThan(changedColumns(silent, loud, size).count, changedColumns(silent, half, size).count)
    }

    func testPastelBloomStarsFollowAnInjectedSpectrum() async throws {
        let (document, settings) = try await loadInstalledScene("3494484288")
        XCTAssertTrue(document.usesAudioSpectrum)
        let stars = document.particleSystems.filter { $0.id.hasPrefix("369-") }
        XCTAssertEqual(stars.count, 2, "Both audio-driven emitters are imported.")
        for system in stars {
            XCTAssertNotNil(system.audioEmission)
            XCTAssertNotNil(system.turbulentVelocities.first?.audio)
        }
        XCTAssertFalse(document.diagnostics.entries.contains { $0.message.contains("audio-driven") })

        // The stars refract what is behind them, so they need a background that is not black.
        let isolated = SceneRenderDocument(startedAt: Date(), canvasSize: document.canvasSize,
            backgroundColor: Color(.sRGB, red: 0.2, green: 0.2, blue: 0.2, opacity: 1),
            sceneSettings: SceneSceneSettings(), cameraTransforms: nil, perspectiveFocalLength: 1000,
            layers: [], particleSystems: stars, objectCount: 1, particleCount: 1, effectCount: 0,
            soundCount: 0, diagnostics: ScenePlayerDiagnostics())
        let size = CGSize(width: 640, height: 360)
        func light(_ spectrum: SceneAudioSpectrum?, name: String) async throws -> Int {
            settings.scriptRuntime?.setAudioSpectrum(spectrum)
            let renderer = MetalSceneCanvasView.Coordinator(document: isolated, settings: settings)
            for step in 0..<45 { _ = try await renderer.renderFrameForTesting(size: size, elapsed: Double(step) / 30) }
            let pixels = read(try await renderer.renderFrameForTesting(size: size, elapsed: 1.5))
            attach(pixels, size, name)
            return stride(from: 0, to: pixels.count, by: 4).reduce(0) { $0 + Int(pixels[$1]) + Int(pixels[$1 + 1]) }
        }
        let off = try await light(nil, name: "Pastel-Stars-Off")
        let silent = try await light(.silent, name: "Pastel-Stars-Silent")
        let treble = try await light(uniform(1, bands: 32..<64), name: "Pastel-Stars-Treble")
        let medium = try await light(uniform(0.7), name: "Pastel-Stars-Medium")
        let loud = try await light(uniform(1), name: "Pastel-Stars-Loud")
        XCTAssertEqual(silent, off)
        XCTAssertEqual(treble, off, "These emitters listen to the two lowest bands.")
        XCTAssertGreaterThan(medium, off)
        XCTAssertGreaterThan(loud, medium)

        let quietScene = try await frame(document, settings, .silent, size)
        let mediumScene = try await frame(document, settings, uniform(0.7), size, frames: 45)
        attach(mediumScene, size, "Pastel-Scene-Medium")
        XCTAssertGreaterThan(changedColumns(quietScene, mediumScene, size).count, 1000)
        let loudScene = try await frame(document, settings, uniform(1), size, frames: 45)
        attach(quietScene, size, "Pastel-Scene-Silent")
        attach(loudScene, size, "Pastel-Scene-Loud")
    }

    // MARK: - Helpers

    private let canvas = CGSize(width: 64, height: 64)

    private func uniform(_ value: Double, bands: Range<Int> = 0..<64) -> SceneAudioSpectrum {
        let values = (0..<64).map { bands.contains($0) ? value : 0 }
        return SceneAudioSpectrum(left: values, right: values)
    }

    private func tone(_ frequency: Double, rate: Double) -> [Float] {
        (0..<Int(rate * SceneAudioAnalyzer.window)).map { Float(0.5 * sin(2 * .pi * frequency * Double($0) / rate)) }
    }

    private func living(_ system: SceneParticleSystem, at time: Double, audio: SceneParticleAudioState) -> Int {
        (0..<system.maxCount).filter {
            system.snapshot(index: $0, time: time, canvasSize: canvas, audio: audio).size.width > 0
        }.count
    }

    private func particleFixture(maxCount: Int) -> SceneParticleSystem {
        SceneParticleSystem(id: "audio", origin: CGPoint(x: 32, y: 32), zIndex: 0,
            style: .generic, maxCount: maxCount, lifeRange: 2...2, sizeRange: 20...20,
            velocityMin: CGVector(dx: 100, dy: 0), velocityMax: CGVector(dx: 100, dy: 0),
            gravity: .zero, emitterShape: .box, emitterSize: .zero, colorMin: .white,
            colorMax: .white, fadeIn: 0, fadeOut: 0, opacity: 1, prewarmTime: 0,
            sizeChange: nil, oscillationMask: .zero, oscillationScaleRange: 0...0,
            oscillationFrequencyRange: 0...0, seed: 1, spriteFrames: [], spriteAspectRatio: 1,
            renderMode: .sprite, additiveBlending: false, trailLength: 0.02,
            rotationRange: 0...0, angularVelocityRange: 0...0)
    }

    private func loadInstalledScene(_ id: String) async throws -> (SceneRenderDocument, SceneRenderDebugSettings) {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
            "Library/Application Support/Steam/steamapps/workshop/content/431960/\(id)")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Scene \(id) is not installed.") }
        let model = SceneWallpaperModel()
        let runtime = SceneScriptRuntime()
        // Clocks in these scenes run; compared frames must show the same time.
        let now = Date()
        runtime.wallClockProvider = { now }
        runtime.waitsForScripts = true
        await model.load(project: try WallpaperProjectLoader.loadProject(at: url), textureSelectionMode: .automatic,
            scriptRuntime: runtime, audioSettings: SceneAudioSettings())
        model.stopAudio()
        guard case .loaded(let document) = model.state else { throw CocoaError(.coderReadCorrupt) }
        return (document, SceneRenderDebugSettings(showBaseContent: true, showEffectOverlays: true,
            showParticles: true, showHoverInspector: false, showLayerLab: false, layerLabTargetID: "",
            layerLabEffectIndex: 0, forceNormalBlend: false, overlayStrength: 1, rayBlur: 1,
            cursorParallaxStrength: 1, colorAdjustmentStrength: 1, textScale: 1, playbackSpeed: 1,
            wallpaperProperties: .default, enableDirectMetalShake: true, directMetalAnimationRate: 1,
            scriptRuntime: runtime, effectTimingProfiler: nil, frameTimingProfiler: nil))
    }

    private func frame(_ document: SceneRenderDocument, _ settings: SceneRenderDebugSettings,
        _ spectrum: SceneAudioSpectrum?, _ size: CGSize, frames: Int = 1) async throws -> [UInt8] {
        settings.scriptRuntime?.setAudioSpectrum(spectrum)
        let renderer = MetalSceneCanvasView.Coordinator(document: document, settings: settings)
        for step in 1..<max(2, frames) where frames > 1 {
            _ = try await renderer.renderFrameForTesting(size: size, elapsed: 1 + Double(step - frames) / 30)
        }
        return read(try await renderer.renderFrameForTesting(size: size, elapsed: 1))
    }

    /// One entry per clearly changed pixel, holding its column.
    private func changedColumns(_ a: [UInt8], _ b: [UInt8], _ size: CGSize) -> [Int] {
        stride(from: 0, to: a.count, by: 4).compactMap { offset in
            let difference = (0..<3).map { abs(Int(a[offset + $0]) - Int(b[offset + $0])) }.max() ?? 0
            return difference > 12 ? offset / 4 % Int(size.width) : nil
        }
    }

    private func read(_ texture: MTLTexture) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        texture.getBytes(&bytes, bytesPerRow: texture.width * 4,
            from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        return bytes
    }

    private func attach(_ frame: [UInt8], _ size: CGSize, _ name: String) {
        guard let provider = CGDataProvider(data: Data(frame) as CFData),
            let image = CGImage(width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                bitsPerPixel: 32, bytesPerRow: Int(size.width) * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
            let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: UTType.png.identifier)
        attachment.name = "Audio-\(name).png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private final class SyntheticAudioSource: SystemAudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private let samples: SystemAudioSamples
    private var startCount = 0
    private var stopCount = 0

    init(samples: [Float], sampleRate: Double) {
        self.samples = SystemAudioSamples(left: samples, right: samples, sampleRate: sampleRate)
    }

    var starts: Int { lock.withLock { startCount } }
    var stops: Int { lock.withLock { stopCount } }

    func start(onFailure: @escaping @Sendable (String) -> Void) { lock.withLock { startCount += 1 } }
    func stop() { lock.withLock { stopCount += 1 } }
    func latest(duration: Double) -> SystemAudioSamples? { samples }
}
