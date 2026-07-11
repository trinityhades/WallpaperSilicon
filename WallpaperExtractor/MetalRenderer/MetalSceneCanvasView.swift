@preconcurrency import Metal
@preconcurrency import MetalKit
import AppKit
import SwiftUI
import simd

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
            var position: SIMD2<Float>
            var textureCoordinate: SIMD2<Float>
        }

        private let renderContext = MetalRenderContext.shared
        private let inFlight = DispatchSemaphore(value: 3)
        private var pipeline: MTLRenderPipelineState?
        private var sampler: MTLSamplerState?
        private var textures: [ObjectIdentifier: MTLTexture] = [:]
        private var document: SceneRenderDocument
        private var settings: SceneRenderDebugSettings
        private var frameWindowRendered = 0
        private var frameWindowMissed = 0
        private var lastFrameTimestamp: CFTimeInterval?

        init(document: SceneRenderDocument, settings: SceneRenderDebugSettings) {
            self.document = document
            self.settings = settings
            super.init()
            pipeline = makePipeline()
            sampler = makeSampler()
        }

        func update(document: SceneRenderDocument, settings: SceneRenderDebugSettings) {
            self.document = document
            self.settings = settings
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
                  let sampler else { return }

            _ = inFlight.wait(timeout: .distantFuture)
            commandBuffer.addCompletedHandler { [inFlight] _ in inFlight.signal() }
            descriptor.colorAttachments[0].clearColor = clearColor
            descriptor.colorAttachments[0].loadAction = .clear
            descriptor.colorAttachments[0].storeAction = .store

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
                commandBuffer.commit()
                return
            }
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentSamplerState(sampler, index: 0)

            let elapsed = Date().timeIntervalSince(document.startedAt)
                * max(0, settings.playbackSpeed)
            let layers = document.layers
                .filter { $0.isVisible(settings: settings) }
                .sorted { $0.zIndex < $1.zIndex }

            for layer in layers {
                guard let texture = texture(for: layer.content) else { continue }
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
                encoder.setFragmentTexture(texture, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
            }

            encoder.endEncoding()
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

        private func texture(for content: SceneRenderLayer.Content) -> MTLTexture? {
            let image: NSImage
            switch content {
            case .image(let source):
                image = source
            case .puppet(let puppet):
                image = NSImage(
                    cgImage: puppet.textureCGImage,
                    size: NSSize(
                        width: puppet.textureCGImage.width,
                        height: puppet.textureCGImage.height))
            case .video, .text:
                return nil
            }

            let key = ObjectIdentifier(image)
            if let texture = textures[key] { return texture }
            guard let cgImage = image.cgImage(
                forProposedRect: nil,
                context: nil,
                hints: [.interpolation: NSImageInterpolation.high]),
                  let loader = renderContext.textureLoader,
                  let texture = try? loader.newTexture(
                    cgImage: cgImage,
                    options: [
                        .SRGB: false,
                        .textureUsage: MTLTextureUsage.shaderRead.rawValue,
                        .textureStorageMode: MTLStorageMode.private.rawValue,
                    ]) else { return nil }
            textures[key] = texture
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
            struct VertexIn { float2 position; float2 textureCoordinate; };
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
    }
}
