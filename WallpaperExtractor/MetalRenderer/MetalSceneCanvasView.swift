@preconcurrency import Metal
@preconcurrency import MetalKit
import AppKit
import SwiftUI
import simd
import AVFoundation
import CoreVideo

/// The public scene path owns one persistent MTKView per display. It deliberately
/// renders only safe base layers until translated passes are available; unsupported
/// content stays visible through diagnostics instead of creating per-layer views.
struct MetalSceneCanvasView: NSViewRepresentable {
    let document: SceneRenderDocument
    let debugSettings: SceneRenderDebugSettings
    let frameRate: Double

    func makeCoordinator() -> Coordinator {
        Coordinator(document: document, settings: debugSettings)
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MetalRenderContext.shared.device)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .invalid
        view.framebufferOnly = true
        view.autoResizeDrawable = false
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.preferredFramesPerSecond = max(1, Int(frameRate.rounded()))
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        context.coordinator.update(document: document, settings: debugSettings)
        view.preferredFramesPerSecond = max(1, Int(frameRate.rounded()))
        let budget = WallpaperPlaybackPolicyController.shared.budget
        view.isPaused = budget.isSuspended
        let backingScale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        view.drawableSize = CGSize(
            width: max(1, view.bounds.width * backingScale * budget.resolutionScale),
            height: max(1, view.bounds.height * backingScale * budget.resolutionScale))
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
        private var sampler: MTLSamplerState?

        // Textures keyed by layer ID (for base content) or "layerID/effectIndex/textureIndex"
        // for effect textures. Pre-baked on the main thread in update() so the Metal draw
        // thread never touches NSImage (which is not thread-safe).
        private var textures: [String: MTLTexture] = [:]

        private var document: SceneRenderDocument
        private var settings: SceneRenderDebugSettings
        private var frameWindowRendered = 0
        private var frameWindowMissed = 0
        private var lastFrameTimestamp: CFTimeInterval?

        private var passPipelines: [String: MTLRenderPipelineState] = [:]
        private var scratchTextures: [MTLTexture] = []

        // Video layer support: one AVPlayer + video output per URL.
        private struct VideoLayerState {
            let player: AVPlayer
            let output: AVPlayerItemVideoOutput

            // AVPlayerItemVideoOutput requires [String: Any] which isn't Sendable.
            // The dict is created once at first access and never mutated.
            nonisolated(unsafe) static let pixelBufferSettings: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
        }
        private var videoPlayers: [URL: VideoLayerState] = [:]
        private var videoTextureCache: CVMetalTextureCache?

        init(document: SceneRenderDocument, settings: SceneRenderDebugSettings) {
            self.document = document
            self.settings = settings
            super.init()
            pipeline = makePipeline()
            sampler = makeSampler()
            if let device = MetalRenderContext.shared.device {
                var cache: CVMetalTextureCache?
                CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
                videoTextureCache = cache
            }
        }

        func update(document: SceneRenderDocument, settings: SceneRenderDebugSettings) {
            self.document = document
            self.settings = settings
            // Pre-bake NSImage → MTLTexture on the main thread (NSImage is not thread-safe;
            // calling cgImage(forProposedRect:) from the Metal draw thread silently returns nil).
            prebakeTextures(for: document)
        }

        /// Converts every NSImage in the document to an MTLTexture while on the main thread.
        /// Called from updateNSView(_:context:) which SwiftUI guarantees runs on the main thread.
        private func prebakeTextures(for document: SceneRenderDocument) {
            guard let loader = renderContext.textureLoader else { return }
            for layer in document.layers {
                let baseKey = "layer/\(layer.id)"
                if textures[baseKey] == nil {
                    textures[baseKey] = makeMTLTexture(from: layer.content, loader: loader)
                }
                for (effectIndex, effect) in layer.effects.enumerated() {
                    for (texIndex, content) in effect.texturesByIndex {
                        let key = "effect/\(layer.id)/\(effectIndex)/\(texIndex)"
                        if textures[key] == nil {
                            textures[key] = makeEffectMTLTexture(from: content, loader: loader)
                        }
                    }
                }
            }
        }

        /// Extracts a CGImage from an NSImage using a bitmap-context fallback so that
        /// images without a direct CGImage representation (e.g. certain TexDecoder outputs)
        /// are still captured correctly.
        private func cgImage(from nsImage: NSImage) -> CGImage? {
            // Fast path — direct CGImage backing.
            if let cg = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) { return cg }
            // Slow path — draw into a bitmap context and extract.
            let width  = max(1, Int(nsImage.size.width))
            let height = max(1, Int(nsImage.size.height))
            guard let ctx = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            NSGraphicsContext.saveGraphicsState()
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.current = nsCtx
            nsImage.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
            NSGraphicsContext.restoreGraphicsState()
            return ctx.makeImage()
        }

        private func makeMTLTexture(
            from content: SceneRenderLayer.Content,
            loader: MTKTextureLoader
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
                return nil  // handled separately
            }
            guard let cg = cgImage(from: nsImage) else { return nil }
            return try? loader.newTexture(cgImage: cg, options: [
                .SRGB: false,
                .generateMipmaps: false,
                .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                .textureStorageMode: NSNumber(value: MTLStorageMode.shared.rawValue),
            ])
        }

        private func makeEffectMTLTexture(
            from content: SceneEffectTextureContent,
            loader: MTKTextureLoader
        ) -> MTLTexture? {
            switch content {
            case .image(let img):
                guard let cg = cgImage(from: img) else { return nil }
                return try? loader.newTexture(cgImage: cg, options: [
                    .SRGB: false,
                    .generateMipmaps: false,
                    .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                    .textureStorageMode: NSNumber(value: MTLStorageMode.shared.rawValue),
                ])
            case .renderTarget(let rt):
                guard let cg = cgImage(from: rt.sourceImage) else { return nil }
                return try? loader.newTexture(cgImage: cg, options: [
                    .SRGB: false,
                    .generateMipmaps: false,
                    .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                    .textureStorageMode: NSNumber(value: MTLStorageMode.shared.rawValue),
                ])
            case .video:
                return nil  // handled via AVPlayerItemVideoOutput at draw time
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            recordFrameArrival(targetFPS: max(1, view.preferredFramesPerSecond))
            guard !WallpaperPlaybackPolicyController.shared.budget.isSuspended,
                  let drawable = view.currentDrawable,
                  let descriptor = view.currentRenderPassDescriptor,
                  let commandQueue = renderContext.commandQueue,
                  let commandBuffer = commandQueue.makeCommandBuffer(),
                  let pipeline,
                  let sampler,
                  let device = renderContext.device else { return }

            _ = inFlight.wait(timeout: .distantFuture)
            commandBuffer.addCompletedHandler { [inFlight] _ in inFlight.signal() }

            let elapsed = Date().timeIntervalSince(document.startedAt)
                * max(0, settings.playbackSpeed)
            let layers = document.layers
                .filter { $0.isVisible(settings: settings) }
                .sorted { $0.zIndex < $1.zIndex }

            let fullScreenVertices = [
                Vertex(position: SIMD2<Float>(-1, -1), textureCoordinate: SIMD2<Float>(0, 1)),
                Vertex(position: SIMD2<Float>(-1, 1), textureCoordinate: SIMD2<Float>(0, 0)),
                Vertex(position: SIMD2<Float>(1, -1), textureCoordinate: SIMD2<Float>(1, 1)),
                Vertex(position: SIMD2<Float>(1, -1), textureCoordinate: SIMD2<Float>(1, 1)),
                Vertex(position: SIMD2<Float>(-1, 1), textureCoordinate: SIMD2<Float>(0, 0)),
                Vertex(position: SIMD2<Float>(1, 1), textureCoordinate: SIMD2<Float>(1, 0))
            ]

            var currentEncoder: MTLRenderCommandEncoder? = nil

            // Guarantee a clear pass even when every layer has a nil texture so the
            // background colour always renders (avoids black on first or stalled frames).
            func getOrMakeScreenEncoder() -> MTLRenderCommandEncoder? {
                if let currentEncoder { return currentEncoder }
                descriptor.colorAttachments[0].clearColor = clearColor
                descriptor.colorAttachments[0].loadAction = .clear
                descriptor.colorAttachments[0].storeAction = .store
                let enc = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
                currentEncoder = enc
                return enc
            }

            // Ensure at minimum the background is cleared even with no renderable layers.
            _ = getOrMakeScreenEncoder()

            for layer in layers {
                // Look up the pre-baked MTLTexture for this layer's base content.
                // For video layers, sample a fresh frame via AVPlayerItemVideoOutput.
                let baseTexture: MTLTexture?
                if case .video(let url) = layer.content {
                    baseTexture = videoTexture(for: url)
                } else if case .text = layer.content {
                    baseTexture = nil
                } else {
                    baseTexture = textures["layer/\(layer.id)"]
                }
                guard let baseTexture else { continue }
                
                let executablePasses = layer.rasterizedEffects(showEffectOverlays: settings.showEffectOverlays, settings: settings)
                    .flatMap { $0.shaderPasses }
                    .filter {
                        if case .sourceTranslated = $0.supportStatus {
                            return $0.compiledVertex != nil && $0.compiledFragment != nil
                        }
                        return false
                    }
                
                if executablePasses.isEmpty {
                    guard let encoder = getOrMakeScreenEncoder() else { continue }
                    encoder.setRenderPipelineState(pipeline)
                    encoder.setFragmentSamplerState(sampler, index: 0)
                    
                    let geometry = layer.resolvedState(at: elapsed, settings: settings)
                    let runtime = layer.runtimeState(at: elapsed, settings: settings)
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
                    encoder.setFragmentTexture(baseTexture, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
                } else {
                    if let enc = currentEncoder {
                        enc.endEncoding()
                        currentEncoder = nil
                    }
                    
                    let scratch = getScratchTextures(width: baseTexture.width, height: baseTexture.height, device: device)
                    guard scratch.count == 2 else { continue }
                    
                    var srcTexture = baseTexture
                    var dstTexture = scratch[0]
                    
                    for (passIdx, pass) in executablePasses.enumerated() {
                        guard let passPipeline = self.pipeline(for: pass) else { continue }
                        
                        let passDesc = MTLRenderPassDescriptor()
                        passDesc.colorAttachments[0].texture = dstTexture
                        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                        passDesc.colorAttachments[0].loadAction = .clear
                        passDesc.colorAttachments[0].storeAction = .store
                        
                        guard let passEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else { continue }
                        passEncoder.setRenderPipelineState(passPipeline)
                        
                        passEncoder.setVertexBytes(
                            fullScreenVertices,
                            length: MemoryLayout<Vertex>.stride * fullScreenVertices.count,
                            index: 30)
                        
                        bindTextures(
                            for: pass,
                            layerID: layer.id,
                            effectIndex: passIdx,
                            source: srcTexture,
                            sampler: sampler,
                            encoder: passEncoder)

                        bindUniforms(
                            for: pass,
                            stage: .vertex,
                            elapsed: elapsed,
                            textureSize: CGSize(width: srcTexture.width, height: srcTexture.height),
                            encoder: passEncoder)
                        bindUniforms(
                            for: pass,
                            stage: .fragment,
                            elapsed: elapsed,
                            textureSize: CGSize(width: srcTexture.width, height: srcTexture.height),
                            encoder: passEncoder)
                        
                        passEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: fullScreenVertices.count)
                        passEncoder.endEncoding()
                        
                        srcTexture = dstTexture
                        dstTexture = (dstTexture === scratch[0]) ? scratch[1] : scratch[0]
                    }
                    
                    guard let encoder = getOrMakeScreenEncoder() else { continue }
                    encoder.setRenderPipelineState(pipeline)
                    encoder.setFragmentSamplerState(sampler, index: 0)
                    
                    let geometry = layer.resolvedState(at: elapsed, settings: settings)
                    let runtime = layer.runtimeState(at: elapsed, settings: settings)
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
                    encoder.setFragmentTexture(srcTexture, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
                }
            }

            if let enc = currentEncoder {
                enc.endEncoding()
            }
            commandBuffer.present(drawable)
            commandBuffer.commit()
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

        /// Returns a live Metal texture sampled from the current video frame.
        /// Creates an AVPlayer the first time a URL is seen; thereafter just
        /// pulls the current pixel buffer from the AVPlayerItemVideoOutput.
        private func videoTexture(for url: URL) -> MTLTexture? {
            guard let cache = videoTextureCache else { return nil }

            // Lazily create player + output for this URL.
            if videoPlayers[url] == nil {
                // AVPlayerItemVideoOutput(outputSettings:) takes [String: Any]? — not Sendable
                // in the Apple SDK. Assign through a nonisolated(unsafe) local to silence
                // the strict-concurrency warning; the dict is read-only after construction.
                nonisolated(unsafe) let s: [String: Any] = VideoLayerState.pixelBufferSettings
                let output = AVPlayerItemVideoOutput(outputSettings: s)
                let item = AVPlayerItem(url: url)
                item.add(output)
                let player = AVPlayer(playerItem: item)
                player.actionAtItemEnd = .none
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
            // Use the player's current presentation time — this always returns a buffer
            // even on the very first frame (unlike hasNewPixelBuffer which can be false
            // until the player warms up).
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
            let halfWidth = geometry.size.width / 2
            let halfHeight = geometry.size.height / 2
            let angle = geometry.rotation + runtime.rotation
            let cosine = CGFloat(cos(angle))
            let sine = CGFloat(sin(angle))

            func position(_ x: CGFloat, _ y: CGFloat) -> SIMD2<Float> {
                let rotatedX = x * cosine - y * sine + center.x
                let rotatedY = x * sine + y * cosine + center.y
                return SIMD2(
                    Float((rotatedX / max(canvasSize.width, 1)) * 2 - 1),
                    Float(1 - (rotatedY / max(canvasSize.height, 1)) * 2))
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

        private func makePipeline() -> MTLRenderPipelineState? {
            guard let device = renderContext.device else { return nil }
            let source = """
            #include <metal_stdlib>
            using namespace metal;
            struct VertexIn {
                packed_float3 position;
                packed_float2 textureCoordinate;
                packed_float2 auxiliary;
            };
            struct VertexOut { float4 position [[position]]; float2 textureCoordinate; };
            vertex VertexOut wallpaperSceneVertex(
                uint id [[vertex_id]], const device VertexIn *vertices [[buffer(0)]]) {
                VertexOut out;
                out.position = float4(vertices[id].position, 0.0, 1.0);
                out.textureCoordinate = vertices[id].textureCoordinate;
                return out;
            }
            fragment float4 wallpaperSceneFragment(
                VertexOut in [[stage_in]], texture2d<float> texture [[texture(0)]],
                sampler textureSampler [[sampler(0)]], constant float &opacity [[buffer(0)]]) {
                float4 color = texture.sample(textureSampler, in.textureCoordinate);
                return float4(color.rgb, color.a * opacity);
            }
            """
            guard let library = try? renderContext.pipelineCache.library(
                source: source,
                key: "wallpaper-scene-base-v1"),
                  let vertex = library.makeFunction(name: "wallpaperSceneVertex"),
                  let fragment = library.makeFunction(name: "wallpaperSceneFragment") else {
                return nil
            }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            descriptor.colorAttachments[0].isBlendingEnabled = true
            descriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
            descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try? device.makeRenderPipelineState(descriptor: descriptor)
        }

        private func makeSampler() -> MTLSamplerState? {
            let descriptor = MTLSamplerDescriptor()
            descriptor.minFilter = .linear
            descriptor.magFilter = .linear
            descriptor.mipFilter = .linear
            descriptor.sAddressMode = .clampToEdge
            descriptor.tAddressMode = .clampToEdge
            return renderContext.device?.makeSamplerState(descriptor: descriptor)
        }

        private func getScratchTextures(width: Int, height: Int, device: MTLDevice) -> [MTLTexture] {
            if scratchTextures.count == 2 &&
               scratchTextures[0].width == width &&
               scratchTextures[0].height == height {
                return scratchTextures
            }
            
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: width,
                height: height,
                mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .private
            
            if let t1 = device.makeTexture(descriptor: desc),
               let t2 = device.makeTexture(descriptor: desc) {
                scratchTextures = [t1, t2]
            }
            return scratchTextures
        }

        private func pipeline(for pass: SceneShaderRuntimePass) -> MTLRenderPipelineState? {
            // Use pass.cacheKey (which incorporates source paths, reflection, and translation)
            // rather than mslTranslation.fingerprint, which collapses all failed/unsupported
            // shaders to the same key ("unsupported##") and poisons the cache across scenes.
            let cacheKey = pass.cacheKey
            if let cached = passPipelines[cacheKey] { return cached }
            
            guard let device = renderContext.device,
                  let vertexSource = pass.mslTranslation.vertexSource,
                  let fragmentSource = pass.mslTranslation.fragmentSource else { return nil }
            
            guard let vertexLibrary = try? renderContext.pipelineCache.library(source: vertexSource, key: cacheKey + "_vert") else { return nil }
            guard let fragmentLibrary = try? renderContext.pipelineCache.library(source: fragmentSource, key: cacheKey + "_frag") else { return nil }
            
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
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            descriptor.colorAttachments[0].isBlendingEnabled = true
            descriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
            descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            
            guard let pipelineState = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
            passPipelines[cacheKey] = pipelineState
            return pipelineState
        }

        private func makeVertexDescriptor(
            sourceReflection: SceneShaderReflection,
            compilerReflection: WallpaperShaderReflection
        ) -> MTLVertexDescriptor {
            let descriptor = MTLVertexDescriptor()
            // The full-screen Vertex struct layout (packed, 28 bytes):
            //   offset  0 → float3 position  (12 bytes)
            //   offset 12 → float2 texCoord  ( 8 bytes)
            //   offset 20 → float2 auxiliary ( 8 bytes)
            // Map SPIRV-Cross stage inputs by their reflection location index.
            // Location 0 → position, 1 → texCoord, 2+ → auxiliary.
            // We do NOT rely on attribute names because SPIRV-Cross can rename them
            // (e.g. a_Position, in_var_POSITION, in_var_TEXCOORD0).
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
            layerID: String,
            effectIndex: Int,
            source: MTLTexture,
            sampler: MTLSamplerState,
            encoder: MTLRenderCommandEncoder
        ) {
            guard let reflection = pass.compiledFragment?.reflection else { return }
            for (name, metalIndex) in reflection.textures {
                let logicalIndex = logicalTextureIndex(named: name, pass: pass)
                let texture: MTLTexture?
                if logicalIndex == 0 {
                    texture = source
                } else {
                    let effectTexKey = "effect/\(layerID)/\(effectIndex)/\(logicalIndex)"
                    texture = textures[effectTexKey]
                }
                if let texture {
                    encoder.setFragmentTexture(texture, index: metalIndex)
                }
            }
            for (_, metalIndex) in reflection.samplers {
                encoder.setFragmentSamplerState(sampler, index: metalIndex)
            }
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

        private func bindUniforms(
            for pass: SceneShaderRuntimePass,
            stage: SceneShaderStage,
            elapsed: TimeInterval,
            textureSize: CGSize,
            encoder: MTLRenderCommandEncoder
        ) {
            let compiled = stage == .vertex ? pass.compiledVertex : pass.compiledFragment
            guard let compiled, !compiled.reflection.buffers.isEmpty else { return }
            let layout = SceneShaderUniformLayout.build(
                reflection: pass.reflection,
                stage: stage)
            var data = serializeUniforms(
                bindings: pass.uniformBindings,
                layout: layout,
                elapsed: elapsed,
                textureSize: textureSize)
            guard !data.isEmpty else { return }
            let dataCount = data.count
            data.withUnsafeMutableBytes { bytes in
                guard let address = bytes.baseAddress else { return }
                for metalIndex in Set(compiled.reflection.buffers.values) {
                    if stage == .vertex {
                        encoder.setVertexBytes(address, length: dataCount, index: metalIndex)
                    } else {
                        encoder.setFragmentBytes(address, length: dataCount, index: metalIndex)
                    }
                }
            }
        }

        private func serializeUniforms(
            bindings: SceneShaderUniformBindings,
            layout: SceneShaderUniformLayout,
            elapsed: TimeInterval,
            textureSize: CGSize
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
                    textureSize: textureSize)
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
                            size: stride)
                    }
                } else {
                    writeUniform(
                        typeName: entry.typeName,
                        value: value,
                        into: &buffer,
                        offset: offset,
                        size: size)
                }
            }
            return buffer
        }

        private func runtimeUniformValue(
            named name: String,
            fallback: SceneJSONValue?,
            elapsed: TimeInterval,
            textureSize: CGSize
        ) -> SceneJSONValue? {
            let key = name.lowercased().replacingOccurrences(of: "_", with: "")
            if key == "gtime" || key == "utime" || key == "time" {
                return .double(elapsed)
            }
            if key.contains("modelviewprojection") || key == "gviewprojectionmatrix" {
                return .array([
                    .double(1), .double(0), .double(0), .double(0),
                    .double(0), .double(1), .double(0), .double(0),
                    .double(0), .double(0), .double(1), .double(0),
                    .double(0), .double(0), .double(0), .double(1),
                ])
            }
            if key.contains("textureresolution") || key == "gscreen" {
                let width = max(1, Double(textureSize.width))
                let height = max(1, Double(textureSize.height))
                return .array([
                    .double(width), .double(height),
                    .double(1 / width), .double(1 / height),
                ])
            }
            return fallback
        }

        private func writeUniform(
            typeName: String,
            value: SceneJSONValue?,
            into buffer: inout Data,
            offset: Int,
            size: Int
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
                    ? ((value?.boolValue ?? false) ? 1 : 0)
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
                    bytes.append(withUnsafeBytes(of: &packed) { Data($0) })
                }
            default:
                return
            }
            if bytes.count < size {
                bytes.append(Data(count: size - bytes.count))
            }
            buffer.replaceSubrange(offset..<(offset + size), with: bytes.prefix(size))
        }

        // No longer used — effect content textures are now pre-baked into the
        // textures dict in prebakeTextures(for:) and looked up by key in bindTextures.
        // Kept as a tombstone to avoid dangling references in call sites.
        private func texture(for effectContent: SceneEffectTextureContent?) -> MTLTexture? {
            return nil
        }


    }
}
