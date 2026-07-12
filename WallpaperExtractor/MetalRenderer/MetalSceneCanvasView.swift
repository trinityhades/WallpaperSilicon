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

        private var passPipelines: [String: MTLRenderPipelineState] = [:]
        private var scratchTextures: [MTLTexture] = []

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

            func getOrMakeScreenEncoder() -> MTLRenderCommandEncoder? {
                if let currentEncoder { return currentEncoder }
                descriptor.colorAttachments[0].clearColor = clearColor
                descriptor.colorAttachments[0].loadAction = currentEncoder == nil && passPipelines.isEmpty ? .clear : .load
                descriptor.colorAttachments[0].storeAction = .store
                let enc = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
                currentEncoder = enc
                return enc
            }

            for layer in layers {
                guard let baseTexture = texture(for: layer.content) else { continue }
                
                let executablePasses = layer.rasterizedEffects(showEffectOverlays: settings.showEffectOverlays, settings: settings)
                    .flatMap { $0.shaderPasses }
                    .filter {
                        if case .sourceTranslated = $0.supportStatus { return true }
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
                    
                    for pass in executablePasses {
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
                        
                        passEncoder.setFragmentTexture(srcTexture, index: 0)
                        passEncoder.setFragmentSamplerState(sampler, index: 0)
                        
                        for (texIdx, _) in pass.resolvedTexturePaths {
                            if let paramTexture = self.texture(for: pass.textureContentsByIndex[texIdx]) {
                                passEncoder.setFragmentTexture(paramTexture, index: texIdx)
                                passEncoder.setFragmentSamplerState(sampler, index: texIdx)
                            }
                        }
                        
                        var uniformData = serializeUniforms(bindings: pass.uniformBindings, layout: pass.uniformLayout)
                        if !uniformData.isEmpty {
                            uniformData.withUnsafeBytes { rawBuf in
                                if let baseAddress = rawBuf.baseAddress {
                                    passEncoder.setVertexBytes(baseAddress, length: uniformData.count, index: 0)
                                    passEncoder.setVertexBytes(baseAddress, length: uniformData.count, index: 1)
                                    passEncoder.setFragmentBytes(baseAddress, length: uniformData.count, index: 0)
                                    passEncoder.setFragmentBytes(baseAddress, length: uniformData.count, index: 1)
                                }
                            }
                        }
                        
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
            let cacheKey = pass.mslTranslation.fingerprint
            if let cached = passPipelines[cacheKey] { return cached }
            
            guard let device = renderContext.device,
                  let vertexSource = pass.mslTranslation.vertexSource,
                  let fragmentSource = pass.mslTranslation.fragmentSource else { return nil }
            
            guard let vertexLibrary = try? renderContext.pipelineCache.library(source: vertexSource, key: cacheKey + "_vert") else { return nil }
            guard let fragmentLibrary = try? renderContext.pipelineCache.library(source: fragmentSource, key: cacheKey + "_frag") else { return nil }
            
            let symbol = sanitizedSymbolName(pass.shaderName)
            let vertexName = vertexSource.contains("main0") ? "main0" : (vertexSource.contains(symbol + "_vertex_main") ? symbol + "_vertex_main" : "main")
            let fragmentName = fragmentSource.contains("main0") ? "main0" : (fragmentSource.contains(symbol + "_fragment_main") ? symbol + "_fragment_main" : "main")
            
            guard let vertexFunc = vertexLibrary.makeFunction(name: vertexName),
                  let fragmentFunc = fragmentLibrary.makeFunction(name: fragmentName) else { return nil }
            
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertexFunc
            descriptor.fragmentFunction = fragmentFunc
            descriptor.vertexDescriptor = makeVertexDescriptor(reflection: pass.reflection)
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

        private func makeVertexDescriptor(reflection: SceneShaderReflection) -> MTLVertexDescriptor {
            let descriptor = MTLVertexDescriptor()
            for attrEntry in reflection.attributes {
                let name = attrEntry.name.lowercased()
                let location = (name.contains("position") || name.contains("pos")) ? 0 : 1
                let attr = descriptor.attributes[location]!
                if location == 0 {
                    attr.format = .float2
                    attr.offset = 0
                    attr.bufferIndex = 30
                } else {
                    attr.format = .float2
                    attr.offset = 8
                    attr.bufferIndex = 30
                }
            }
            descriptor.layouts[30].stride = 16
            descriptor.layouts[30].stepFunction = .perVertex
            return descriptor
        }

        private func serializeUniforms(bindings: SceneShaderUniformBindings, layout: SceneShaderUniformLayout) -> Data {
            var buffer = Data(count: layout.totalBufferSize)
            for entry in bindings.entries {
                guard let value = entry.value else { continue }
                let offset = entry.layout.offset
                let size = entry.layout.size
                
                guard offset >= 0 && offset + size <= buffer.count else { continue }
                
                let typeName = entry.layout.typeName.lowercased()
                var bytes = Data(count: size)
                
                if typeName == "float" {
                    let val = Float(value.doubleValue ?? 0.0)
                    bytes = withUnsafeBytes(of: val) { Data($0) }
                } else if typeName == "vec2" {
                    var val = SIMD2<Float>(0, 0)
                    if let vec = value.vectorValue {
                        if vec.count >= 2 {
                            val = SIMD2<Float>(Float(vec[0]), Float(vec[1]))
                        }
                    } else if let d = value.doubleValue {
                        val = SIMD2<Float>(Float(d), Float(d))
                    }
                    bytes = withUnsafeBytes(of: val) { Data($0) }
                } else if typeName == "vec3" {
                    var val = SIMD3<Float>(0, 0, 0)
                    if let vec = value.vectorValue {
                        if vec.count >= 3 {
                            val = SIMD3<Float>(Float(vec[0]), Float(vec[1]), Float(vec[2]))
                        }
                    } else if let d = value.doubleValue {
                        val = SIMD3<Float>(Float(d), Float(d), Float(d))
                    }
                    bytes = withUnsafeBytes(of: val) { Data($0) }
                    if bytes.count > size {
                        bytes = bytes.prefix(size)
                    }
                } else if typeName == "vec4" {
                    var val = SIMD4<Float>(0, 0, 0, 0)
                    if let vec = value.vectorValue {
                        if vec.count >= 4 {
                            val = SIMD4<Float>(Float(vec[0]), Float(vec[1]), Float(vec[2]), Float(vec[3]))
                        }
                    } else if let d = value.doubleValue {
                        val = SIMD4<Float>(Float(d), Float(d), Float(d), Float(d))
                    }
                    bytes = withUnsafeBytes(of: val) { Data($0) }
                } else if typeName == "int" || typeName == "integer" {
                    let val = Int32(value.doubleValue ?? 0.0)
                    bytes = withUnsafeBytes(of: val) { Data($0) }
                } else if typeName == "bool" || typeName == "boolean" {
                    let val = Int32((value.boolValue ?? false) ? 1 : 0)
                    bytes = withUnsafeBytes(of: val) { Data($0) }
                }
                
                if bytes.count == size {
                    buffer.replaceSubrange(offset..<(offset + size), with: bytes)
                }
            }
            return buffer
        }

        private func texture(for effectContent: SceneEffectTextureContent?) -> MTLTexture? {
            guard let effectContent else { return nil }
            switch effectContent {
            case .image(let image):
                return texture(for: .image(image))
            case .video:
                return nil
            case .renderTarget(let target):
                return texture(for: .image(target.sourceImage))
            }
        }

        private func sanitizedSymbolName(_ name: String) -> String {
            let allowed = CharacterSet.alphanumerics
            return String(name.unicodeScalars.filter { allowed.contains($0) })
        }
    }
}
