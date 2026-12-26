@preconcurrency import Metal
@preconcurrency import MetalKit
import AppKit
import Accelerate
import SwiftUI
import simd
import AVFoundation
import CoreVideo
import CryptoKit

/// One persistent MTKView per display composites scene layers and translated
/// effect passes. Unsupported content is reported through scene diagnostics.
struct MetalSceneCanvasView: NSViewRepresentable {
    let document: SceneRenderDocument
    let debugSettings: SceneRenderDebugSettings
    let frameRate: Double
    let muted: Bool

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(document: document, settings: debugSettings)
        coordinator.isMuted = muted
        return coordinator
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MetalRenderContext.shared.device)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .invalid
        // Full-composition and post-processing utility layers sample the frame
        // rendered so far. Their drawable must therefore be shader-readable.
        view.framebufferOnly = false
        view.autoResizeDrawable = false
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.preferredFramesPerSecond = max(1, Int(frameRate.rounded()))
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        context.coordinator.isMuted = muted
        context.coordinator.update(document: document, settings: debugSettings)
        view.preferredFramesPerSecond = max(1, Int(frameRate.rounded()))
        let budget = WallpaperPlaybackPolicyController.shared.budget
        view.isPaused = budget.isSuspended
        context.coordinator.updateDrawableSize(for: view)
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        private struct Vertex {
            var x: Float
            var y: Float
            var z: Float
            var u: Float
            var v: Float
            var auxiliary0: Float
            var auxiliary1: Float

            init(position: SIMD2<Float>, textureCoordinate: SIMD2<Float>) {
                x = position.x
                y = position.y
                z = 0
                u = textureCoordinate.x
                v = textureCoordinate.y
                auxiliary0 = 0
                auxiliary1 = 1
            }
        }

        private let renderContext = MetalRenderContext.shared
        private let inFlight = DispatchSemaphore(value: 3)
        private var pipeline: MTLRenderPipelineState?
        private var compositionPipelines: [SceneShaderPassBlend: MTLRenderPipelineState] = [:]
        private var colorBlendPipelines: [Int: MTLRenderPipelineState] = [:]
        private var imageTexturesByDigest: [String: MTLTexture] = [:]
        private var sharedImageTextures: [ObjectIdentifier: (NSImage, MTLTexture)] = [:]
        private var particleScriptClocks: [String: (time: Double, simulation: Double)] = [:]
        private var particleTextures: [String: [MTLTexture]] = [:]
        private var particleNormalTextures: [String: [MTLTexture]] = [:]
        private var puppetStraightAlphaPipeline: MTLRenderPipelineState?
        private var particleRefractionPipelines: [Bool: MTLRenderPipelineState] = [:]
        private var particleFallbackTexture: MTLTexture?
        private var textTextures: [String: (key: String, texture: MTLTexture)] = [:]
        private var sampler: MTLSamplerState?
        private var textureSamplers: [UInt32: MTLSamplerState] = [:]

        // Thread-safety locks for sharing dictionaries between the main thread
        // (prebakeTextures) and the Metal draw thread.
        private let texturesLock = NSLock()
        private var textures: [String: MTLTexture] = [:]

        private var document: SceneRenderDocument
        private var settings: SceneRenderDebugSettings
        private var frameWindowRendered = 0
        private var frameWindowMissed = 0
        private var lastFrameTimestamp: CFTimeInterval?
        private var frameViewport = CGSize(width: 1, height: 1)
        private var frameElapsed: TimeInterval = 0
        private var viewportBasis: (size: CGSize, origin: SIMD2<Float>, x: SIMD2<Float>, y: SIMD2<Float>)?
        private var frameParallaxDisplacement = CGPoint.zero
        private var lastParallaxTime: TimeInterval?
        private var lastDrawnPointer: CGPoint?
        private var capturedComposites: [Int: MTLTexture] = [:]
        private var mouseEmitterHistory = SceneParticleEmitterHistory()
        private let particleForces = SceneParticleForceCache()
        private let particleTrails = SceneParticleTrailHistory()
        private let particleAudio = SceneParticleAudioState()
        private var usesAudioSpectrum = false
        private var framePointer = CGPoint.zero
        private var scriptPointerWasDown = false
        private var pressedScriptObjectID: Int?
        private var hoveredScriptObjectID: Int?
        private var framePointerIsDown = false
        private var puppetPhysics: [String: ScenePuppetPhysicsState] = [:]
        private var frameEffectLayer: SceneRenderLayer?
        /// Layer pixels per pixel of the texture its effects run on.
        private var frameEffectReduction = 1.0
        private var coverTextures: [UUID: MTLTexture] = [:]
        private var lightingPipeline: MTLRenderPipelineState?
        private var frameDuration = 1.0 / 60
        /// The screen as it was before the current layer, for effects that blend with it.
        private var frameBackdrop: MTLTexture?
        private var passProjectsVertices: [String: Bool] = [:]
        private var reportedLimitations = Set<String>()

        private var passPipelines: [String: MTLRenderPipelineState] = [:]
        private var passUniformLayouts: [String: [SceneShaderStage: [Int: SceneShaderUniformLayout]]] = [:]
        // Mirror the three permitted in-flight command buffers. Sharing one
        // scratch texture pool between live frames lets later effect passes
        // overwrite textures the GPU is still sampling from an earlier frame.
        private var scratchTextureBanks = Array(
            repeating: [String: [MTLTexture]](),
            count: 3)
        private var activeScratchBankIndex = 0
        private var nextScratchBankIndex = 0
        private var renderTargetTexturesThisFrame: [String: MTLTexture] = [:]
        private var effectHistoryTextures: [String: MTLTexture] = [:]
        private var bloomPipelines: [String: MTLRenderPipelineState] = [:]
        private var activeRenderTargetIDs = Set<String>()

        // Video layer support: one AVPlayer + video output per URL.
        private struct VideoLayerState {
            let player: AVPlayer
            let output: AVPlayerItemVideoOutput

            nonisolated(unsafe) static let pixelBufferSettings: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
        }
        private var videoPlayers: [URL: VideoLayerState] = [:]
        /// Videos inside a scene can carry sound of their own.
        var isMuted = false {
            didSet { videoPlayers.values.forEach { $0.player.isMuted = isMuted } }
        }
        private var videoTextureCache: CVMetalTextureCache?

        init(document: SceneRenderDocument, settings: SceneRenderDebugSettings) {
            self.document = document
            self.settings = settings
            super.init()
            usesAudioSpectrum = document.usesAudioSpectrum
            pipeline = makePipeline()
            sampler = makeSampler()
            if let device = MetalRenderContext.shared.device {
                var cache: CVMetalTextureCache?
                CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
                videoTextureCache = cache
            }
            prebakeTextures(for: document)
        }

        func update(document: SceneRenderDocument, settings: SceneRenderDebugSettings) {
            if self.document.startedAt != document.startedAt {
                textures.removeAll()
                sharedImageTextures.removeAll()
                imageTexturesByDigest.removeAll()
                scratchTextureBanks = Array(repeating: [:], count: 3)
                renderTargetTexturesThisFrame.removeAll()
                capturedComposites.removeAll()
                textTextures.removeAll()
                particleTextures.removeAll()
                particleScriptClocks.removeAll()
                particleForces.removeAll()
                particleTrails.removeAll()
                particleAudio.removeAll()
                usesAudioSpectrum = document.usesAudioSpectrum
                particleNormalTextures.removeAll()
                reportedLimitations.removeAll()
                effectHistoryTextures.removeAll()
                puppetPhysics.removeAll()
                frameParallaxDisplacement = .zero
                lastParallaxTime = nil
                mouseEmitterHistory = SceneParticleEmitterHistory()
                scriptPointerWasDown = false; pressedScriptObjectID = nil
            }
            self.document = document
            self.settings = settings
            prebakeTextures(for: document)
        }

        /// Converts every NSImage in the document to an MTLTexture while on the main thread.
        /// Called from updateNSView(_:context:) which SwiftUI guarantees runs on the main thread.
        private func prebakeTextures(for document: SceneRenderDocument) {
            guard let loader = renderContext.textureLoader else { return }
            for layer in document.layers {
                if case .puppet(let puppet) = layer.content, !puppet.model.hasDecodedSkinning {
                    reportLimitation("puppet/\(layer.id)", "\(layer.debugDisplayName): puppet animation data could not be decoded; the source texture is shown.")
                }
            }
            for layer in document.layers {
                if case .puppet(let puppet) = layer.content, puppet.model.animationDecodeFailed {
                    reportLimitation("puppet-clips/\(layer.id)", "\(layer.debugDisplayName): puppet keyframes could not be decoded; the rest mesh is shown.")
                }
                if case .puppet(let puppet) = layer.content, puppet.model.usesBonePhysics {
                    reportLimitation("puppet-physics/\(layer.id)", puppet.dragInteraction != nil
                        ? "\(layer.debugDisplayName): bone dragging uses native spring physics; complex constraints and arbitrary bone scripts may differ from Wallpaper Engine."
                        : "\(layer.debugDisplayName): bone physics beyond authored keyframes is not yet implemented.")
                }
            }
            for system in document.particleSystems where particleTextures[system.id] == nil {
                particleTextures[system.id] = system.spriteFrames.compactMap {
                    makeMTLTexture(from: .image($0), loader: loader, extendsColor: true)
                }
                particleNormalTextures[system.id] = system.refraction?.normalFrames.compactMap {
                    makeMTLTexture(from:.image($0),loader:loader)
                }
            }
            if particleFallbackTexture == nil {
                let sprite = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
                    NSColor.white.setFill()
                    NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
                    return true
                }
                particleFallbackTexture = makeMTLTexture(from: .image(sprite), loader: loader)
            }
            for layer in document.layers {
                if let mask = layer.baseMaskImage, textures["mask/\(layer.id)"] == nil {
                    textures["mask/\(layer.id)"] = makeMTLTexture(from: .image(mask), loader: loader)
                }
                let baseKey = "layer/\(layer.id)"

                texturesLock.lock()
                let needsBaseTexture = textures[baseKey] == nil
                texturesLock.unlock()

                if needsBaseTexture {
                    let tex = makeMTLTexture(from: layer.content, loader: loader)
                    texturesLock.lock()
                    textures[baseKey] = tex
                    texturesLock.unlock()
                }

                for (effectIndex, effect) in layer.effects.enumerated() {
                    for pass in effect.shaderPasses {
                    for (texIndex, content) in pass.textureContentsByIndex {
                        let key = "effect/\(layer.id)/\(effectIndex)/\(pass.index)/\(texIndex)"

                        texturesLock.lock()
                        let needsEffectTexture = textures[key] == nil
                        texturesLock.unlock()

                        if needsEffectTexture {
                            let tex = makeEffectMTLTexture(from: content, loader: loader)
                            texturesLock.lock()
                            textures[key] = tex
                            texturesLock.unlock()
                        }

                        if case .renderTarget(let target) = content {
                            prebakeRenderTargetEffectTextures(target, loader: loader)
                        }
                    }
                    }
                }
            }
        }

        private func prebakeRenderTargetEffectTextures(
            _ target: SceneEffectRenderTargetContent,
            loader: MTKTextureLoader
        ) {
            for (effectIndex, effect) in target.effects.enumerated() {
                for pass in effect.shaderPasses {
                for (textureIndex, content) in pass.textureContentsByIndex {
                    let key = "renderTargetEffect/\(target.id)/\(effectIndex)/\(pass.index)/\(textureIndex)"
                    texturesLock.lock()
                    let needsTexture = textures[key] == nil
                    texturesLock.unlock()
                    guard needsTexture else { continue }
                    let texture = makeEffectMTLTexture(from: content, loader: loader)
                    texturesLock.lock()
                    textures[key] = texture
                    texturesLock.unlock()
                }
                }
            }
        }

        private func cgImage(from nsImage: NSImage) -> CGImage? {
            guard let source = nsImage.cgImage(
                forProposedRect: nil,
                context: nil,
                hints: nil)
            else { return nil }
            // MTKTextureLoader preserves the source bitmap's channel layout. A
            // grayscale+alpha PNG would therefore become an RG texture, and MSL
            // sampling would interpret its alpha channel as green while returning
            // an implicit alpha of one. Normalize every scene asset to RGBA so
            // transparent sprites retain their intended channel semantics.
            let width = max(1, source.width)
            let height = max(1, source.height)
            guard let ctx = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let data = ctx.data else { return nil }
            // Wallpaper Engine shaders expect straight-alpha inputs. Core Graphics
            // draws premultiplied RGBA; undo that once on upload, rather than
            // multiplying semi-transparent edges a second time during composition.
            var buffer = vImage_Buffer(data: data, height: vImagePixelCount(height),
                width: vImagePixelCount(width), rowBytes: ctx.bytesPerRow)
            var destination = buffer
            guard vImageUnpremultiplyData_RGBA8888(&buffer, &destination, vImage_Flags(kvImageNoFlags))
                == kvImageNoError else { return nil }
            let bytes = Data(bytes: data, count: ctx.bytesPerRow * height)
            guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
            return CGImage(width: width, height: height, bitsPerComponent: 8,
                bitsPerPixel: 32, bytesPerRow: ctx.bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }

        /// Core Graphics leaves fully transparent pixels black, and linear sampling would mix that
        /// black into the edge of a sprite. Gives those pixels the color of their visible neighbors.
        static func extendingColor(of image: CGImage) -> CGImage {
            guard image.bitsPerPixel == 32, let source = image.dataProvider?.data as Data? else { return image }
            let width = image.width, height = image.height, row = image.bytesPerRow
            guard source.count >= row * height else { return image }
            var output = source
            source.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                output.withUnsafeMutableBytes { (result: UnsafeMutableRawBufferPointer) in
                    for y in 0..<height {
                        for x in 0..<width where input[y * row + x * 4 + 3] == 0 {
                            var red = 0, green = 0, blue = 0, count = 0
                            for ny in max(0, y - 1)...min(height - 1, y + 1) {
                                for nx in max(0, x - 1)...min(width - 1, x + 1) {
                                    let n = ny * row + nx * 4
                                    guard input[n + 3] != 0 else { continue }
                                    red += Int(input[n]); green += Int(input[n + 1]); blue += Int(input[n + 2])
                                    count += 1
                                }
                            }
                            guard count > 0 else { continue }
                            let i = y * row + x * 4
                            result[i] = UInt8(red / count)
                            result[i + 1] = UInt8(green / count)
                            result[i + 2] = UInt8(blue / count)
                        }
                    }
                }
            }
            guard let provider = CGDataProvider(data: output as CFData) else { return image }
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: image.bitmapInfo, provider: provider,
                decode: nil, shouldInterpolate: true, intent: .defaultIntent) ?? image
        }

        private func makeMTLTexture(
            from content: SceneRenderLayer.Content,
            loader: MTKTextureLoader,
            extendsColor: Bool = false
        ) -> MTLTexture? {
            let nsImage: NSImage
            switch content {
            case .image(let src):
                nsImage = src
            case .puppet(let puppet):
                nsImage = NSImage(
                    cgImage: puppet.textureCGImage,
                    size: NSSize(
                        width: puppet.textureCGImage.width,
                        height: puppet.textureCGImage.height))
            case .video, .text:
                return nil
            }
            let identity = ObjectIdentifier(nsImage)
            if let cached = sharedImageTextures[identity] { return cached.1 }
            guard let straight = cgImage(from: nsImage) else { return nil }
            let cg = extendsColor ? Self.extendingColor(of: straight) : straight
            guard let data = cg.dataProvider?.data else { return nil }
            let digest = "\(cg.width)x\(cg.height)/\(SHA256.hash(data: data as Data))"
            if let cached = imageTexturesByDigest[digest] {
                sharedImageTextures[identity] = (nsImage, cached)
                return cached
            }
            let texture = try? loader.newTexture(cgImage: cg, options: [
                .SRGB: false,
                .generateMipmaps: false,
                .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                .textureStorageMode: NSNumber(value: MTLStorageMode.shared.rawValue),
            ])
            if let texture {
                sharedImageTextures[identity] = (nsImage, texture)
                imageTexturesByDigest[digest] = texture
            }
            return texture
        }

        private func makeEffectMTLTexture(
            from content: SceneEffectTextureContent,
            loader: MTKTextureLoader
        ) -> MTLTexture? {
            switch content {
            case .image(let img):
                return makeMTLTexture(from: .image(img), loader: loader)
            case .renderTarget(let rt):
                return makeMTLTexture(from: .image(rt.sourceImage), loader: loader)
            case .video:
                return nil
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            recordFrameArrival(targetFPS: max(1, view.preferredFramesPerSecond))
            // SwiftUI commonly performs the first updateNSView call before assigning the
            // representable's final bounds. Because autoResizeDrawable is disabled to honor
            // the playback resolution budget, refresh the target here after layout as well.
            updateDrawableSize(for: view)
            guard !WallpaperPlaybackPolicyController.shared.budget.isSuspended,
                  let drawable = view.currentDrawable,
                  let descriptor = view.currentRenderPassDescriptor,
                  let commandQueue = renderContext.commandQueue,
                  let commandBuffer = commandQueue.makeCommandBuffer(),
                  let pipeline,
                  let sampler,
                  let device = renderContext.device else { return }

            _ = inFlight.wait(timeout: .distantFuture)
            activeScratchBankIndex = nextScratchBankIndex
            nextScratchBankIndex = (nextScratchBankIndex + 1) % scratchTextureBanks.count
            commandBuffer.addCompletedHandler { [inFlight] _ in inFlight.signal() }

            if usesAudioSpectrum {
                settings.scriptRuntime?.setAudioSpectrum(SystemAudioMonitor.shared.spectrum(
                    isVisible: view.window?.occlusionState.contains(.visible) == true))
            }
            let elapsed = Date().timeIntervalSince(document.startedAt)
                * max(0, settings.playbackSpeed)
            // Each display remembers its own last frame; the tracker is shared by all of them.
            let sampled = SceneMouseTracker.shared.snapshot(referenceFrame: pointerReferenceFrame(for: view))
            let pointerSnapshot = ScenePointerSnapshot(normalizedPosition: sampled.normalizedPosition,
                normalizedPreviousPosition: lastDrawnPointer ?? sampled.normalizedPosition,
                isMouseDown: sampled.isMouseDown, clickPulse: sampled.clickPulse)
            lastDrawnPointer = sampled.normalizedPosition
            encodeFrame(
                commandBuffer: commandBuffer,
                descriptor: descriptor,
                elapsed: elapsed,
                pointerSnapshot: pointerSnapshot,
                pipeline: pipeline,
                sampler: sampler,
                device: device,
                applyShaderEffects: true)
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }

        func updateDrawableSize(for view: MTKView, resolutionScale overrideScale: Double? = nil) {
            let backingScale = view.window?.backingScaleFactor
                ?? NSScreen.main?.backingScaleFactor
                ?? 2
            let resolutionScale = overrideScale
                ?? WallpaperPlaybackPolicyController.shared.budget.resolutionScale
            let size = CGSize(
                width: max(1, view.bounds.width * backingScale * resolutionScale),
                height: max(1, view.bounds.height * backingScale * resolutionScale))
            guard abs(view.drawableSize.width - size.width) > 0.5
                    || abs(view.drawableSize.height - size.height) > 0.5
            else { return }
            view.drawableSize = size
        }

        private func encodeFrame(
            commandBuffer: MTLCommandBuffer,
            descriptor: MTLRenderPassDescriptor,
            elapsed: TimeInterval,
            pointerSnapshot: ScenePointerSnapshot,
            pipeline: MTLRenderPipelineState,
            sampler: MTLSamplerState,
            device: MTLDevice,
            applyShaderEffects: Bool
        ) {
            frameViewport = CGSize(width: descriptor.colorAttachments[0].texture?.width ?? 1,
                height: descriptor.colorAttachments[0].texture?.height ?? 1)
            if elapsed > frameElapsed { frameDuration = min(0.1, elapsed - frameElapsed) }
            frameElapsed = elapsed
            viewportBasis = nil
            framePointer = pointerSnapshot.normalizedPosition
            framePointerIsDown = pointerSnapshot.isMouseDown
            let targetParallax = document.sceneSettings.parallaxDisplacement(at: elapsed,
                settings: settings, pointerPosition: framePointer)
            let delay = document.sceneSettings.cameraParallaxDelay
            if let previous = lastParallaxTime, elapsed > previous, delay > 0, document.sceneSettings.isParallaxEnabled(at: elapsed, settings: settings) {
                let response = 1 - exp(-min(elapsed - previous, 0.1) / delay)
                frameParallaxDisplacement.x += (targetParallax.x - frameParallaxDisplacement.x) * response
                frameParallaxDisplacement.y += (targetParallax.y - frameParallaxDisplacement.y) * response
            } else {
                frameParallaxDisplacement = targetParallax
            }
            lastParallaxTime = elapsed
            do {
                let canvas = document.canvasSize
                let center = viewportPosition(.zero, canvasSize: canvas)
                let xAxis = viewportPosition(CGPoint(x: canvas.width, y: 0), canvasSize: canvas) - center
                let yAxis = viewportPosition(CGPoint(x: 0, y: canvas.height), canvasSize: canvas) - center
                let delta = SIMD2(Float(framePointer.x), Float(framePointer.y)) - center
                let determinant = xAxis.x * yAxis.y - yAxis.x * xAxis.y
                if abs(determinant) > 0.000001 {
                    let position = CGPoint(x: Double((delta.x * yAxis.y - yAxis.x * delta.y) / determinant) * canvas.width,
                        y: Double((xAxis.x * delta.y - delta.x * xAxis.y) / determinant) * canvas.height)
                    let lifetime = document.particleSystems.filter { $0.mouseEmitterOffset != nil }
                        .map { $0.lifeRange.upperBound }.max() ?? 3
                    settings.scriptRuntime?.cursorScenePosition = CGPoint(x: position.x, y: canvas.height - position.y)
                    mouseEmitterHistory.record(time: elapsed, position: position, retention: lifetime + 0.2)
                }
            }
            if let runtime = settings.scriptRuntime {
                dispatchPointerEvents(to: runtime, elapsed: elapsed)
                runtime.beginFrame(at: elapsed, screen: frameViewport, cursorIsDown: framePointerIsDown)
            }
            capturedComposites.removeAll(keepingCapacity: true)
            renderTargetTexturesThisFrame.removeAll(keepingCapacity: true)
            enum DrawItem {
                case layer(SceneRenderLayer)
                case particles(SceneParticleSystem)
                var zIndex: Double {
                    switch self {
                    case .layer(let layer): return layer.zIndex
                    case .particles(let system): return system.zIndex
                    }
                }
            }
            let layerItems = settings.showBaseContent
                ? document.layers.filter { $0.captureOnly || $0.isVisible(settings: settings) }.map(DrawItem.layer)
                : []
            let particleItems = settings.showParticles
                ? document.particleSystems.filter { $0.isVisible(settings: settings) }.map(DrawItem.particles) : []
            let items = (layerItems + particleItems).enumerated().sorted {
                $0.element.zIndex == $1.element.zIndex
                    ? $0.offset < $1.offset : $0.element.zIndex < $1.element.zIndex
            }.map(\.element)

            let fullScreenVertices = [
                Vertex(position: SIMD2<Float>(-1, -1), textureCoordinate: SIMD2<Float>(0, 1)),
                Vertex(position: SIMD2<Float>(-1, 1), textureCoordinate: SIMD2<Float>(0, 0)),
                Vertex(position: SIMD2<Float>(1, -1), textureCoordinate: SIMD2<Float>(1, 1)),
                Vertex(position: SIMD2<Float>(1, -1), textureCoordinate: SIMD2<Float>(1, 1)),
                Vertex(position: SIMD2<Float>(-1, 1), textureCoordinate: SIMD2<Float>(0, 0)),
                Vertex(position: SIMD2<Float>(1, 1), textureCoordinate: SIMD2<Float>(1, 0))
            ]

            var currentEncoder: MTLRenderCommandEncoder? = nil
            var hasStartedScreenPass = false

            func getOrMakeScreenEncoder() -> MTLRenderCommandEncoder? {
                if let currentEncoder { return currentEncoder }
                descriptor.colorAttachments[0].clearColor = clearColor
                descriptor.colorAttachments[0].loadAction = hasStartedScreenPass ? .load : .clear
                descriptor.colorAttachments[0].storeAction = .store
                guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
                    return nil
                }
                hasStartedScreenPass = true
                currentEncoder = enc
                return enc
            }

            _ = getOrMakeScreenEncoder()

            for item in items {
                if case .particles(let system) = item {
                    var background: MTLTexture?
                    if system.refraction != nil {
                        currentEncoder?.endEncoding(); currentEncoder = nil
                        if let screen = descriptor.colorAttachments[0].texture {
                            background = copyTexture(screen,commandBuffer:commandBuffer,device:device,excluding:[])
                        }
                    }
                    if let encoder = getOrMakeScreenEncoder() {
                        encodeParticles(system, elapsed: elapsed, encoder: encoder, sampler: sampler,background:background)
                    }
                    continue
                }
                guard case .layer(let layer) = item else { continue }
                let authoredGeometry = layer.resolvedState(at: elapsed, settings: settings)
                guard authoredGeometry.size.width > 0, authoredGeometry.size.height > 0 else { continue }
                frameEffectLayer = layer
                if layer.captureOnly, let id = layer.transformSource?.objectID {
                    currentEncoder?.endEncoding(); currentEncoder = nil
                    if let screen = descriptor.colorAttachments[0].texture,
                        let captured = captureCompositionRegion(screen, layer: layer, elapsed: elapsed,
                            commandBuffer: commandBuffer, pipeline: pipeline, sampler: sampler, device: device,
                            fullScreenVertices: fullScreenVertices) {
                        capturedComposites[id] = captured
                    }
                    continue
                }
                var baseTexture: MTLTexture?
                if case .video(let url) = layer.content {
                    baseTexture = videoTexture(for: url)
                } else if case .text(let text) = layer.content {
                    baseTexture = textTexture(for: layer, text: text, elapsed: elapsed)
                } else {
                    texturesLock.lock()
                    baseTexture = textures["layer/\(layer.id)"]
                    texturesLock.unlock()
                }
                if let property = layer.userTextureProperty,
                    let path = settings.scriptRuntime?.propertyValue(named: property)?.textValue, !path.isEmpty {
                    let url = path.hasPrefix("file:") ? URL(string: path) : URL(fileURLWithPath: path)
                    if let url {
                        if ["mp4", "mov", "m4v", "webm"].contains(url.pathExtension.lowercased()) {
                            baseTexture = videoTexture(for: url)
                        } else {
                            let key = "user-texture/\(url.path)"
                            if let cached = textures[key] { baseTexture = cached }
                            else if let image = NSImage(contentsOf: url), let loader = renderContext.textureLoader,
                                let texture = makeMTLTexture(from: .image(image), loader: loader) {
                                textures[key] = texture; baseTexture = texture
                            }
                        }
                    }
                }
                if case .puppet(let puppet) = layer.content, puppet.model.hasDecodedSkinning, let source = baseTexture {
                    currentEncoder?.endEncoding()
                    currentEncoder = nil
                    baseTexture = puppetTexture(puppet, layer: layer, source: source, elapsed: elapsed,
                        commandBuffer: commandBuffer, device: device, sampler: sampler) ?? source
                }
                guard let baseTexture else { continue }
                /// The picture as the scene's lights show it, no larger than it is displayed.
                func lit(_ source: MTLTexture) -> MTLTexture? {
                    guard let material = layer.lighting, let screen = descriptor.colorAttachments[0].texture else { return nil }
                    currentEncoder?.endEncoding()
                    currentEncoder = nil
                    let ratio = displayRatio(of: authoredGeometry, width: Double(source.width),
                        height: Double(source.height), screen: screen, elapsed: elapsed)
                    return litTexture(source, material: material, geometry: authoredGeometry,
                        width: max(1, Int(ceil(Double(source.width) * ratio))),
                        height: max(1, Int(ceil(Double(source.height) * ratio))),
                        elapsed: elapsed, commandBuffer: commandBuffer, device: device, sampler: sampler,
                        fullScreenVertices: fullScreenVertices)
                }

                struct ExecutableEffect {
                    let effect: SceneEffectInstance
                    let originalEffectIndex: Int
                    let passes: [SceneShaderRuntimePass]
                }

                var executableEffects: [ExecutableEffect] = []
                let activeEffects = applyShaderEffects
                    ? layer.rasterizedEffects(
                        showEffectOverlays: settings.showEffectOverlays,
                        settings: settings)
                    : []

                func appendPasses(from effect: SceneEffectInstance, index: Int) {
                    let passes = effect.shaderPasses.filter { pass in
                        if case .sourceTranslated = pass.supportStatus,
                            pass.compiledVertex != nil,
                            pass.compiledFragment != nil
                        {
                            return true
                        }
                        return false
                    }
                    guard !passes.isEmpty && passes.count == effect.shaderPasses.count else {
                        reportLimitation("effect/\(layer.id)/\(index)",
                            "\(layer.debugDisplayName): skipped \(effect.source) because its complete shader chain is unavailable.")
                        return
                    }
                    executableEffects.append(
                        ExecutableEffect(
                            effect: effect,
                            originalEffectIndex: index,
                            passes: passes))
                }

                var searchStartIndex = 0
                for activeEffect in activeEffects {
                    // Safe sequential matching for value-type struct elements
                    if let matchedIndex = layer.effects[searchStartIndex...].firstIndex(where: { $0.source == activeEffect.source }) {
                        searchStartIndex = matchedIndex + 1
                        appendPasses(from: activeEffect, index: matchedIndex)
                    }
                }

                let lowerAssetPath = layer.debugAssetPath?.lowercased() ?? ""
                // Wallpaper Engine also sets copybackground on ordinary image
                // layers. Only utility composition models replace their source
                // image with the framebuffer rendered so far.
                let readsScreenFramebuffer = lowerAssetPath.contains("composelayer")
                    || lowerAssetPath.contains("fullscreenlayer")
                    || lowerAssetPath.contains("projectlayer")

                if executableEffects.isEmpty {
                    // A utility composition layer is a framebuffer checkpoint, not
                    // a drawable gray/transparent image of its own.
                    if readsScreenFramebuffer { continue }
                    let shownTexture = lit(baseTexture) ?? baseTexture
                    guard let encoder = getOrMakeScreenEncoder() else { continue }
                    encoder.setRenderPipelineState(compositionPipeline(for: layer) ?? pipeline)
                    encoder.setFragmentSamplerState(sampler, index: 0)

                    let geometry = layer.resolvedState(at: elapsed, settings: settings)
                    let runtime = displayedRuntime(of: layer, at: elapsed)
                    let vertices = makeVertices(
                        geometry: geometry,
                        runtime: runtime,
                        canvasSize: document.canvasSize)
                    var opacity = Float(clamp(geometry.opacity * runtime.opacity, 0, 1))

                    encoder.setVertexBytes(
                        vertices,
                        length: MemoryLayout<Vertex>.stride * vertices.count,
                        index: 0)
                    encoder.setFragmentBytes(&opacity, length: MemoryLayout<Float>.stride, index: 0)
                    bindCompositionAppearance(layer: layer, runtime: runtime, encoder: encoder)
                    encoder.setFragmentTexture(shownTexture, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
                } else {
                    if let enc = currentEncoder {
                        enc.endEncoding()
                        currentEncoder = nil
                    }

                    var layerSource = baseTexture
                    if readsScreenFramebuffer {
                        guard let screenTexture = descriptor.colorAttachments[0].texture,
                            let captured = copyTexture(
                                screenTexture,
                                commandBuffer: commandBuffer,
                                device: device,
                                excluding: [])
                        else { continue }
                        layerSource = lowerAssetPath.contains("composelayer")
                            ? (captureCompositionRegion(captured, layer: layer, elapsed: elapsed,
                                commandBuffer: commandBuffer, pipeline: pipeline, sampler: sampler,
                                device: device, fullScreenVertices: fullScreenVertices) ?? captured)
                            : captured
                    }

                    // Evaluate image effects at their displayed pixel footprint rather
                    // than running every small layer at its original 4K resolution.
                    frameEffectReduction = 1
                    if !readsScreenFramebuffer, let screen = descriptor.colorAttachments[0].texture {
                        let ratio = displayRatio(of: authoredGeometry, width: Double(layerSource.width),
                            height: Double(layerSource.height), screen: screen, elapsed: elapsed)
                        if ratio < 0.99 {
                            // Shaders still see the authored size, so blur widths and pixel
                            // offsets keep their proportion to the picture.
                            frameEffectReduction = 1 / ratio
                            layerSource = resizeTexture(layerSource,
                                width: max(1, Int(ceil(Double(layerSource.width) * ratio))),
                                height: max(1, Int(ceil(Double(layerSource.height) * ratio))),
                                reservedTextures: [], commandBuffer: commandBuffer,
                                pipeline: pipeline, sampler: sampler, device: device,
                                fullScreenVertices: fullScreenVertices) ?? layerSource
                        }
                    }
                    layerSource = lit(layerSource) ?? layerSource
                    // A solid layer is a 2×2 image. Its effects need the layer's own size, and draw
                    // over its color instead of being tinted by it.
                    var isPaintedSolid = false
                    if lowerAssetPath.contains("solidlayer"), let screen = descriptor.colorAttachments[0].texture {
                        let size = layer.fallbackSize
                        let ratio = displayRatio(of: authoredGeometry, width: size.width, height: size.height,
                            screen: screen, elapsed: elapsed)
                        if let solid = solidTexture(
                            color: compositionTint(of: layer, runtime: displayedRuntime(of: layer, at: elapsed)),
                            width: max(1, Int(ceil(size.width * ratio))), height: max(1, Int(ceil(size.height * ratio))),
                            commandBuffer: commandBuffer, device: device) {
                            layerSource = solid
                            frameEffectReduction = 1 / ratio
                            isPaintedSolid = true
                        }
                    }
                    frameBackdrop = nil
                    if executableEffects.contains(where: { $0.effect.readsFramebuffer }),
                        let screen = descriptor.colorAttachments[0].texture {
                        frameBackdrop = copyTexture(screen, commandBuffer: commandBuffer, device: device,
                            excluding: [layerSource])
                    }
                    var processedTexture = layerSource
                    for executableEffect in executableEffects {
                        let effectInput = processedTexture
                        var sequentialSource = effectInput
                        let historyPrefix = "effect/\(layer.id)/\(executableEffect.originalEffectIndex)/"
                        var namedTargets: [String: MTLTexture] = [:]
                        loadPersistentBuffers(of: executableEffect.effect, historyPrefix: historyPrefix,
                            input: effectInput, reserved: [], into: &namedTargets, commandBuffer: commandBuffer,
                            pipeline: pipeline, sampler: sampler, device: device, fullScreenVertices: fullScreenVertices)
                        var commands = executableEffect.effect.graphCommands.sorted { $0.index < $1.index }
                        func executeCopies(before index: Int) {
                            while let command = commands.first, command.index < index {
                                commands.removeFirst()
                                if command.swaps {
                                    let source = namedTargets[command.source]
                                    namedTargets[command.source] = namedTargets[command.target]
                                    namedTargets[command.target] = source
                                    continue
                                }
                                let source = command.source == "previous" ? effectInput : namedTargets[command.source]
                                if let source, let copied = copyTexture(source, commandBuffer: commandBuffer,
                                    device: device, excluding: Array(namedTargets.values) + [effectInput, sequentialSource]) {
                                    namedTargets[command.target] = copied
                                }
                            }
                        }
                        var effectSucceeded = true

                        for pass in executableEffect.passes {
                            executeCopies(before: pass.index)
                            guard let passPipeline = self.pipeline(for: pass) else {
                                reportLimitation("pipeline/\(layer.id)/\(pass.shaderName)",
                                    "\(layer.debugDisplayName): could not create the Metal pipeline for \(pass.shaderName).")
                                effectSucceeded = false
                                break
                            }

                            var passTextures = resolvedTextureBindings(
                                for: pass,
                                textureNamespace: "effect/\(layer.id)",
                                effectIndex: executableEffect.originalEffectIndex,
                                sequentialSource: sequentialSource,
                                effectInput: effectInput,
                                namedTargets: namedTargets)
                            resolveRenderTargetTextures(
                                for: pass,
                                textures: &passTextures,
                                reservedTextures: [effectInput, sequentialSource] + Array(namedTargets.values),
                                commandBuffer: commandBuffer,
                                elapsed: elapsed,
                                pointerSnapshot: pointerSnapshot,
                                pipeline: pipeline,
                                sampler: sampler,
                                device: device,
                                fullScreenVertices: fullScreenVertices)
                            let activeInputs = Set((pass.compiledFragment?.reflection.textures.keys ?? Dictionary<String, Int>().keys)
                                .map { logicalTextureIndex(named: $0, pass: pass) })
                            let hasUnresolvedGraphInput = pass.inputBindings.keys.filter { activeInputs.contains($0) }.contains {
                                passTextures[$0] == nil
                            }
                            if hasUnresolvedGraphInput {
                                reportLimitation("input/\(layer.id)/\(pass.shaderName)",
                                    "\(layer.debugDisplayName): missing render graph input for \(pass.shaderName).")
                                effectSucceeded = false
                                break
                            }

                            let (outputWidth, outputHeight) = pass.outputBuffer.size(forInput: effectInput.width, effectInput.height)
                            let outputFormat = Self.pixelFormat(for: pass.outputBuffer)
                            let normalizedTarget = pass.outputTarget?.lowercased()
                            let reusableTarget = normalizedTarget.flatMap { namedTargets[$0] }
                            let inputTextures = Array(passTextures.values)
                            let destination: MTLTexture?
                            if let reusableTarget,
                                reusableTarget.width == outputWidth,
                                reusableTarget.height == outputHeight, reusableTarget.pixelFormat == outputFormat,
                                !inputTextures.contains(where: { $0 === reusableTarget })
                            {
                                destination = reusableTarget
                            } else {
                                destination = scratchTexture(
                                    width: outputWidth,
                                    height: outputHeight,
                                    pixelFormat: outputFormat,
                                    device: device,
                                    excluding: inputTextures + [effectInput] + Array(namedTargets.values))
                            }
                            guard let destination else {
                                effectSucceeded = false
                                break
                            }

                            let textureResolutions = textureResolutions(
                                effect: executableEffect.effect,
                                pass: pass,
                                boundTextures: passTextures)
                            let outputSize = CGSize(
                                width: destination.width,
                                height: destination.height)

                            let passDesc = MTLRenderPassDescriptor()
                            passDesc.colorAttachments[0].texture = destination
                            passDesc.colorAttachments[0].clearColor = MTLClearColor(
                                red: 0, green: 0, blue: 0, alpha: 0)
                            passDesc.colorAttachments[0].loadAction = .clear
                            passDesc.colorAttachments[0].storeAction = .store

                            guard let passEncoder = commandBuffer.makeRenderCommandEncoder(
                                descriptor: passDesc)
                            else {
                                effectSucceeded = false
                                break
                            }
                            passEncoder.setRenderPipelineState(passPipeline)
                            let passVertices = effectVertices(for: pass, resolutions: textureResolutions, clipQuad: fullScreenVertices)
                            passEncoder.setVertexBytes(
                                passVertices,
                                length: MemoryLayout<Vertex>.stride * passVertices.count,
                                index: 30)
                            bindTextures(
                                for: pass,
                                texturesByLogicalIndex: passTextures,
                                sampler: sampler,
                                encoder: passEncoder)
                            bindUniforms(
                                for: pass,
                                stage: .vertex,
                                elapsed: elapsed,
                                pointerSnapshot: pointerSnapshot,
                                textureSize: outputSize,
                                textureResolutions: textureResolutions,
                                encoder: passEncoder)
                            bindUniforms(
                                for: pass,
                                stage: .fragment,
                                elapsed: elapsed,
                                pointerSnapshot: pointerSnapshot,
                                textureSize: outputSize,
                                textureResolutions: textureResolutions,
                                encoder: passEncoder)
                            passEncoder.drawPrimitives(
                                type: .triangle,
                                vertexStart: 0,
                                vertexCount: fullScreenVertices.count)
                            passEncoder.endEncoding()

                            sequentialSource = destination
                            if let normalizedTarget {
                                namedTargets[normalizedTarget] = destination
                            }
                        }

                        if effectSucceeded {
                            executeCopies(before: Int.max)
                            for name in executableEffect.effect.persistentTargets.keys {
                                effectHistoryTextures[historyPrefix + name] = namedTargets[name]
                            }
                            processedTexture = sequentialSource
                        }
                    }

                    guard let encoder = getOrMakeScreenEncoder() else { continue }
                    encoder.setRenderPipelineState(compositionPipeline(for: layer) ?? pipeline)
                    encoder.setFragmentSamplerState(sampler, index: 0)

                    let geometry = layer.resolvedState(at: elapsed, settings: settings)
                    let runtime = displayedRuntime(of: layer, at: elapsed)
                    let isFullScreenUtility = lowerAssetPath.contains("fullscreenlayer") || lowerAssetPath.contains("projectlayer")
                    let vertices = isFullScreenUtility ? fullScreenVertices : makeVertices(
                        geometry: geometry,
                        runtime: runtime,
                        canvasSize: document.canvasSize)
                    var opacity = Float(clamp(geometry.opacity * runtime.opacity, 0, 1))

                    encoder.setVertexBytes(
                        vertices,
                        length: MemoryLayout<Vertex>.stride * vertices.count,
                        index: 0)
                    encoder.setFragmentBytes(&opacity, length: MemoryLayout<Float>.stride, index: 0)
                    bindCompositionAppearance(layer: layer, runtime: runtime, encoder: encoder,
                        tint: isPaintedSolid ? SIMD4(repeating: 1) : nil)
                    encoder.setFragmentTexture(processedTexture, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
                }
            }

            if let enc = currentEncoder {
                enc.endEncoding()
            }
            if applyShaderEffects && settings.showEffectOverlays && document.sceneSettings.bloomEnabled {
                encodeBloom(commandBuffer: commandBuffer, descriptor: descriptor, elapsed: elapsed,
                    vertices: fullScreenVertices, sampler: sampler, device: device)
            }
        }

        private func encodeBloom(commandBuffer: MTLCommandBuffer, descriptor: MTLRenderPassDescriptor,
            elapsed: TimeInterval, vertices: [Vertex], sampler: MTLSamplerState, device: MTLDevice) {
            let parameters = document.sceneSettings.bloomShaderParameters(at: elapsed, settings: settings)
            guard parameters.x > 0, let screen = descriptor.colorAttachments[0].texture else { return }
            let source = """
            #include <metal_stdlib>
            using namespace metal;
            struct V { packed_float3 p; packed_float2 uv; packed_float2 aux; };
            struct O { float4 p [[position]]; float2 uv; };
            vertex O bloomVertex(uint id [[vertex_id]], const device V* v [[buffer(0)]]) {
                return {float4(float3(v[id].p),1),float2(v[id].uv)};
            }
            fragment float4 bloomExtract(O in [[stage_in]], texture2d<float> t [[texture(0)]],
                sampler s [[sampler(0)]], constant float4& p [[buffer(0)]]) {
                float2 d = 1.0 / float2(t.get_width(),t.get_height());
                float3 c = (t.sample(s,in.uv+d).rgb+t.sample(s,in.uv-d).rgb+
                    t.sample(s,in.uv+float2(d.x,-d.y)).rgb+t.sample(s,in.uv+float2(-d.x,d.y)).rgb)*0.25;
                c *= saturate(max(c.r,max(c.g,c.b))-p.z);
                float gray = dot(c,float3(0.2989,0.5870,0.1140));
                return float4(max(float3(0),(2*c-gray)*p.w),1);
            }
            fragment float4 bloomBlur(O in [[stage_in]], texture2d<float> t [[texture(0)]],
                sampler s [[sampler(0)]], constant float4& p [[buffer(0)]]) {
                const float w[13]={0.006299,0.017298,0.039533,0.075189,0.119007,0.156756,0.171834,
                    0.156756,0.119007,0.075189,0.039533,0.017298,0.006299};
                float3 c=0;
                for(int i=0;i<13;i++) c += t.sample(s,in.uv+p.xy*float(i-6)).rgb*w[i];
                return float4(c,1);
            }
            fragment float4 bloomCombine(O in [[stage_in]], texture2d<float> t [[texture(0)]],
                texture2d<float> glow [[texture(1)]], sampler s [[sampler(0)]]) {
                float4 c=t.sample(s,in.uv);
                return float4(c.rgb+glow.sample(s,in.uv).rgb,c.a);
            }
            """
            if bloomPipelines.isEmpty {
                guard let library = try? renderContext.pipelineCache.library(source: source, key: "global_bloom_v1") else {
                    reportLimitation("global-bloom", "Global bloom shader failed to compile."); return
                }
                for name in ["bloomExtract", "bloomBlur", "bloomCombine"] {
                    let d = MTLRenderPipelineDescriptor()
                    d.vertexFunction = library.makeFunction(name: "bloomVertex")
                    d.fragmentFunction = library.makeFunction(name: name)
                    d.colorAttachments[0].pixelFormat = .bgra8Unorm
                    bloomPipelines[name] = try? device.makeRenderPipelineState(descriptor: d)
                }
            }
            guard let base = copyTexture(screen, commandBuffer: commandBuffer, device: device, excluding: []),
                let bright = scratchTexture(width: max(1,screen.width/4), height: max(1,screen.height/4),
                    device: device, excluding: [screen,base]),
                let horizontal = scratchTexture(width: bright.width, height: bright.height,
                    device: device, excluding: [screen,base,bright]),
                let vertical = scratchTexture(width: bright.width, height: bright.height,
                    device: device, excluding: [screen,base,bright,horizontal]) else { return }
            func draw(_ name: String, _ input: MTLTexture, _ output: MTLTexture, _ params: SIMD4<Float>) {
                guard let pipeline = bloomPipelines[name] else { return }
                let d = MTLRenderPassDescriptor()
                d.colorAttachments[0].texture=output
                d.colorAttachments[0].loadAction = .dontCare
                d.colorAttachments[0].storeAction = .store
                guard let enc=commandBuffer.makeRenderCommandEncoder(descriptor:d) else { return }
                enc.setRenderPipelineState(pipeline)
                enc.setVertexBytes(vertices,length:MemoryLayout<Vertex>.stride*vertices.count,index:0)
                enc.setFragmentTexture(input,index:0)
                if name == "bloomCombine" { enc.setFragmentTexture(vertical,index:1) }
                enc.setFragmentSamplerState(sampler,index:0)
                var p=params
                enc.setFragmentBytes(&p,length:MemoryLayout<SIMD4<Float>>.stride,index:0)
                enc.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:vertices.count)
                enc.endEncoding()
            }
            draw("bloomExtract",base,bright,SIMD4(0,0,parameters.y,parameters.x))
            draw("bloomBlur",bright,horizontal,SIMD4(1/Float(bright.width),0,0,0))
            draw("bloomBlur",horizontal,vertical,SIMD4(0,1/Float(bright.height),0,0))
            draw("bloomCombine",base,screen,.zero)
        }

        enum TestRenderError: LocalizedError {
            case unavailable(String)

            var errorDescription: String? {
                switch self {
                case .unavailable(let detail): return detail
                }
            }
        }

        func layerCenterForTesting(_ layer: SceneRenderLayer, at time: Double) -> CGPoint {
            let quad = makeVertices(geometry: layer.resolvedState(at: time, settings: settings),
                runtime: displayedRuntime(of: layer, at: time), canvasSize: document.canvasSize)
            return CGPoint(x: Double((quad[0].x + quad[5].x) * 0.5), y: Double((quad[0].y + quad[5].y) * 0.5))
        }

        func resourceUsageForTesting() -> (sourceBytes: Int, scratchBytes: Int, sourceCount: Int) {
            var seen = Set<ObjectIdentifier>()
            let sources = Array(textures.values) + particleTextures.values.flatMap { $0 }
                + particleNormalTextures.values.flatMap { $0 }
            let unique = sources.filter { seen.insert(ObjectIdentifier($0)).inserted }
            let scratch = scratchTextureBanks.flatMap { $0.values.flatMap { $0 } }
            return (unique.reduce(0) { $0 + $1.allocatedSize },
                scratch.reduce(0) { $0 + $1.allocatedSize }, unique.count)
        }

        /// Renders through the same encoder path used by MTKView, but targets a shared
        /// texture so tests can inspect actual pixels instead of accepting compiled MSL.
        func renderFrameForTesting(
            size: CGSize,
            elapsed: TimeInterval = 0,
            pointerSnapshot: ScenePointerSnapshot = .center,
            applyShaderEffects: Bool = true
        ) async throws -> MTLTexture {
            prebakeTextures(for: document)
            settings.scriptRuntime?.waitsForScripts = true
            guard let device = renderContext.device,
                let commandQueue = renderContext.commandQueue,
                let pipeline,
                let sampler
            else {
                throw TestRenderError.unavailable(
                    "The scene renderer could not create its base Metal pipeline.")
            }

            let width = max(1, Int(size.width.rounded()))
            let height = max(1, Int(size.height.rounded()))
            let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: width,
                height: height,
                mipmapped: false)
            textureDescriptor.storageMode = .shared
            textureDescriptor.usage = [.renderTarget, .shaderRead]
            guard let target = device.makeTexture(descriptor: textureDescriptor),
                let commandBuffer = commandQueue.makeCommandBuffer()
            else {
                throw TestRenderError.unavailable("Metal could not allocate a test frame.")
            }

            // Match the live MTKView path: consecutive frames must not reuse the
            // same scratch bank while textures from the prior frame are retained
            // by a test for pixel comparison.
            activeScratchBankIndex = nextScratchBankIndex
            nextScratchBankIndex = (nextScratchBankIndex + 1) % scratchTextureBanks.count

            let descriptor = MTLRenderPassDescriptor()
            descriptor.colorAttachments[0].texture = target
            encodeFrame(
                commandBuffer: commandBuffer,
                descriptor: descriptor,
                elapsed: elapsed,
                pointerSnapshot: pointerSnapshot,
                pipeline: pipeline,
                sampler: sampler,
                device: device,
                applyShaderEffects: applyShaderEffects)
            commandBuffer.commit()
            await commandBuffer.completed()
            guard commandBuffer.status == .completed else {
                throw TestRenderError.unavailable(
                    commandBuffer.error?.localizedDescription ?? "Metal did not complete the test frame.")
            }
            return target
        }

        private func recordFrameArrival(targetFPS: Int) {
            let now = CACurrentMediaTime()
            if let lastFrameTimestamp {
                let expected = 1 / Double(targetFPS)
                let elapsed = now - lastFrameTimestamp
                frameWindowMissed += max(0, Int((elapsed / expected).rounded(.down)) - 1)
            }
            lastFrameTimestamp = now
            frameWindowRendered += 1
            if frameWindowRendered >= 120 {
                WallpaperPlaybackPolicyController.shared.reportFrameWindow(
                    rendered: frameWindowRendered,
                    missed: frameWindowMissed)
                frameWindowRendered = 0
                frameWindowMissed = 0
            }
        }

        private var clearColor: MTLClearColor {
            let color = NSColor(document.backgroundColor).usingColorSpace(.deviceRGB) ?? .black
            return MTLClearColor(
                red: color.redComponent,
                green: color.greenComponent,
                blue: color.blueComponent,
                alpha: color.alphaComponent)
        }

        private func videoTexture(for url: URL) -> MTLTexture? {
            guard let cache = videoTextureCache else { return nil }

            if videoPlayers[url] == nil {
                nonisolated(unsafe) let s: [String: Any] = VideoLayerState.pixelBufferSettings
                let output = AVPlayerItemVideoOutput(outputSettings: s)
                let item = AVPlayerItem(url: url)
                item.add(output)
                let player = AVPlayer(playerItem: item)
                player.actionAtItemEnd = .none
                player.isMuted = isMuted
                NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime,
                    object: item,
                    queue: .main) { [weak player] _ in
                    player?.seek(to: .zero)
                    player?.play()
                }
                player.play()
                videoPlayers[url] = VideoLayerState(player: player, output: output)
            }

            guard let state = videoPlayers[url] else { return nil }
            let presentationTime = state.player.currentTime()
            guard let pixelBuffer = state.output.copyPixelBuffer(
                forItemTime: presentationTime,
                itemTimeForDisplay: nil)
            else { return nil }

            let width  = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            var cvTexture: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, pixelBuffer, nil,
                .bgra8Unorm, width, height, 0, &cvTexture)
            guard status == kCVReturnSuccess,
                  let cvTexture,
                  let texture = CVMetalTextureGetTexture(cvTexture)
            else { return nil }
            return texture
        }

        private func makeVertices(
            geometry: SceneLayerResolvedState,
            runtime: SceneLayerRuntimeState,
            canvasSize: CGSize
        ) -> [Vertex] {
            let center = CGPoint(
                x: geometry.origin.x + runtime.offset.width,
                y: geometry.origin.y + runtime.offset.height)
            let halfWidth = geometry.size.width * runtime.scale.width / 2
            let halfHeight = geometry.size.height * runtime.scale.height / 2
            // Authored angles are counter-clockwise in y-up scene space; runtime motion is in display space.
            let angle = -geometry.rotation + runtime.rotation
            let cosine = CGFloat(cos(angle))
            let sine = CGFloat(sin(angle))

            func position(_ x: CGFloat, _ y: CGFloat) -> SIMD2<Float> {
                let rotatedX = x * cosine - y * sine + center.x
                let rotatedY = x * sine + y * cosine + center.y
                return viewportPosition(CGPoint(x: rotatedX, y: rotatedY), canvasSize: canvasSize)
            }

            let left = geometry.flipX ? halfWidth : -halfWidth
            let right = geometry.flipX ? -halfWidth : halfWidth
            let top = geometry.flipY ? halfHeight : -halfHeight
            let bottom = geometry.flipY ? -halfHeight : halfHeight
            return [
                Vertex(position: position(left, top), textureCoordinate: SIMD2(0, 0)),
                Vertex(position: position(left, bottom), textureCoordinate: SIMD2(0, 1)),
                Vertex(position: position(right, top), textureCoordinate: SIMD2(1, 0)),
                Vertex(position: position(right, top), textureCoordinate: SIMD2(1, 0)),
                Vertex(position: position(left, bottom), textureCoordinate: SIMD2(0, 1)),
                Vertex(position: position(right, bottom), textureCoordinate: SIMD2(1, 1)),
            ]
        }

        private func viewportPosition(_ point: CGPoint, canvasSize: CGSize) -> SIMD2<Float> {
            if viewportBasis?.size != canvasSize {
                let origin = uncachedViewportPosition(.zero, canvasSize: canvasSize)
                viewportBasis = (canvasSize, origin,
                    uncachedViewportPosition(CGPoint(x: max(1, canvasSize.width), y: 0), canvasSize: canvasSize) - origin,
                    uncachedViewportPosition(CGPoint(x: 0, y: max(1, canvasSize.height)), canvasSize: canvasSize) - origin)
            }
            guard let basis = viewportBasis else { return .zero }
            return basis.origin + basis.x * Float(point.x / max(1, canvasSize.width))
                + basis.y * Float(point.y / max(1, canvasSize.height))
        }

        private func uncachedViewportPosition(_ point: CGPoint, canvasSize: CGSize) -> SIMD2<Float> {
            let width = max(1, canvasSize.width)
            let height = max(1, canvasSize.height)
            let fit = min(frameViewport.width / width, frameViewport.height / height)
            let cover = max(frameViewport.width / width, frameViewport.height / height)
            let scale: CGSize
            switch settings.wallpaperProperties.scaleMode {
            case .cover: scale = CGSize(width: cover, height: cover)
            case .center: scale = CGSize(width: 1, height: 1)
            case .stretch:
                scale = CGSize(width: frameViewport.width / width, height: frameViewport.height / height)
            default: scale = CGSize(width: fit, height: fit)
            }
            let zoom = max(0.1, document.sceneSettings.zoomScale(at: frameElapsed, settings: settings))
                * (document.cameraTransforms?.zoomScale ?? 1)
            let angle = document.cameraTransforms?.rollRadians ?? 0
            let x = (point.x - width / 2) * scale.width
            let y = (point.y - height / 2) * scale.height
            let rotatedX = (x * cos(angle) - y * sin(angle)) * zoom
                * (settings.wallpaperProperties.flipHorizontally ? -1 : 1)
            let rotatedY = (x * sin(angle) + y * cos(angle)) * zoom
            let offset = document.cameraTransforms?.screenOffset ?? .zero
            let placement = settings.wallpaperProperties.placement(viewport: frameViewport,
                content: CGSize(width: width * scale.width, height: height * scale.height))
            return SIMD2(Float((rotatedX * placement.scale + placement.offset.width + offset.width * scale.width * 0.02)
                / max(1, frameViewport.width) * 2),
                Float(-(rotatedY * placement.scale + placement.offset.height + offset.height * scale.height * 0.02)
                    / max(1, frameViewport.height) * 2))
        }

        private func compositionPipeline(for layer: SceneRenderLayer) -> MTLRenderPipelineState? {
            if !settings.forceNormalBlend, layer.colorBlendMode != 0 {
                if let cached = colorBlendPipelines[layer.colorBlendMode] { return cached }
                if let created = makePipeline(colorBlendMode: layer.colorBlendMode) {
                    colorBlendPipelines[layer.colorBlendMode] = created
                    return created
                }
                reportLimitation("color-blend/\(layer.colorBlendMode)",
                    "Layer color blend mode \(layer.colorBlendMode) is unavailable on this GPU; using the closest fixed-function blend.")
            }
            let mode = settings.forceNormalBlend ? BlendMode.normal : layer.blendMode
            let operation: SceneShaderPassBlend
            switch mode {
            case .plusLighter: operation = .additive
            case .multiply: operation = .multiply
            case .screen: operation = .screen
            default: operation = .translucent
            }
            return compositionPipeline(operation: operation)
        }

        private func compositionPipeline(operation: SceneShaderPassBlend) -> MTLRenderPipelineState? {
            if let cached = compositionPipelines[operation] { return cached }
            let created = makePipeline(operation: operation)
            compositionPipelines[operation] = created
            return created
        }

        private func reportLimitation(_ key: String, _ message: String) {
            guard reportedLimitations.insert(key).inserted else { return }
            let diagnostics = document.diagnostics
            Task { @MainActor in
                if !diagnostics.entries.contains(where: { $0.stage == "Metal Renderer" && $0.message == message }) {
                    diagnostics.warning("Metal Renderer", message)
                }
            }
        }

        /// Sends cursor events to the topmost scripted layer under the pointer. Hidden controller
        /// layers still receive them.
        private func dispatchPointerEvents(to runtime: SceneScriptRuntime, elapsed: TimeInterval) {
            defer { scriptPointerWasDown = framePointerIsDown }
            guard runtime.runsScripts else { return }
            let target = document.layers.reversed().first { layer in
                guard runtime.handlesCursor(objectID: layer.transformSource?.objectID) else { return false }
                let quad = makeVertices(geometry: layer.resolvedState(at: elapsed, settings: settings),
                    runtime: displayedRuntime(of: layer, at: elapsed), canvasSize: document.canvasSize)
                let origin = SIMD2(quad[0].x, quad[0].y)
                let u = SIMD2(quad[2].x, quad[2].y) - origin
                let v = SIMD2(quad[1].x, quad[1].y) - origin
                let p = SIMD2(Float(framePointer.x), Float(framePointer.y)) - origin
                let determinant = u.x * v.y - u.y * v.x
                guard abs(determinant) > 0.000001 else { return false }
                let x = (p.x * v.y - p.y * v.x) / determinant
                let y = (u.x * p.y - u.y * p.x) / determinant
                return (0...1).contains(x) && (0...1).contains(y)
            }?.transformSource?.objectID
            if target != hoveredScriptObjectID {
                if let hoveredScriptObjectID { runtime.postCursorEvent("cursorLeave", objectID: hoveredScriptObjectID) }
                if let target { runtime.postCursorEvent("cursorEnter", objectID: target) }
                hoveredScriptObjectID = target
            }
            if framePointerIsDown && !scriptPointerWasDown {
                pressedScriptObjectID = target
                if let target { runtime.postCursorEvent("cursorDown", objectID: target) }
            } else if !framePointerIsDown && scriptPointerWasDown, let pressed = pressedScriptObjectID {
                runtime.postCursorEvent("cursorUp", objectID: pressed)
                if pressed == target { runtime.postCursorEvent("cursorClick", objectID: pressed) }
                pressedScriptObjectID = nil
            }
        }

        private func bindCompositionAppearance(
            layer: SceneRenderLayer,
            runtime: SceneLayerRuntimeState,
            encoder: MTLRenderCommandEncoder,
            tint fixedTint: SIMD4<Float>? = nil
        ) {
            var tint = fixedTint ?? compositionTint(of: layer, runtime: runtime)
            let mask = textures["mask/\(layer.id)"]
            var adjustment = SIMD4<Float>(Float(layer.baseBrightness + runtime.brightness),
                Float(runtime.contrast), Float(runtime.saturation), mask == nil ? 0 : 1)
            encoder.setFragmentBytes(&tint, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
            encoder.setFragmentBytes(&adjustment, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
            encoder.setFragmentTexture(mask, index: 1)
        }

        private func compositionTint(of layer: SceneRenderLayer, runtime: SceneLayerRuntimeState) -> SIMD4<Float> {
            let hasUserTexture = layer.userTextureProperty.flatMap { settings.scriptRuntime?.propertyValue(named: $0)?.textValue }.map { !$0.isEmpty } ?? false
            let color = NSColor(hasUserTexture ? .white : (runtime.tint ?? layer.liveTint(at: frameElapsed, settings: settings) ?? layer.baseTint ?? .white)).usingColorSpace(.deviceRGB) ?? .white
            return SIMD4<Float>(Float(color.redComponent), Float(color.greenComponent),
                Float(color.blueComponent), Float(color.alphaComponent))
        }

        /// How large a picture is on screen compared to its own pixels, at most 1.
        private func displayRatio(of geometry: SceneLayerResolvedState, width: Double, height: Double,
            screen: MTLTexture, elapsed: TimeInterval) -> Double {
            let canvas = document.canvasSize
            let density = max(Double(screen.width) / max(1, canvas.width), Double(screen.height) / max(1, canvas.height))
            let zoom = max(0.1, document.sceneSettings.zoomScale(at: elapsed, settings: settings))
                * (document.cameraTransforms?.zoomScale ?? 1)
                * settings.wallpaperProperties.placement(viewport: frameViewport,
                    content: CGSize(width: canvas.width * density, height: canvas.height * density)).scale
            return min(1, zoom * max(geometry.size.width * density / max(1, width),
                geometry.size.height * density / max(1, height)))
        }

        private func litTexture(_ source: MTLTexture, material: SceneLayerLighting, geometry: SceneLayerResolvedState,
            width: Int, height: Int, elapsed: TimeInterval, commandBuffer: MTLCommandBuffer, device: MTLDevice,
            sampler: MTLSamplerState, fullScreenVertices: [Vertex]) -> MTLTexture? {
            guard let pipeline = lightingPipeline ?? SceneLighting.makePipeline(renderContext),
                let destination = scratchTexture(width: width, height: height, device: device,
                    excluding: [source] + Array(capturedComposites.values)) else { return nil }
            lightingPipeline = pipeline
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = destination
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
            var lights = document.lights.compactMap { $0.sampled(at: elapsed, settings: settings) }
            var surface = SceneLighting.Surface(material: material, ambient: document.ambientLight,
                geometry: geometry, canvasHeight: document.canvasSize.height, lightCount: lights.count)
            if lights.isEmpty { lights = [SceneLighting.Light()] }
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBytes(fullScreenVertices, length: MemoryLayout<Vertex>.stride * fullScreenVertices.count, index: 0)
            encoder.setFragmentBytes(&surface, length: MemoryLayout<SceneLighting.Surface>.stride, index: 0)
            encoder.setFragmentBytes(lights, length: MemoryLayout<SceneLighting.Light>.stride * lights.count, index: 1)
            encoder.setFragmentTexture(source, index: 0)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: fullScreenVertices.count)
            encoder.endEncoding()
            return destination
        }

        private func solidTexture(color: SIMD4<Float>, width: Int, height: Int,
            commandBuffer: MTLCommandBuffer, device: MTLDevice) -> MTLTexture? {
            guard let destination = scratchTexture(width: width, height: height, device: device,
                excluding: Array(capturedComposites.values)) else { return nil }
            let descriptor = MTLRenderPassDescriptor()
            descriptor.colorAttachments[0].texture = destination
            descriptor.colorAttachments[0].clearColor = MTLClearColor(red: Double(color.x), green: Double(color.y),
                blue: Double(color.z), alpha: Double(color.w))
            descriptor.colorAttachments[0].loadAction = .clear
            descriptor.colorAttachments[0].storeAction = .store
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else { return nil }
            encoder.endEncoding()
            return destination
        }

        func particleSimulationTime(_ system: SceneParticleSystem, elapsed: Double) -> Double {
            guard let source = system.simulationRateSource else { return elapsed }
            let rate = max(0, source.sampledDouble(at: elapsed, settings: settings) ?? 1)
            let previous = particleScriptClocks[system.id]
            let simulation = previous.map { elapsed >= $0.time ? $0.simulation + (elapsed - $0.time) * rate : elapsed * rate }
                ?? elapsed * rate
            particleScriptClocks[system.id] = (elapsed, simulation)
            return simulation
        }

        private func encodeParticles(
            _ system: SceneParticleSystem,
            elapsed: TimeInterval,
            encoder: MTLRenderCommandEncoder,
            sampler: MTLSamplerState,
            background: MTLTexture? = nil
        ) {
            let scale = WallpaperPlaybackPolicyController.shared.budget.particleScale
            guard scale > 0,
                let pipeline = compositionPipeline(operation: system.additiveBlending ? .additive : .translucent)
            else { return }
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentSamplerState(sampler, index: 0)
            let sprites = particleTextures[system.id] ?? []
            let normals = particleNormalTextures[system.id] ?? []
            let refractPipeline = background != nil && !normals.isEmpty && system.refraction != nil
                ? makeParticleRefractionPipeline(additive: system.additiveBlending) : nil
            let refracts = refractPipeline != nil
            if let refractPipeline {
                encoder.setRenderPipelineState(refractPipeline)
                encoder.setFragmentTexture(background,index:2)
            }
            let simulationElapsed = particleSimulationTime(system, elapsed: elapsed)
            particleAudio.advance(system, to: simulationElapsed, spectrum: settings.scriptRuntime?.audioSpectrum)
            let stride = max(1, Int((1 / max(0.01, scale)).rounded(.up)))
            var adjustment = SIMD4<Float>(0, 1, 1, 0)
            encoder.setFragmentBytes(&adjustment, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
            encoder.setFragmentTexture(nil, index: 1)
            // Particles born at the cursor stay with it; everything else moves with the scene.
            let parallax = system.mouseEmitterOffset != nil ? CGSize.zero : document.sceneSettings.parallaxOffset(
                depth: system.parallaxSource?.parallaxDepth(settings: settings) ?? CGSize(width: 1, height: 1),
                canvasSize: document.canvasSize, at: elapsed, settings: settings,
                displacement: frameParallaxDisplacement)
            // The newest sample is the cursor; it stays nil until a pointer was seen.
            let pointer = mouseEmitterHistory.position(at: .infinity).map {
                CGPoint(x: $0.x - parallax.width, y: $0.y - parallax.height)
            }
            var rope: [SceneParticleSnapshot] = []
            for index in Swift.stride(from: 0, to: max(0, system.maxCount), by: stride) {
                var particle = system.snapshot(index: index, time: simulationElapsed, canvasSize: document.canvasSize,
                    emitterHistory: mouseEmitterHistory, pointer: pointer, cache: particleForces,
                    audio: particleAudio)
                if system.renderMode == .ropeTrail {
                    let links = particleTrails.links(system: system, index: index, newest: particle, time: simulationElapsed)
                    if links.count > 1, let texture = sprites.first ?? particleFallbackTexture {
                        encodeRope(links.map { $0.moved(by: parallax) }, subdivision: 1, texture: texture, encoder: encoder)
                    }
                    continue
                }
                particle = particle.moved(by: parallax)
                if system.renderMode == .rope {
                    // Invisible links still shape the ribbon.
                    if particle.size.width > 0 { rope.append(particle) }
                    continue
                }
                guard particle.opacity > 0,
                    let texture = sprites.isEmpty ? particleFallbackTexture : sprites[abs(particle.spriteFrameIndex) % sprites.count]
                else { continue }
                func corner(_ x: Double, _ y: Double) -> Vertex {
                    let offset = particle.right * (x - 0.5) + particle.down * (y - 0.5)
                    return Vertex(position: viewportPosition(CGPoint(x: particle.position.x + offset.x,
                        y: particle.position.y + offset.y), canvasSize: document.canvasSize),
                        textureCoordinate: SIMD2(Float(x), Float(y)))
                }
                let vertices = [corner(0, 0), corner(0, 1), corner(1, 0), corner(1, 0), corner(0, 1), corner(1, 1)]
                var opacity = Float(particle.opacity)
                var tint = SIMD4<Float>(Float(particle.tint.x), Float(particle.tint.y), Float(particle.tint.z), 1)
                encoder.setVertexBytes(vertices, length: MemoryLayout<Vertex>.stride * vertices.count, index: 0)
                encoder.setFragmentBytes(&opacity, length: MemoryLayout<Float>.stride, index: 0)
                encoder.setFragmentBytes(&tint, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
                encoder.setFragmentTexture(texture, index: 0)
                if refracts {
                    encoder.setFragmentTexture(normals[abs(particle.spriteFrameIndex) % normals.count],index:1)
                    let angle = Float(particle.rotation.radians)
                    let amount = Float(system.refraction?.amount ?? 0.05)
                    // Normals point up while screen coordinates grow downward, as in ComputeScreenRefractionTangents.
                    var tangents = SIMD4<Float>(cos(angle),sin(angle),-sin(angle),cos(angle)) * amount
                    encoder.setFragmentBytes(&tangents,length:MemoryLayout<SIMD4<Float>>.stride,index:3)
                }
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
            }
            if rope.count > 1, let texture = sprites.first ?? particleFallbackTexture {
                encodeRope(rope.sorted { $0.age < $1.age }, subdivision: system.ropeSubdivision,
                    texture: texture, encoder: encoder)
            }
        }

        /// Draws particles as one ribbon through their positions, newest first.
        private func encodeRope(_ links: [SceneParticleSnapshot], subdivision: Int, texture: MTLTexture,
            encoder: MTLRenderCommandEncoder) {
            encoder.setFragmentTexture(texture, index: 0)
            func point(_ index: Int) -> SIMD2<Double> {
                let link = links[min(max(index, 0), links.count - 1)]
                return SIMD2(link.position.x, link.position.y)
            }
            func curve(_ segment: Int, _ t: Double) -> (position: SIMD2<Double>, tangent: SIMD2<Double>) {
                let a = point(segment - 1), b = point(segment), c = point(segment + 1), d = point(segment + 2)
                let linear = c - a
                let square = 2 * a - 5 * b + 4 * c - d
                let cubic = 3 * b - 3 * c + d - a
                let position = (2 * b + linear * t + square * (t * t) + cubic * (t * t * t)) * 0.5
                let tangent = (linear + square * (2 * t) + cubic * (3 * t * t)) * 0.5
                return (position, tangent)
            }
            let steps = max(1, subdivision)
            var previous: (left: SIMD2<Float>, right: SIMD2<Float>)?
            for segment in 0..<(links.count - 1) {
                let from = links[segment], to = links[segment + 1]
                for step in (segment == 0 ? 0 : 1)...steps {
                    let t = Double(step) / Double(steps)
                    let (center, tangent) = curve(segment, t)
                    let length = simd_length(tangent)
                    let normal = length > 0.0001 ? SIMD2(-tangent.y, tangent.x) / length : SIMD2(1, 0)
                    let half = (from.size.width + (to.size.width - from.size.width) * t) * 0.5
                    let l = center - normal * half, r = center + normal * half
                    let left = viewportPosition(CGPoint(x: l.x, y: l.y), canvasSize: document.canvasSize)
                    let right = viewportPosition(CGPoint(x: r.x, y: r.y), canvasSize: document.canvasSize)
                    defer { previous = (left, right) }
                    guard let previous else { continue }
                    var opacity = Float(from.opacity + (to.opacity - from.opacity) * t)
                    guard opacity > 0 else { continue }
                    let color = from.tint + (to.tint - from.tint) * t
                    var tint = SIMD4<Float>(Float(color.x), Float(color.y), Float(color.z), 1)
                    // The texture runs once along the whole rope, starting at the newest particle.
                    let span = Double(steps * (links.count - 1))
                    let v0 = Float(Double(segment * steps + step - 1) / span)
                    let v1 = Float(Double(segment * steps + step) / span)
                    let quad = [
                        Vertex(position: previous.left, textureCoordinate: SIMD2(0, v0)),
                        Vertex(position: previous.right, textureCoordinate: SIMD2(1, v0)),
                        Vertex(position: left, textureCoordinate: SIMD2(0, v1)),
                        Vertex(position: previous.right, textureCoordinate: SIMD2(1, v0)),
                        Vertex(position: right, textureCoordinate: SIMD2(1, v1)),
                        Vertex(position: left, textureCoordinate: SIMD2(0, v1)),
                    ]
                    encoder.setVertexBytes(quad, length: MemoryLayout<Vertex>.stride * quad.count, index: 0)
                    encoder.setFragmentBytes(&opacity, length: MemoryLayout<Float>.stride, index: 0)
                    encoder.setFragmentBytes(&tint, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: quad.count)
                }
            }
        }

        private func makeParticleRefractionPipeline(additive: Bool) -> MTLRenderPipelineState? {
            if let cached = particleRefractionPipelines[additive] { return cached }
            guard let device = renderContext.device else { return nil }
            let source = """
            #include <metal_stdlib>
            using namespace metal;
            struct V { packed_float3 position; packed_float2 uv; packed_float2 auxiliary; };
            struct O { float4 position [[position]]; float2 uv; };
            vertex O waterVertex(uint id [[vertex_id]], const device V *v [[buffer(0)]]) {
                O o; o.position=float4(float3(v[id].position),1); o.uv=v[id].uv; return o;
            }
            fragment float4 waterFragment(O in [[stage_in]],texture2d<float> albedo [[texture(0)]],
                texture2d<float> normals [[texture(1)]],texture2d<float> background [[texture(2)]],
                sampler s [[sampler(0)]],constant float &opacity [[buffer(0)]],
                constant float4 &tint [[buffer(1)]],constant float4 &tangents [[buffer(3)]]) {
                float4 color=albedo.sample(s,in.uv);
                float4 normal=normals.sample(s,in.uv);
                float2 n=normal.rg*2-1;
                float2 uv=in.position.xy/float2(background.get_width(),background.get_height());
                float2 offset=(tangents.xy*n.x+tangents.zw*n.y)*normal.b*opacity;
                float3 refracted=background.sample(s,uv+offset).rgb;
                float alpha=color.a*opacity;
                return float4(refracted*color.rgb*tint.rgb*alpha,alpha);
            }
            """
            guard let library = try? device.makeLibrary(source:source,options:nil) else { return nil }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction=library.makeFunction(name:"waterVertex")
            descriptor.fragmentFunction=library.makeFunction(name:"waterFragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            configureBlending(descriptor.colorAttachments[0],operation: additive ? .additive : .translucent)
            descriptor.colorAttachments[0].sourceRGBBlendFactor = .one
            let pipeline = try? device.makeRenderPipelineState(descriptor:descriptor)
            particleRefractionPipelines[additive] = pipeline
            return pipeline
        }

        private func puppetTexture(_ puppet: ScenePuppetLayerContent, layer: SceneRenderLayer,
            source: MTLTexture, elapsed: TimeInterval, commandBuffer: MTLCommandBuffer,
            device: MTLDevice, sampler: MTLSamplerState) -> MTLTexture? {
            guard puppet.model.hasDecodedSkinning,
                let destination = scratchTexture(width: source.width, height: source.height, device: device,
                    excluding: [source] + Array(effectHistoryTextures.values) + Array(renderTargetTexturesThisFrame.values)),
                let meshPipeline = compositionPipeline(operation: .translucent) else { return nil }
            let size = layer.fallbackSize
            var boneOffsets: [Int: SIMD3<Float>] = [:]
            if let interaction = puppet.dragInteraction {
                let geometry = layer.resolvedState(at: elapsed, settings: settings)
                let quad = makeVertices(geometry: geometry, runtime: displayedRuntime(of: layer, at: elapsed),
                    canvasSize: document.canvasSize)
                let origin = SIMD2(quad[0].x, quad[0].y)
                let u = SIMD2(quad[2].x, quad[2].y) - origin
                let v = SIMD2(quad[1].x, quad[1].y) - origin
                let delta = SIMD2(Float(framePointer.x), Float(framePointer.y)) - origin
                let determinant = u.x * v.y - u.y * v.x
                if abs(determinant) > 0.000001 {
                    let x = (delta.x * v.y - delta.y * v.x) / determinant
                    let y = (u.x * delta.y - u.y * delta.x) / determinant
                    let cursor = SIMD2((x - 0.5) * Float(size.width), (0.5 - y) * Float(size.height))
                    var physics = puppetPhysics[layer.id] ?? ScenePuppetPhysicsState()
                    boneOffsets = physics.sample(model: puppet.model, interaction: interaction, cursor: cursor,
                        isDown: framePointerIsDown, time: elapsed,
                        worldScale: Float(geometry.size.width / max(1, size.width)))
                    puppetPhysics[layer.id] = physics
                }
            }
            let positions = puppet.model.animatedPositions(at: elapsed, layers: layer.animationLayers, boneOffsets: boneOffsets, settings: settings)
            guard size.width > 0, size.height > 0 else { return nil }
            var vertices: [Vertex] = []
            vertices.reserveCapacity(puppet.model.triangles.count * 3)
            for triangle in puppet.model.triangles {
                for index in [triangle.a, triangle.b, triangle.c] {
                    let point = positions[index], uv = puppet.model.vertices[index].uv
                    vertices.append(Vertex(position: SIMD2(Float(point.x * 2 / size.width), Float(point.y * 2 / size.height)),
                        textureCoordinate: SIMD2(Float(uv.x), Float(uv.y))))
                }
            }
            guard !vertices.isEmpty,
                let buffer = device.makeBuffer(bytes: vertices, length: vertices.count * MemoryLayout<Vertex>.stride) else { return nil }
            let descriptor = MTLRenderPassDescriptor()
            descriptor.colorAttachments[0].texture = destination
            descriptor.colorAttachments[0].loadAction = .clear
            descriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            descriptor.colorAttachments[0].storeAction = .store
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else { return nil }
            encoder.setRenderPipelineState(meshPipeline)
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            var opacity: Float = 1, tint = SIMD4<Float>(repeating: 1), adjustment = SIMD4<Float>(0, 1, 1, 0)
            encoder.setFragmentBytes(&opacity, length: MemoryLayout<Float>.stride, index: 0)
            encoder.setFragmentBytes(&tint, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
            encoder.setFragmentBytes(&adjustment, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
            encoder.setFragmentTexture(source, index: 0)
            encoder.setFragmentTexture(nil, index: 1)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
            encoder.endEncoding()
            return straightAlphaPuppetTexture(destination, commandBuffer: commandBuffer,
                device: device, sampler: sampler) ?? destination
        }

        // Mesh blending produces premultiplied pixels. Effect shaders and the
        // final compositor consume straight alpha, so convert once at the boundary.
        private func straightAlphaPuppetTexture(_ source: MTLTexture,
            commandBuffer: MTLCommandBuffer, device: MTLDevice, sampler: MTLSamplerState) -> MTLTexture? {
            if puppetStraightAlphaPipeline == nil {
                let shader = """
                #include <metal_stdlib>
                using namespace metal;
                struct O { float4 position [[position]]; float2 uv; };
                vertex O puppetAlphaVertex(uint id [[vertex_id]]) {
                    float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};
                    O o; o.position=float4(p[id],0,1); o.uv=float2((p[id].x+1)*0.5,(1-p[id].y)*0.5); return o;
                }
                fragment float4 puppetAlphaFragment(O in [[stage_in]], texture2d<float> image [[texture(0)]],
                    sampler s [[sampler(0)]]) {
                    float4 c=image.sample(s,in.uv); return c.a>0 ? float4(c.rgb/c.a,c.a) : float4(0);
                }
                """
                guard let library = try? device.makeLibrary(source: shader, options: nil) else { return nil }
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name: "puppetAlphaVertex")
                descriptor.fragmentFunction = library.makeFunction(name: "puppetAlphaFragment")
                descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
                puppetStraightAlphaPipeline = try? device.makeRenderPipelineState(descriptor: descriptor)
            }
            guard let pipeline = puppetStraightAlphaPipeline,
                let destination = scratchTexture(width: source.width, height: source.height,
                    device: device, excluding: [source]),
                let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: {
                    let pass = MTLRenderPassDescriptor()
                    pass.colorAttachments[0].texture = destination
                    pass.colorAttachments[0].loadAction = .dontCare
                    pass.colorAttachments[0].storeAction = .store
                    return pass
                }()) else { return nil }
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(source, index: 0)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            return destination
        }

        private func textTexture(
            for layer: SceneRenderLayer,
            text: SceneTextContent,
            elapsed: TimeInterval
        ) -> MTLTexture? {
            let layout = text.layout(at: elapsed, settings: settings)
            guard text.hasEffects || !layout.lines.isEmpty, let device = renderContext.device else { return nil }
            let color = text.displayColor(at: elapsed, settings: settings), margin = text.margin(for: layout)
            // Draw enlarged text sharp; effect chains expect the authored pixel size.
            let transform = layer.defaultTransform.scale
            let wanted = text.hasEffects ? 1 : min(4, max(1, max(abs(transform.width), abs(transform.height))))
            let longest = max(layout.size.width, layout.size.height) + margin * 2
            let scale = min(wanted, 8192 / max(1, longest))
            let key = "\(text.displayString(settings: settings))|\(layout.pixelSize)|\(color)|\(scale)"
            if let cached = textTextures[layer.id], cached.key == key { return cached.texture }
            guard let bitmap = layout.rasterize(color: color, padding: margin, scale: scale,
                alignment: text.horizontalAlignment) else { return nil }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                width: bitmap.width, height: bitmap.height, mipmapped: false)
            descriptor.usage = .shaderRead
            descriptor.storageMode = .shared
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
            texture.replace(region: MTLRegionMake2D(0, 0, bitmap.width, bitmap.height), mipmapLevel: 0,
                withBytes: bitmap.pixels, bytesPerRow: bitmap.width * 4)
            textTextures[layer.id] = (key, texture)
            return texture
        }

        private func makePipeline(operation: SceneShaderPassBlend = .translucent, colorBlendMode: Int = 0) -> MTLRenderPipelineState? {
            guard let device = renderContext.device else { return nil }
            // Most layer blend modes cannot be expressed with blend factors, so they
            // read the pixel already in the attachment and resolve in the shader.
            let blendsColor = colorBlendMode != 0
            let output = blendsColor
                ? "float4(clamp(sceneColorBlend(\(colorBlendMode), screen.rgb, clamp(rgb, 0.0, 1.0), clamp(alpha, 0.0, 1.0)), 0.0, 1.0), screen.a)"
                : "float4(clamp(rgb, 0.0, 1.0) * \(operation == .opaque ? "1.0" : "alpha"), alpha)"
            let source = """
            #include <metal_stdlib>
            using namespace metal;
            struct VertexIn {
                packed_float3 position;
                packed_float2 textureCoordinate;
                packed_float2 auxiliary;
            };
            struct VertexOut { float4 position [[position]]; float2 textureCoordinate; };
            \(blendsColor ? SceneColorBlend.metalSource : "")
            vertex VertexOut wallpaperSceneVertex(
                uint id [[vertex_id]], const device VertexIn *vertices [[buffer(0)]]) {
                VertexOut out;
                out.position = float4(float3(vertices[id].position), 1.0);
                out.textureCoordinate = vertices[id].textureCoordinate;
                return out;
            }
            fragment float4 wallpaperSceneFragment(
                VertexOut in [[stage_in]], texture2d<float> texture [[texture(0)]],
                sampler textureSampler [[sampler(0)]], constant float &opacity [[buffer(0)]],
                constant float4 &tint [[buffer(1)]], constant float4 &adjustment [[buffer(2)]],
                texture2d<float> mask [[texture(1)]]\(blendsColor ? ", float4 screen [[color(0)]]" : "")) {
                float4 color = texture.sample(textureSampler, in.textureCoordinate);
                float3 rgb = (color.rgb + adjustment.x - 0.5) * adjustment.y + 0.5;
                float luminance = dot(rgb, float3(0.2126, 0.7152, 0.0722));
                rgb = mix(float3(luminance), rgb, adjustment.z) * tint.rgb;
                float alpha = color.a * opacity * tint.a;
                if (adjustment.w > 0.5) alpha *= mask.sample(textureSampler, in.textureCoordinate).r;
                return \(output);
            }
            """
            guard let library = try? renderContext.pipelineCache.library(
                source: source,
                key: "wallpaper-scene-base-v6-\(operation.rawValue)-\(colorBlendMode)"),
                  let vertex = library.makeFunction(name: "wallpaperSceneVertex"),
                  let fragment = library.makeFunction(name: "wallpaperSceneFragment") else {
                return nil
            }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            configureBlending(descriptor.colorAttachments[0], operation: blendsColor ? .opaque : operation)
            // Composition emits premultiplied color so screen and multiply include
            // layer opacity in both source and destination contributions.
            if operation != .opaque, !blendsColor {
                descriptor.colorAttachments[0].sourceRGBBlendFactor =
                    operation == .multiply ? .destinationColor : .one
            }
            return try? device.makeRenderPipelineState(descriptor: descriptor)
        }

        private func makeSampler(flags: UInt32 = 2) -> MTLSamplerState? {
            let descriptor = MTLSamplerDescriptor()
            descriptor.minFilter = flags & 1 == 0 ? .linear : .nearest
            descriptor.magFilter = flags & 1 == 0 ? .linear : .nearest
            descriptor.mipFilter = .linear
            descriptor.sAddressMode = flags & 2 == 0 ? .repeat : .clampToEdge
            descriptor.tAddressMode = flags & 2 == 0 ? .repeat : .clampToEdge
            return renderContext.device?.makeSamplerState(descriptor: descriptor)
        }

        private static func pixelFormat(for buffer: SceneEffectBuffer) -> MTLPixelFormat {
            switch buffer.format {
            case "r8": .r8Unorm
            case "rg88": .rg8Unorm
            case "r16f": .r16Float
            case "rg1616f": .rg16Float
            case "rgba16161616f": .rgba16Float
            default: .bgra8Unorm
            }
        }

        /// Restores an effect's buffers from the previous frame. A full-size history (motion
        /// blur) starts as the picture itself; simulation buffers start empty.
        private func loadPersistentBuffers(
            of effect: SceneEffectInstance,
            historyPrefix: String,
            input: MTLTexture,
            reserved: [MTLTexture],
            into namedTargets: inout [String: MTLTexture],
            commandBuffer: MTLCommandBuffer,
            pipeline: MTLRenderPipelineState,
            sampler: MTLSamplerState,
            device: MTLDevice,
            fullScreenVertices: [Vertex]
        ) {
            for (name, scale) in effect.persistentTargets {
                let buffer = effect.buffers[name] ?? SceneEffectBuffer(scale: scale)
                let format = Self.pixelFormat(for: buffer)
                let (width, height) = buffer.size(forInput: input.width, input.height)
                if let previous = effectHistoryTextures[historyPrefix + name], previous.width == width,
                    previous.height == height, previous.pixelFormat == format {
                    namedTargets[name] = previous
                } else if width == input.width, height == input.height, buffer.fit == nil, format == input.pixelFormat {
                    namedTargets[name] = input
                } else if let empty = scratchTexture(width: width, height: height, pixelFormat: format,
                    device: device, excluding: reserved + [input] + Array(namedTargets.values)) {
                    let descriptor = MTLRenderPassDescriptor()
                    descriptor.colorAttachments[0].texture = empty
                    descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                    descriptor.colorAttachments[0].loadAction = .clear
                    descriptor.colorAttachments[0].storeAction = .store
                    commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)?.endEncoding()
                    namedTargets[name] = empty
                }
            }
        }

        private func scratchTexture(
            width: Int,
            height: Int,
            pixelFormat: MTLPixelFormat = .bgra8Unorm,
            device: MTLDevice,
            excluding: [MTLTexture]
        ) -> MTLTexture? {
            let key = "\(width)x\(height)/\(pixelFormat.rawValue)"
            if let reusable = scratchTextureBanks[activeScratchBankIndex][key]?.first(where: { candidate in
                !excluding.contains(where: { $0 === candidate })
                    && candidate !== frameBackdrop
                    && !effectHistoryTextures.values.contains(where: { $0 === candidate })
                    && !renderTargetTexturesThisFrame.values.contains(where: { $0 === candidate })
                    && !capturedComposites.values.contains(where: { $0 === candidate })
            }) {
                return reusable
            }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: pixelFormat,
                width: width,
                height: height,
                mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .private
            guard let created = device.makeTexture(descriptor: desc) else { return nil }
            scratchTextureBanks[activeScratchBankIndex][key, default: []].append(created)
            return created
        }

        private func copyTexture(
            _ source: MTLTexture,
            commandBuffer: MTLCommandBuffer,
            device: MTLDevice,
            excluding: [MTLTexture]
        ) -> MTLTexture? {
            guard let destination = scratchTexture(
                width: source.width,
                height: source.height,
                pixelFormat: source.pixelFormat,
                device: device,
                excluding: excluding + [source]),
                let encoder = commandBuffer.makeBlitCommandEncoder()
            else { return nil }
            encoder.copy(
                from: source,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: source.width, height: source.height, depth: 1),
                to: destination,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            encoder.endEncoding()
            return destination
        }

        private func pipeline(for pass: SceneShaderRuntimePass) -> MTLRenderPipelineState? {
            let cacheKey = pass.cacheKey
            if let cached = passPipelines[cacheKey] { return cached }

            guard let device = renderContext.device,
                  let vertexSource = pass.mslTranslation.vertexSource,
                  let fragmentSource = pass.mslTranslation.fragmentSource else { return nil }

            let vertexLibrary: MTLLibrary
            let fragmentLibrary: MTLLibrary
            do {
                vertexLibrary = try renderContext.pipelineCache.library(source: vertexSource, key: cacheKey + "_vert")
                fragmentLibrary = try renderContext.pipelineCache.library(source: fragmentSource, key: cacheKey + "_frag")
            } catch {
                reportLimitation("metal-library/\(cacheKey)", "\(pass.shaderName): Metal shader compilation failed: \(error.localizedDescription)")
                return nil
            }

            guard let compiledVertex = pass.compiledVertex,
                  let compiledFragment = pass.compiledFragment else { return nil }
            let vertexName = compiledVertex.entryPoint
            let fragmentName = compiledFragment.entryPoint

            guard let vertexFunc = vertexLibrary.makeFunction(name: vertexName),
                  let fragmentFunc = fragmentLibrary.makeFunction(name: fragmentName) else { return nil }

            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertexFunc
            descriptor.fragmentFunction = fragmentFunc
            descriptor.vertexDescriptor = makeVertexDescriptor(
                sourceReflection: pass.reflection,
                compilerReflection: compiledVertex.reflection)
            descriptor.colorAttachments[0].pixelFormat = Self.pixelFormat(for: pass.outputBuffer)
            configureBlending(
                descriptor.colorAttachments[0],
                operation: pass.blendOperation)

            var reflection: MTLRenderPipelineReflection?
            let pipelineState: MTLRenderPipelineState
            do {
                pipelineState = try device.makeRenderPipelineState(descriptor: descriptor,
                    options: [.argumentInfo, .bufferTypeInfo], reflection: &reflection)
            } catch {
                reportLimitation("metal-pipeline/\(cacheKey)", "\(pass.shaderName): Metal pipeline creation failed: \(error.localizedDescription)")
                return nil
            }
            guard let reflection else { return nil }
            for (stage, arguments) in [(SceneShaderStage.vertex, reflection.vertexArguments ?? []),
                (SceneShaderStage.fragment, reflection.fragmentArguments ?? [])] {
                for argument in arguments where argument.type == .buffer && argument.isActive {
                    let layout = SceneShaderUniformLayout.build(argument: argument, stage: stage)
                    passUniformLayouts[cacheKey, default: [:]][stage, default: [:]][argument.index] = layout
                    for diagnostic in layout.diagnostics {
                        reportLimitation("uniform/\(cacheKey)/\(stage)/\(argument.index)/\(diagnostic)", diagnostic)
                    }
                }
            }
            passPipelines[cacheKey] = pipelineState
            return pipelineState
        }

        private func configureBlending(
            _ attachment: MTLRenderPipelineColorAttachmentDescriptor?,
            operation: SceneShaderPassBlend
        ) {
            guard let attachment else { return }
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            switch operation {
            case .opaque:
                attachment.isBlendingEnabled = false
            case .translucent:
                attachment.isBlendingEnabled = true
                attachment.sourceRGBBlendFactor = .sourceAlpha
                attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            case .additive:
                attachment.isBlendingEnabled = true
                attachment.sourceRGBBlendFactor = .sourceAlpha
                attachment.destinationRGBBlendFactor = .one
            case .multiply:
                attachment.isBlendingEnabled = true
                attachment.sourceRGBBlendFactor = .destinationColor
                attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            case .screen:
                attachment.isBlendingEnabled = true
                attachment.sourceRGBBlendFactor = .sourceAlpha
                attachment.destinationRGBBlendFactor = .oneMinusSourceColor
            }
        }

        private func makeVertexDescriptor(
            sourceReflection: SceneShaderReflection,
            compilerReflection: WallpaperShaderReflection
        ) -> MTLVertexDescriptor {
            let descriptor = MTLVertexDescriptor()
            let offsetBySlot: [Int: (format: MTLVertexFormat, offset: Int)] = [
                0: (.float3, 0),   // position
                1: (.float2, 12),  // texCoord
                2: (.float2, 20),  // auxiliary
            ]
            for (_, location) in compilerReflection.stageInputs {
                let (format, byteOffset) = offsetBySlot[location] ?? (.float2, 20)
                let attr = descriptor.attributes[location]!
                attr.format = format
                attr.offset = byteOffset
                attr.bufferIndex = 30
            }
            descriptor.layouts[30].stride = MemoryLayout<Vertex>.stride
            descriptor.layouts[30].stepFunction = .perVertex
            return descriptor
        }

        private func bindTextures(
            for pass: SceneShaderRuntimePass,
            texturesByLogicalIndex: [Int: MTLTexture],
            sampler: MTLSamplerState,
            encoder: MTLRenderCommandEncoder
        ) {
            guard let reflection = pass.compiledFragment?.reflection else { return }
            for (name, metalIndex) in reflection.textures {
                let logicalIndex = logicalTextureIndex(named: name, pass: pass)
                if let texture = texturesByLogicalIndex[logicalIndex] {
                    encoder.setFragmentTexture(texture, index: metalIndex)
                }
                // TEX flags: bit 0 selects nearest filtering, bit 1 clamps UVs.
                // Noise/normal maps usually repeat; clamping makes animation freeze.
                // Slot 0 and graph inputs are rendered images, which always clamp: the source
                // file's repeat flag would wrap one edge of the layer onto the other.
                let isRendered = logicalIndex == 0 || pass.inputBindings[logicalIndex] != nil
                let flags = isRendered ? 2 : (pass.textureFlagsByIndex[logicalIndex] ?? 2) & 3
                if textureSamplers[flags] == nil { textureSamplers[flags] = makeSampler(flags: flags) }
                encoder.setFragmentSamplerState(textureSamplers[flags] ?? sampler, index: metalIndex)
            }
            // GLSL sampler2D values are reflected by SPIRV-Cross as combined
            // `textures`, even though the generated MSL entry point takes both a
            // texture and a sampler at the same binding. `separate_samplers` is
            // therefore normally empty for Wallpaper Engine shaders. Bind both
            // reflected resource halves or every translated texture lookup returns
            // undefined/zero data and the effect chain erases the source layer.
            let samplerIndices = Set(reflection.samplers.values)
                .subtracting(reflection.textures.values)
            for metalIndex in samplerIndices {
                encoder.setFragmentSamplerState(sampler, index: metalIndex)
            }
        }

        /// The cover of the current or the previous song.
        private func coverTexture(_ name: String) -> MTLTexture? {
            let monitor = SceneMediaMonitor.shared
            let cover = name == "$mediaThumbnail" ? monitor.cover : name == "$mediaPreviousThumbnail" ? monitor.previousCover : nil
            guard let cover, let loader = renderContext.textureLoader else { return nil }
            if let known = coverTextures[cover.id] { return known }
            let texture = makeMTLTexture(from: .image(cover.image), loader: loader)
            coverTextures = coverTextures.filter { $0.key == monitor.cover?.id || $0.key == monitor.previousCover?.id }
            coverTextures[cover.id] = texture
            return texture
        }

        private func resolvedTextureBindings(
            for pass: SceneShaderRuntimePass,
            textureNamespace: String,
            effectIndex: Int,
            sequentialSource: MTLTexture,
            effectInput: MTLTexture,
            namedTargets: [String: MTLTexture]
        ) -> [Int: MTLTexture] {
            guard let reflection = pass.compiledFragment?.reflection else { return [:] }
            var resolved: [Int: MTLTexture] = [:]
            for name in reflection.textures.keys {
                let logicalIndex = logicalTextureIndex(named: name, pass: pass)
                let owner = textureNamespace.hasPrefix("renderTargetEffect/")
                    ? String(textureNamespace.dropFirst("renderTargetEffect/".count).prefix { $0 != "-" })
                    : frameEffectLayer.map { String($0.id.prefix { $0 != "-" }) }
                if let owner, let reference = pass.rawTextureReferences[logicalIndex]?.lowercased(),
                    reference.hasPrefix("_rt_imagelayercomposite_" + owner + "_") {
                    resolved[logicalIndex] = effectInput
                    continue
                }
                if pass.rawTextureReferences[logicalIndex]?.lowercased().hasPrefix("_rt_fullframebuffer") == true {
                    resolved[logicalIndex] = frameBackdrop
                } else if let graphInput = pass.inputBindings[logicalIndex] {
                    switch graphInput {
                    case .previous:
                        resolved[logicalIndex] = effectInput
                    case .target(let targetName):
                        resolved[logicalIndex] = namedTargets[targetName.lowercased()]
                    }
                } else if logicalIndex == 0 {
                    resolved[logicalIndex] = sequentialSource
                } else if let system = pass.systemTextures[logicalIndex], let cover = coverTexture(system) {
                    resolved[logicalIndex] = cover
                } else {
                    let key = "\(textureNamespace)/\(effectIndex)/\(pass.index)/\(logicalIndex)"
                    texturesLock.lock()
                    resolved[logicalIndex] = textures[key]
                    texturesLock.unlock()
                }
            }
            return resolved
        }

        private func resolveRenderTargetTextures(
            for pass: SceneShaderRuntimePass,
            textures: inout [Int: MTLTexture],
            reservedTextures: [MTLTexture],
            commandBuffer: MTLCommandBuffer,
            elapsed: TimeInterval,
            pointerSnapshot: ScenePointerSnapshot,
            pipeline: MTLRenderPipelineState,
            sampler: MTLSamplerState,
            device: MTLDevice,
            fullScreenVertices: [Vertex]
        ) {
            let parentTextures = reservedTextures + Array(textures.values)
            for (logicalIndex, content) in pass.textureContentsByIndex {
                guard case .renderTarget(let target) = content,
                    let sourceTexture = textures[logicalIndex]
                else { continue }
                if let rendered = renderTargetTexture(
                    target,
                    sourceTexture: sourceTexture,
                    reservedTextures: parentTextures,
                    commandBuffer: commandBuffer,
                    elapsed: elapsed,
                    pointerSnapshot: pointerSnapshot,
                    pipeline: pipeline,
                    sampler: sampler,
                    device: device,
                    fullScreenVertices: fullScreenVertices)
                {
                    textures[logicalIndex] = rendered
                }
            }
        }

        private func renderTargetTexture(
            _ target: SceneEffectRenderTargetContent,
            sourceTexture: MTLTexture,
            reservedTextures: [MTLTexture],
            commandBuffer: MTLCommandBuffer,
            elapsed: TimeInterval,
            pointerSnapshot: ScenePointerSnapshot,
            pipeline: MTLRenderPipelineState,
            sampler: MTLSamplerState,
            device: MTLDevice,
            fullScreenVertices: [Vertex]
        ) -> MTLTexture? {
            if let cached = renderTargetTexturesThisFrame[target.id] {
                return cached
            }
            let captured = target.captureObjectID.flatMap { capturedComposites[$0] }
            if let captured, target.effects.isEmpty { return captured }
            guard activeRenderTargetIDs.insert(target.id).inserted else {
                return sourceTexture
            }
            let outerReduction = frameEffectReduction, outerLayer = frameEffectLayer
            frameEffectReduction = 1
            if let owner = document.layers.first(where: {
                $0.transformSource?.objectID.map(String.init) == target.id.prefix { $0 != "-" }.description
            }) { frameEffectLayer = owner }
            defer {
                activeRenderTargetIDs.remove(target.id)
                frameEffectReduction = outerReduction
                frameEffectLayer = outerLayer
            }

            let targetWidth = max(1, Int(target.targetSize.width.rounded()))
            let targetHeight = max(1, Int(target.targetSize.height.rounded()))
            guard var processedTexture = resizeTexture(
                captured ?? sourceTexture,
                width: targetWidth,
                height: targetHeight,
                reservedTextures: reservedTextures,
                commandBuffer: commandBuffer,
                pipeline: pipeline,
                sampler: sampler,
                device: device,
                fullScreenVertices: fullScreenVertices)
            else { return nil }

            for (effectIndex, effect) in target.effects.enumerated()
            where effect.isVisible(settings: settings) {
                let passes = effect.shaderPasses.filter {
                    if case .sourceTranslated = $0.supportStatus {
                        return $0.compiledVertex != nil && $0.compiledFragment != nil
                    }
                    return false
                }
                guard !passes.isEmpty && passes.count == effect.shaderPasses.count else { continue }

                let effectInput = processedTexture
                var sequentialSource = effectInput
                let historyPrefix = "renderTarget/\(target.id)/\(effectIndex)/"
                var namedTargets: [String: MTLTexture] = [:]
                loadPersistentBuffers(of: effect, historyPrefix: historyPrefix,
                    input: effectInput, reserved: reservedTextures, into: &namedTargets, commandBuffer: commandBuffer,
                    pipeline: pipeline, sampler: sampler, device: device, fullScreenVertices: fullScreenVertices)
                var commands = effect.graphCommands.sorted { $0.index < $1.index }
                func executeCopies(before index: Int) {
                    while let command = commands.first, command.index < index {
                        commands.removeFirst()
                        if command.swaps {
                            let source = namedTargets[command.source]
                            namedTargets[command.source] = namedTargets[command.target]
                            namedTargets[command.target] = source
                            continue
                        }
                        let source = command.source == "previous" ? effectInput : namedTargets[command.source]
                        if let source, let copied = copyTexture(source, commandBuffer: commandBuffer, device: device,
                            excluding: reservedTextures + Array(namedTargets.values) + [effectInput, sequentialSource]) {
                            namedTargets[command.target] = copied
                        }
                    }
                }
                var effectSucceeded = true

                for pass in passes {
                    executeCopies(before: pass.index)
                    guard let passPipeline = self.pipeline(for: pass) else {
                        effectSucceeded = false
                        break
                    }
                    var passTextures = resolvedTextureBindings(
                        for: pass,
                        textureNamespace: "renderTargetEffect/\(target.id)",
                        effectIndex: effectIndex,
                        sequentialSource: sequentialSource,
                        effectInput: effectInput,
                        namedTargets: namedTargets)
                    resolveRenderTargetTextures(
                        for: pass,
                        textures: &passTextures,
                        reservedTextures: reservedTextures + [effectInput, sequentialSource] + Array(namedTargets.values),
                        commandBuffer: commandBuffer,
                        elapsed: elapsed,
                        pointerSnapshot: pointerSnapshot,
                        pipeline: pipeline,
                        sampler: sampler,
                        device: device,
                        fullScreenVertices: fullScreenVertices)
                    let activeInputs = Set((pass.compiledFragment?.reflection.textures.keys ?? Dictionary<String, Int>().keys)
                        .map { logicalTextureIndex(named: $0, pass: pass) })
                    if pass.inputBindings.keys.filter({ activeInputs.contains($0) }).contains(where: { passTextures[$0] == nil }) {
                        effectSucceeded = false
                        break
                    }

                    let (outputWidth, outputHeight) = pass.outputBuffer.size(forInput: effectInput.width, effectInput.height)
                    let outputFormat = Self.pixelFormat(for: pass.outputBuffer)
                    let normalizedTarget = pass.outputTarget?.lowercased()
                    let reusableTarget = normalizedTarget.flatMap { namedTargets[$0] }
                    let inputTextures = Array(passTextures.values)
                    let destination: MTLTexture?
                    if let reusableTarget,
                        reusableTarget.width == outputWidth,
                        reusableTarget.height == outputHeight, reusableTarget.pixelFormat == outputFormat,
                        !inputTextures.contains(where: { $0 === reusableTarget })
                    {
                        destination = reusableTarget
                    } else {
                        destination = scratchTexture(
                            width: outputWidth,
                            height: outputHeight,
                            pixelFormat: outputFormat,
                            device: device,
                            excluding: inputTextures + [effectInput] + reservedTextures + Array(namedTargets.values))
                    }
                    guard let destination else {
                        effectSucceeded = false
                        break
                    }

                    let textureResolutions = textureResolutions(
                        effect: effect,
                        pass: pass,
                        boundTextures: passTextures)
                    let outputSize = CGSize(width: destination.width, height: destination.height)
                    let descriptor = MTLRenderPassDescriptor()
                    descriptor.colorAttachments[0].texture = destination
                    descriptor.colorAttachments[0].clearColor = MTLClearColor(
                        red: 0, green: 0, blue: 0, alpha: 0)
                    descriptor.colorAttachments[0].loadAction = .clear
                    descriptor.colorAttachments[0].storeAction = .store
                    guard let encoder = commandBuffer.makeRenderCommandEncoder(
                        descriptor: descriptor)
                    else {
                        effectSucceeded = false
                        break
                    }
                    encoder.setRenderPipelineState(passPipeline)
                    let passVertices = effectVertices(for: pass, resolutions: textureResolutions, clipQuad: fullScreenVertices)
                    encoder.setVertexBytes(
                        passVertices,
                        length: MemoryLayout<Vertex>.stride * passVertices.count,
                        index: 30)
                    bindTextures(
                        for: pass,
                        texturesByLogicalIndex: passTextures,
                        sampler: sampler,
                        encoder: encoder)
                    bindUniforms(
                        for: pass,
                        stage: .vertex,
                        elapsed: elapsed,
                        pointerSnapshot: pointerSnapshot,
                        textureSize: outputSize,
                        textureResolutions: textureResolutions,
                        encoder: encoder)
                    bindUniforms(
                        for: pass,
                        stage: .fragment,
                        elapsed: elapsed,
                        pointerSnapshot: pointerSnapshot,
                        textureSize: outputSize,
                        textureResolutions: textureResolutions,
                        encoder: encoder)
                    encoder.drawPrimitives(
                        type: .triangle,
                        vertexStart: 0,
                        vertexCount: fullScreenVertices.count)
                    encoder.endEncoding()

                    sequentialSource = destination
                    if let normalizedTarget {
                        namedTargets[normalizedTarget] = destination
                    }
                }

                if effectSucceeded {
                    executeCopies(before: Int.max)
                    processedTexture = sequentialSource
                    for name in effect.persistentTargets.keys {
                        effectHistoryTextures[historyPrefix + name] = namedTargets[name]
                    }
                }
            }

            renderTargetTexturesThisFrame[target.id] = processedTexture
            return processedTexture
        }

        private func captureCompositionRegion(_ screen: MTLTexture, layer: SceneRenderLayer,
            elapsed: TimeInterval, commandBuffer: MTLCommandBuffer, pipeline: MTLRenderPipelineState,
            sampler: MTLSamplerState, device: MTLDevice, fullScreenVertices: [Vertex]) -> MTLTexture? {
            let geometry = layer.resolvedState(at: elapsed, settings: settings)
            let quad = makeVertices(geometry: geometry, runtime: displayedRuntime(of: layer, at: elapsed),
                canvasSize: document.canvasSize)
            let vertices = quad.map { source in
                Vertex(position: SIMD2<Float>(source.u * 2 - 1, 1 - source.v * 2), textureCoordinate: SIMD2<Float>((source.x + 1) * 0.5,
                    (1 - source.y) * 0.5))
            }
            let scale = min(1, 2048 / max(1, layer.fallbackSize.width, layer.fallbackSize.height))
            return resizeTexture(screen, width: max(1, Int(layer.fallbackSize.width * scale)),
                height: max(1, Int(layer.fallbackSize.height * scale)), reservedTextures: Array(capturedComposites.values),
                commandBuffer: commandBuffer, pipeline: pipeline, sampler: sampler, device: device,
                fullScreenVertices: vertices, forceCopy: true)
        }

        private func resizeTexture(
            _ sourceTexture: MTLTexture,
            width: Int,
            height: Int,
            reservedTextures: [MTLTexture],
            commandBuffer: MTLCommandBuffer,
            pipeline: MTLRenderPipelineState,
            sampler: MTLSamplerState,
            device: MTLDevice,
            fullScreenVertices: [Vertex],
            forceCopy: Bool = false
        ) -> MTLTexture? {
            if !forceCopy && sourceTexture.width == width && sourceTexture.height == height {
                return sourceTexture
            }
            guard let destination = scratchTexture(
                width: width,
                height: height,
                device: device,
                excluding: [sourceTexture] + reservedTextures + Array(capturedComposites.values))
            else { return nil }
            let descriptor = MTLRenderPassDescriptor()
            descriptor.colorAttachments[0].texture = destination
            descriptor.colorAttachments[0].clearColor = MTLClearColor(
                red: 0, green: 0, blue: 0, alpha: 0)
            descriptor.colorAttachments[0].loadAction = .clear
            descriptor.colorAttachments[0].storeAction = .store
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
            else { return nil }
            encoder.setRenderPipelineState(compositionPipeline(operation: .opaque) ?? pipeline)
            var tint = SIMD4<Float>(repeating: 1)
            var adjustment = SIMD4<Float>(0, 1, 1, 0)
            encoder.setFragmentBytes(&tint, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
            encoder.setFragmentBytes(&adjustment, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
            encoder.setFragmentTexture(nil, index: 1)
            encoder.setVertexBytes(
                fullScreenVertices,
                length: MemoryLayout<Vertex>.stride * fullScreenVertices.count,
                index: 0)
            var opacity: Float = 1
            encoder.setFragmentBytes(&opacity, length: MemoryLayout<Float>.stride, index: 0)
            encoder.setFragmentTexture(sourceTexture, index: 0)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(
                type: .triangle,
                vertexStart: 0,
                vertexCount: fullScreenVertices.count)
            encoder.endEncoding()
            return destination
        }

        private func logicalTextureIndex(
            named name: String,
            pass: SceneShaderRuntimePass
        ) -> Int {
            if let binding = pass.samplerBindings.first(where: {
                $0.name.caseInsensitiveCompare(name) == .orderedSame
            }) {
                return binding.textureIndex
            }
            let digits = name.reversed().prefix(while: \.isNumber).reversed()
            return Int(String(digits)) ?? 0
        }

        /// Shaders that project with the model matrix displace vertices in layer pixels; the
        /// others pass clip coordinates straight through.
        private func effectVertices(
            for pass: SceneShaderRuntimePass,
            resolutions: [Int: SceneTextureResolutionMetadata],
            clipQuad: [Vertex]
        ) -> [Vertex] {
            let key = pass.cacheKey
            let projects = passProjectsVertices[key] ?? {
                let value = pass.compiledVertex?.metalSource.contains(".g_ModelViewProjectionMatrix") == true
                passProjectsVertices[key] = value
                return value
            }()
            guard projects, let image = resolutions[0]?.imageSize else { return clipQuad }
            return clipQuad.map {
                Vertex(position: SIMD2($0.x * Float(max(1, image.width)) / 2, $0.y * Float(max(1, image.height)) / 2),
                    textureCoordinate: SIMD2($0.u, $0.v))
            }
        }

        private func bindUniforms(
            for pass: SceneShaderRuntimePass,
            stage: SceneShaderStage,
            elapsed: TimeInterval,
            pointerSnapshot: ScenePointerSnapshot,
            textureSize: CGSize,
            textureResolutions: [Int: SceneTextureResolutionMetadata],
            encoder: MTLRenderCommandEncoder
        ) {
            let compiled = stage == .vertex ? pass.compiledVertex : pass.compiledFragment
            guard let compiled, !compiled.reflection.buffers.isEmpty else { return }
            for metalIndex in Set(compiled.reflection.buffers.values) {
                guard let layout = passUniformLayouts[pass.cacheKey]?[stage]?[metalIndex] else { continue }
                var data = serializeUniforms(
                    bindings: pass.uniformBindings,
                    layout: layout,
                    elapsed: elapsed,
                    pointerSnapshot: pointerSnapshot,
                    textureSize: textureSize,
                    textureResolutions: textureResolutions)
                guard !data.isEmpty else { return }
                let dataCount = data.count
                data.withUnsafeMutableBytes { bytes in
                    guard let address = bytes.baseAddress else { return }
                    if dataCount > 4096 {
                        guard let buffer = renderContext.device?.makeBuffer(bytes: address, length: dataCount) else { return }
                        if stage == .vertex { encoder.setVertexBuffer(buffer, offset: 0, index: metalIndex) }
                        else { encoder.setFragmentBuffer(buffer, offset: 0, index: metalIndex) }
                    } else {
                        if stage == .vertex {
                            encoder.setVertexBytes(address, length: dataCount, index: metalIndex)
                        } else {
                            encoder.setFragmentBytes(address, length: dataCount, index: metalIndex)
                        }
                    }
                }
            }
        }

        func serializeUniforms(
            bindings: SceneShaderUniformBindings,
            layout: SceneShaderUniformLayout,
            elapsed: TimeInterval,
            pointerSnapshot: ScenePointerSnapshot,
            textureSize: CGSize,
            textureResolutions: [Int: SceneTextureResolutionMetadata]
        ) -> Data {
            var buffer = Data(count: layout.totalBufferSize)
            let valuesByName = Dictionary(
                uniqueKeysWithValues: bindings.entries.map {
                    ($0.layout.name.lowercased(), $0.value)
                })
            for entry in layout.entries {
                let value = runtimeUniformValue(
                    named: entry.name,
                    fallback: valuesByName[entry.name.lowercased()] ?? nil,
                    elapsed: elapsed,
                    pointerSnapshot: pointerSnapshot,
                    textureSize: textureSize,
                    textureResolutions: textureResolutions)
                let offset = entry.offset
                let size = entry.size

                guard offset >= 0 && offset + size <= buffer.count else { continue }

                if let arrayLength = entry.arrayLength, arrayLength > 0 {
                    let values: [SceneJSONValue]
                    if case .array(let arrayValues) = value {
                        values = arrayValues
                    } else {
                        values = Array(repeating: value ?? .double(0), count: arrayLength)
                    }
                    let stride = size / arrayLength
                    for elementIndex in 0..<arrayLength {
                        let element = values.indices.contains(elementIndex)
                            ? values[elementIndex] : .double(0)
                        writeUniform(
                            typeName: entry.typeName,
                            value: element,
                            into: &buffer,
                            offset: offset + elementIndex * stride,
                            size: stride, matrixColumnStride: entry.matrixColumnStride)
                    }
                } else {
                    writeUniform(
                        typeName: entry.typeName,
                        value: value,
                        into: &buffer,
                        offset: offset,
                        size: size, matrixColumnStride: entry.matrixColumnStride)
                }
            }
            return buffer
        }

        private func runtimeUniformValue(
            named name: String,
            fallback: SceneJSONValue?,
            elapsed: TimeInterval,
            pointerSnapshot: ScenePointerSnapshot,
            textureSize: CGSize,
            textureResolutions: [Int: SceneTextureResolutionMetadata]
        ) -> SceneJSONValue? {
            let key = name.lowercased().replacingOccurrences(of: "_", with: "")
            if key == "gtime" || key == "utime" || key == "time" {
                return .double(elapsed)
            }
            if let bands = settings.scriptRuntime?.audioSpectrum?.bands(forUniform: name) {
                return .array(bands.map(SceneJSONValue.double))
            }
            if key == "gpointerposition" || key == "upointerposition"
                || key == "pointerposition" || key == "uusernewposition"
            {
                let position = pointerSnapshot.shaderPosition
                return .array([.double(position.x), .double(position.y)])
            }
            if key == "gpointerpositionlast" || key == "upointerpositionlast"
                || key == "pointerpositionlast"
            {
                let position = pointerSnapshot.shaderPreviousPosition
                return .array([.double(position.x), .double(position.y)])
            }
            if key == "gparallaxposition" || key == "uparallaxposition"
                || key == "parallaxposition"
            {
                // Unlike the pointer, this position is measured upwards.
                return .array([.double(0.5 + frameParallaxDisplacement.x * 0.5),
                    .double(0.5 + frameParallaxDisplacement.y * 0.5)])
            }
            if key == "gpointerstate" || key == "upointerstate" || key == "pointerstate" {
                return .array(pointerSnapshot.shaderPointerState.map(SceneJSONValue.double))
            }
            if key.contains("projectionmatrix") {
                let resolution = Self.shaderTextureResolutionVector(
                    index: 0, fallbackSize: textureSize, metadataByIndex: textureResolutions)
                let half = CGSize(width: resolution[2] / 2, height: resolution[3] / 2)
                let matrix: [Double]
                switch key {
                case "gmodelviewprojectionmatrix":
                    matrix = [1 / half.width, 0, 0, 0, 0, 1 / half.height, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
                case "gmodelviewprojectionmatrixinverse", "geffectmodelviewprojectionmatrixinverse":
                    matrix = layerMatrix(half: half, inverse: true)
                case "geffectmodelviewprojectionmatrix":
                    // Used to look up the screen behind the layer. Metal textures start at the
                    // top, the convention these shaders otherwise handle under `#if HLSL`.
                    var screen = layerMatrix(half: half, inverse: false)
                    for column in stride(from: 1, to: 16, by: 4) { screen[column] = -screen[column] }
                    matrix = screen
                case "geffecttextureprojectionmatrixinverse":
                    matrix = layerMatrix(half: CGSize(width: 1, height: 1), inverse: true)
                case "geffecttextureprojectionmatrix":
                    matrix = layerMatrix(half: CGSize(width: 1, height: 1), inverse: false)
                default:
                    matrix = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
                }
                return .array(matrix.map(SceneJSONValue.double))
            }
            if key == "gtexelsize" || key == "gtexelsizehalf" {
                let factor = key == "gtexelsize" ? 1.0 : 0.5
                return .array([.double(factor / max(1, document.canvasSize.width)),
                    .double(factor / max(1, document.canvasSize.height))])
            }
            if key == "gscreen" {
                // Width, height and aspect ratio. Shaders divide by the ratio.
                let size = CGSize(width: max(1, document.canvasSize.width), height: max(1, document.canvasSize.height))
                return .array([.double(size.width), .double(size.height), .double(size.width / size.height)])
            }
            if key == "gframetime" { return .double(frameDuration) }
            if key == "gdaytime" {
                let time = Calendar.current.dateComponents([.hour, .minute, .second], from: Date())
                return .double(Double((time.hour ?? 0) * 3600 + (time.minute ?? 0) * 60 + (time.second ?? 0)) / 86400)
            }
            if key.hasPrefix("gtexture"), key.hasSuffix("resolution") {
                let indexText = key
                    .dropFirst("gtexture".count)
                    .dropLast("resolution".count)
                let index = Int(indexText) ?? 0
                return .array(Self.shaderTextureResolutionVector(
                    index: index,
                    fallbackSize: textureSize,
                    metadataByIndex: textureResolutions).map(SceneJSONValue.double))
            }
            if key == "gscreen" {
                let width = max(1, Double(textureSize.width))
                let height = max(1, Double(textureSize.height))
                return .array([
                    .double(width), .double(height), .double(width / height),
                ])
            }
            // Keep authored bindings intact until draw time: Scene Tools can change
            // these values without rebuilding the shader pipeline or document.
            if case .object = fallback,
                let sampled = fallback?.sampledVector(at: elapsed, settings: settings) {
                return .array(sampled.map(SceneJSONValue.double))
            }
            return fallback
        }

        /// Runtime motion plus the camera parallax, as the layer appears on screen.
        private func displayedRuntime(of layer: SceneRenderLayer, at time: TimeInterval) -> SceneLayerRuntimeState {
            var runtime = layer.runtimeState(at: time, settings: settings)
            let parallax = document.sceneSettings.parallaxOffset(
                depth: layer.displayedParallaxDepth(settings: settings), canvasSize: document.canvasSize,
                at: time, settings: settings, displacement: frameParallaxDisplacement)
            runtime.offset.width += parallax.width
            runtime.offset.height += parallax.height
            return runtime
        }

        /// Maps between the current layer's own space (±`half`, y up) and the screen's clip space.
        private func layerMatrix(half: CGSize, inverse: Bool) -> [Double] {
            let halfWidth = Double(half.width), halfHeight = Double(half.height)
            let unplaced = inverse
                ? [halfWidth, 0, 0, 0, 0, halfHeight, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
                : [1 / halfWidth, 0, 0, 0, 0, 1 / halfHeight, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
            guard let layer = frameEffectLayer else { return unplaced }
            let asset = layer.debugAssetPath?.lowercased() ?? ""
            if asset.contains("fullscreenlayer") || asset.contains("projectlayer") { return unplaced }
            let geometry = layer.resolvedState(at: frameElapsed, settings: settings)
            let runtime = displayedRuntime(of: layer, at: frameElapsed)
            let center = CGPoint(x: geometry.origin.x + runtime.offset.width,
                y: geometry.origin.y + runtime.offset.height)
            // Authored angles are counter-clockwise in y-up scene space; runtime motion is in display space.
            let angle = -geometry.rotation + runtime.rotation
            let x = geometry.size.width * runtime.scale.width * (geometry.flipX ? -0.5 : 0.5)
            let y = geometry.size.height * runtime.scale.height * (geometry.flipY ? 0.5 : -0.5)
            let c = viewportPosition(center, canvasSize: document.canvasSize)
            let right = viewportPosition(CGPoint(x: center.x + x * cos(angle),
                y: center.y + x * sin(angle)), canvasSize: document.canvasSize) - c
            let top = viewportPosition(CGPoint(x: center.x - y * sin(angle),
                y: center.y + y * cos(angle)), canvasSize: document.canvasSize) - c
            let determinant = Double(right.x * top.y - top.x * right.y)
            guard abs(determinant) > 0.000001 else { return unplaced }
            if !inverse {
                return [Double(right.x) / halfWidth, Double(right.y) / halfWidth, 0, 0,
                    Double(top.x) / halfHeight, Double(top.y) / halfHeight, 0, 0,
                    0, 0, 1, 0, Double(c.x), Double(c.y), 0, 1]
            }
            let m00 = Double(top.y) / determinant * halfWidth
            let m01 = -Double(top.x) / determinant * halfWidth
            let m10 = -Double(right.y) / determinant * halfHeight
            let m11 = Double(right.x) / determinant * halfHeight
            // Texture-local coordinates are centered on the layer. The X-Ray
            // shader itself applies the half-texture offset around the sprite.
            return [m00, m10, 0, 0, m01, m11, 0, 0, 0, 0, 1, 0,
                -m00 * Double(c.x) - m01 * Double(c.y),
                -m10 * Double(c.x) - m11 * Double(c.y), 0, 1]
        }

        private func pointerReferenceFrame(for view: MTKView) -> CGRect? {
            guard let window = view.window else { return nil }
            let boundsInWindow = view.convert(view.bounds, to: nil)
            let origin = window.convertPoint(toScreen: boundsInWindow.origin)
            return CGRect(origin: origin, size: boundsInWindow.size)
        }

        static func shaderTextureResolutionVector(
            index: Int,
            fallbackSize: CGSize,
            metadataByIndex: [Int: SceneTextureResolutionMetadata]
        ) -> [Double] {
            let metadata = metadataByIndex[index]
            return [
                max(1, Double(metadata?.textureSize.width ?? fallbackSize.width)),
                max(1, Double(metadata?.textureSize.height ?? fallbackSize.height)),
                max(1, Double(metadata?.imageSize.width ?? fallbackSize.width)),
                max(1, Double(metadata?.imageSize.height ?? fallbackSize.height)),
            ]
        }

        private func textureResolutions(
            effect: SceneEffectInstance,
            pass: SceneShaderRuntimePass,
            boundTextures: [Int: MTLTexture]
        ) -> [Int: SceneTextureResolutionMetadata] {
            var result = effect.textureResolutionsByIndex
            for (logicalIndex, texture) in boundTextures {
                // Another layer's picture is drawn at its authored size, whatever
                // reduction this layer uses.
                if case .renderTarget(let target)? = pass.textureContentsByIndex[logicalIndex] {
                    result[logicalIndex] = SceneTextureResolutionMetadata(
                        textureSize: target.targetSize, imageSize: target.targetSize)
                    continue
                }
                // Graph targets and the sequential source use their real allocation
                // size. Static assets retain sidecar image-vs-padding metadata.
                if logicalIndex == 0
                    || pass.inputBindings[logicalIndex] != nil
                    || result[logicalIndex] == nil
                {
                    var reduction = frameEffectReduction
                    if case .target(let name)? = pass.inputBindings[logicalIndex],
                        effect.buffers[name.lowercased()]?.fit != nil { reduction = 1 }
                    let size = CGSize(width: Double(texture.width) * reduction, height: Double(texture.height) * reduction)
                    result[logicalIndex] = SceneTextureResolutionMetadata(
                        textureSize: size,
                        imageSize: size)
                }
            }
            return result
        }

        private func writeUniform(
            typeName: String,
            value: SceneJSONValue?,
            into buffer: inout Data,
            offset: Int,
            size: Int,
            matrixColumnStride: Int? = nil
        ) {
            let type = typeName.lowercased()
            let vector = value?.vectorValue ?? value?.doubleValue.map { [$0] } ?? []
            var bytes: Data
            switch type {
            case "float":
                var scalar = Float(vector.first ?? 0)
                bytes = withUnsafeBytes(of: &scalar) { Data($0) }
            case "int", "uint", "bool":
                var scalar = Int32(type == "bool"
                    ? ((value?.boolValue ?? ((vector.first ?? 0) != 0)) ? 1 : 0)
                    : Int32(vector.first ?? 0))
                bytes = withUnsafeBytes(of: &scalar) { Data($0) }
            case "vec2", "ivec2", "uvec2", "bvec2":
                var packed = SIMD2<Float>(
                    Float(vector.value(at: 0, fallback: 0)),
                    Float(vector.value(at: 1, fallback: vector.first ?? 0)))
                bytes = withUnsafeBytes(of: &packed) { Data($0) }
            case "vec3", "ivec3", "uvec3", "bvec3":
                var packed = SIMD4<Float>(
                    Float(vector.value(at: 0, fallback: 0)),
                    Float(vector.value(at: 1, fallback: vector.first ?? 0)),
                    Float(vector.value(at: 2, fallback: vector.first ?? 0)),
                    0)
                bytes = withUnsafeBytes(of: &packed) { Data($0) }
            case "vec4", "ivec4", "uvec4", "bvec4":
                var packed = SIMD4<Float>(
                    Float(vector.value(at: 0, fallback: 0)),
                    Float(vector.value(at: 1, fallback: vector.first ?? 0)),
                    Float(vector.value(at: 2, fallback: vector.first ?? 0)),
                    Float(vector.value(at: 3, fallback: vector.first ?? 0)))
                bytes = withUnsafeBytes(of: &packed) { Data($0) }
            case "mat2", "mat3", "mat4":
                let dimension = type == "mat2" ? 2 : (type == "mat3" ? 3 : 4)
                bytes = Data()
                for column in 0..<dimension {
                    var packed = SIMD4<Float>(0, 0, 0, 0)
                    for row in 0..<dimension {
                        packed[row] = Float(
                            vector.value(at: column * dimension + row, fallback: 0))
                    }
                    bytes.append(withUnsafeBytes(of: &packed) { Data($0.prefix(matrixColumnStride ?? 16)) })
                }
            default:
                return
            }
            if bytes.count < size {
                bytes.append(Data(count: size - bytes.count))
            }
            buffer.replaceSubrange(offset..<(offset + size), with: bytes.prefix(size))
        }

        private func texture(for effectContent: SceneEffectTextureContent?) -> MTLTexture? {
            return nil
        }
    }
}
