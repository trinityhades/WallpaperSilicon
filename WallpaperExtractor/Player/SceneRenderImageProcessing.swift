import AppKit
import CoreImage
import Metal
import MetalKit
import SwiftUI

struct SceneProcessedImageView: View {
    let image: NSImage
    let baseMaskImage: NSImage?
    let effects: [SceneEffectInstance]
    let targetSize: CGSize
    let time: TimeInterval
    let settings: SceneRenderDebugSettings
    let copyBackground: Bool
    let sceneBackgroundColor: Color

    var body: some View {
        if SceneMetalProcessedImageView.isSupported {
            SceneMetalProcessedImageView(
                image: image,
                baseMaskImage: baseMaskImage,
                effects: effects,
                copyBackground: copyBackground,
                sceneBackgroundColor: sceneBackgroundColor,
                targetSize: targetSize,
                time: time,
                settings: settings)
        } else {
            SceneProcessedImageFallbackView(
                image: image,
                baseMaskImage: baseMaskImage,
                effects: effects,
                copyBackground: copyBackground,
                sceneBackgroundColor: sceneBackgroundColor,
                targetSize: targetSize,
                time: time,
                settings: settings)
        }
    }
}

struct SceneProcessedImageFallbackView: View {
    let image: NSImage
    let baseMaskImage: NSImage?
    let effects: [SceneEffectInstance]
    let targetSize: CGSize
    let time: TimeInterval
    let settings: SceneRenderDebugSettings
    let copyBackground: Bool
    let sceneBackgroundColor: Color

    @State private var renderedImage: NSImage

    init(
        image: NSImage,
        baseMaskImage: NSImage?,
        effects: [SceneEffectInstance],
        copyBackground: Bool,
        sceneBackgroundColor: Color,
        targetSize: CGSize,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) {
        self.image = image
        self.baseMaskImage = baseMaskImage
        self.effects = effects
        self.copyBackground = copyBackground
        self.sceneBackgroundColor = sceneBackgroundColor
        self.targetSize = targetSize
        self.time = time
        self.settings = settings
        _renderedImage = State(initialValue: image)
    }

    var body: some View {
        Image(nsImage: renderedImage)
            .resizable()
            .interpolation(.high)
            .task(id: renderKey) {
                renderedImage = SceneMaskedImageRenderer.render(
                    image: image,
                    baseMaskImage: baseMaskImage,
                    effects: effects,
                    copyBackground: copyBackground,
                    sceneBackgroundColor: sceneBackgroundColor,
                    targetSize: targetSize,
                    time: quantizedTime,
                    settings: settings)
            }
    }

    private var quantizedTime: Double {
        floor(time * 30) / 30
    }

    private var renderKey: String {
        [
            "\(Int(targetSize.width.rounded()))x\(Int(targetSize.height.rounded()))",
            String(format: "%.3f", quantizedTime),
            String(format: "%.2f", settings.overlayStrength),
            String(format: "%.2f", settings.rayBlur),
            settings.scriptRuntime?.stateFingerprint ?? "noscript",
            copyBackground ? "copybg" : "nocopybg",
            effects.map(\.cacheKey).joined(separator: "|"),
        ].joined(separator: ":")
    }
}

struct SceneMetalProcessedImageView: NSViewRepresentable {
    static let isSupported = MTLCreateSystemDefaultDevice() != nil

    let image: NSImage
    let baseMaskImage: NSImage?
    let effects: [SceneEffectInstance]
    let copyBackground: Bool
    let sceneBackgroundColor: Color
    let targetSize: CGSize
    let time: TimeInterval
    let settings: SceneRenderDebugSettings

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: context.coordinator.device)
        view.framebufferOnly = false
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.autoResizeDrawable = true
        view.wantsLayer = true
        view.layer?.isOpaque = false
        view.layer?.backgroundColor = NSColor.clear.cgColor
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.delegate = context.coordinator
        context.coordinator.view = view
        context.coordinator.update(
            image: image,
            baseMaskImage: baseMaskImage,
            effects: effects,
            copyBackground: copyBackground,
            sceneBackgroundColor: sceneBackgroundColor,
            targetSize: targetSize,
            time: time,
            settings: settings)
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        context.coordinator.update(
            image: image,
            baseMaskImage: baseMaskImage,
            effects: effects,
            copyBackground: copyBackground,
            sceneBackgroundColor: sceneBackgroundColor,
            targetSize: targetSize,
            time: time,
            settings: settings)
        view.drawableSize = context.coordinator.drawableSize(for: view)
        view.setNeedsDisplay(view.bounds)
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        let device = MTLCreateSystemDefaultDevice()
        private lazy var commandQueue = device?.makeCommandQueue()
        private lazy var colorSpace =
            CGColorSpace(name: CGColorSpace.extendedSRGB) ?? CGColorSpaceCreateDeviceRGB()
        private lazy var ciContext: CIContext = {
            if let device {
                return CIContext(mtlDevice: device, options: [.cacheIntermediates: true])
            }
            return CIContext(options: nil)
        }()

        weak var view: MTKView?
        private var image: NSImage?
        private var baseMaskImage: NSImage?
        private var effects: [SceneEffectInstance] = []
        private var copyBackground = false
        private var sceneBackgroundColor = Color.clear
        private var targetSize: CGSize = .zero
        private var time: TimeInterval = 0
        private var settings = SceneRenderDebugSettings(
            showBaseContent: true,
            showEffectOverlays: true,
            showParticles: true,
            showHoverInspector: false,
            showLayerLab: false,
            layerLabTargetID: "",
            layerLabEffectIndex: 0,
            forceNormalBlend: false,
            overlayStrength: 0.4,
            rayBlur: 0.5,
            cursorParallaxStrength: 1,
            colorAdjustmentStrength: 0.35,
            textScale: 1,
            playbackSpeed: 1.0,
            scriptRuntime: nil,
            effectTimingProfiler: nil,
            frameTimingProfiler: nil)

        func update(
            image: NSImage,
            baseMaskImage: NSImage?,
            effects: [SceneEffectInstance],
            copyBackground: Bool,
            sceneBackgroundColor: Color,
            targetSize: CGSize,
            time: TimeInterval,
            settings: SceneRenderDebugSettings
        ) {
            self.image = image
            self.baseMaskImage = baseMaskImage
            self.effects = effects
            self.copyBackground = copyBackground
            self.sceneBackgroundColor = sceneBackgroundColor
            self.targetSize = targetSize
            self.time = floor(time * 30) / 30
            self.settings = settings
        }

        func drawableSize(for view: MTKView) -> CGSize {
            let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            return CGSize(
                width: max(1, view.bounds.width * scale),
                height: max(1, view.bounds.height * scale))
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let image,
                let drawable = view.currentDrawable,
                let commandQueue,
                let commandBuffer = commandQueue.makeCommandBuffer()
            else {
                return
            }

            let drawableSize = drawableSize(for: view)
            let ciBuildStart = DispatchTime.now().uptimeNanoseconds
            let ciImage = SceneMaskedImageRenderer.renderCIImage(
                image: image,
                baseMaskImage: baseMaskImage,
                effects: effects,
                copyBackground: copyBackground,
                sceneBackgroundColor: sceneBackgroundColor,
                targetSize: drawableSize,
                time: time,
                settings: settings)
            let ciBuildElapsed = DispatchTime.now().uptimeNanoseconds &- ciBuildStart
            settings.frameTimingProfiler?.record(
                stage: "image.ci.build",
                elapsedNanoseconds: ciBuildElapsed)

            let bounds = CGRect(origin: .zero, size: drawableSize)
            let ciRenderStart = DispatchTime.now().uptimeNanoseconds
            ciContext.render(
                ciImage,
                to: drawable.texture,
                commandBuffer: commandBuffer,
                bounds: bounds,
                colorSpace: colorSpace)
            let ciRenderElapsed = DispatchTime.now().uptimeNanoseconds &- ciRenderStart
            settings.frameTimingProfiler?.record(
                stage: "image.ci.render",
                elapsedNanoseconds: ciRenderElapsed)
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }
}

enum SceneMaskedImageRenderer {
    private static let context = CIContext(options: nil)
    private static let shaderExecutorCacheLock = NSLock()
    private static var shaderExecutorCache: [String: SceneShaderPassExecutor] = [:]
    private static let runtimeLogLock = NSLock()
    private static var runtimeLoggedPassKeys: Set<String> = []

    private enum SceneShaderPassExecutor {
        case genericImage
        case blend
        case waterFlow
        case water
        case blur
        case shake
        case vhs
        case foliage
        case iris
        case refraction
        case xray
        case godRays
        case caustics
        case shimmer
        case audioBar
        case depthParallax
        case localContrast
        case tint
        case fluidSimulation
        case shine
        case chromaticAberration
        case legacyHeuristic
    }

    static func renderCIImage(
        image: NSImage,
        baseMaskImage: NSImage?,
        effects: [SceneEffectInstance],
        copyBackground: Bool,
        sceneBackgroundColor: Color,
        targetSize: CGSize,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        guard let sourceImage = ciImage(from: image) else {
            return clearImage(extent: CGRect(origin: .zero, size: targetSize))
        }
        let renderSize = CGSize(
            width: max(1, targetSize.width.rounded()),
            height: max(1, targetSize.height.rounded()))
        let extent = CGRect(origin: .zero, size: renderSize)
        let processingScale = recommendedProcessingScale(
            effects: effects,
            renderSize: renderSize)
        let adaptiveScale = settings.adaptiveImageProcessingScale
        let effectiveProcessingScale = min(processingScale, adaptiveScale)
        let processingSize = CGSize(
            width: max(1, (renderSize.width * effectiveProcessingScale).rounded()),
            height: max(1, (renderSize.height * effectiveProcessingScale).rounded()))
        let processingExtent = CGRect(origin: .zero, size: processingSize)
        var current = resized(sourceImage, to: processingExtent)

        for effect in effects where effect.visible {
            if effect.hasAuthoritativeShaderPasses {
                current = timedEffect(effect: effect, settings: settings) {
                    applyAuthoritativeShaderPasses(
                        to: current,
                        effect: effect,
                        time: time,
                        settings: settings)
                }
                continue
            }
            switch effect.kind {
            case .blend:
                current = timedEffect(effect: effect, settings: settings) {
                    applyBlend(to: current, effect: effect, time: time, settings: settings)
                }
            case .water:
                current = timedEffect(effect: effect, settings: settings) {
                    applyWater(to: current, effect: effect, time: time, settings: settings)
                }
            case .waterFlow:
                current = timedEffect(effect: effect, settings: settings) {
                    applyWaterFlow(
                        to: current, effect: effect, time: time, settings: settings)
                }
            case .foliage:
                current = timedEffect(effect: effect, settings: settings) {
                    applyFoliage(to: current, effect: effect, time: time, settings: settings)
                }
            case .iris:
                current = timedEffect(effect: effect, settings: settings) {
                    applyIris(to: current, effect: effect, time: time, settings: settings)
                }
            case .refraction:
                current = timedEffect(effect: effect, settings: settings) {
                    applyRefraction(
                        to: current, effect: effect, time: time, settings: settings)
                }
            case .xray:
                current = timedEffect(effect: effect, settings: settings) {
                    applyXRay(to: current, effect: effect, time: time, settings: settings)
                }
            case .godRays, .lightShafts:
                current = timedEffect(effect: effect, settings: settings) {
                    applyGodRays(to: current, effect: effect, time: time, settings: settings)
                }
            default:
                continue
            }
        }

        if let baseMaskImage,
            let mask = preparedMask(baseMaskImage, extent: processingExtent),
            let masked = blendWithMask(
                input: current, background: clearImage(extent: processingExtent), mask: mask)
        {
            current = masked
        }

        if effectiveProcessingScale < 0.999 {
            current = resized(current, to: extent)
        }

        return current.cropped(to: extent)
    }

    private static func timedEffect(
        effect: SceneEffectInstance,
        settings: SceneRenderDebugSettings,
        operation: () -> CIImage
    ) -> CIImage {
        guard let profiler = settings.effectTimingProfiler else {
            return operation()
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let result = operation()
        let elapsed = DispatchTime.now().uptimeNanoseconds &- start
        profiler.record(kind: effect.kind, elapsedNanoseconds: elapsed)
        return result
    }

    private static func recommendedProcessingScale(
        effects: [SceneEffectInstance],
        renderSize: CGSize
    ) -> CGFloat {
        let maxDimension = max(renderSize.width, renderSize.height)
        let hasHeavyEffect = effects.contains { effect in
            if effect.kind == .godRays || effect.kind == .lightShafts {
                return true
            }
            return effect.shaderPasses.count >= 3
        }

        if hasHeavyEffect && maxDimension >= 3000 {
            return 0.4
        }
        if hasHeavyEffect && maxDimension >= 2200 {
            return 0.5
        }
        if maxDimension >= 4096 {
            return 0.67
        }
        return 1.0
    }

    private static func applyAuthoritativeShaderPasses(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let executablePasses = effect.shaderPasses
            .sorted { $0.index < $1.index }
            .filter(\.isExecutableCandidate)

        guard !executablePasses.isEmpty else {
            logShaderRuntimeDiagnostics(for: effect)
            return image
        }

        let effectInputImage = image
        var current = image
        for runtimePass in executablePasses {
            current = applyShaderRuntimePass(
                to: current,
                originalImage: effectInputImage,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        return current
    }

    private static func applyShaderRuntimePass(
        to image: CIImage,
        originalImage: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let shaderName = runtimePass.shaderName.lowercased()
        let effectSource = effect.source.lowercased()

        if shaderName.contains("pulse") || effectSource.contains("/pulse_") {
            return applyPulseRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }

        // Linux wallpaperengine uses explicit pass semantics for known effect shaders.
        // Prefer shader-name authority over generic translation classification.
        if shaderName.contains("shake") || effectSource.contains("effects/shake") {
            return applyShakeRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("waterwaves") || shaderName.contains("waterripple")
            || (shaderName.contains("water") && !shaderName.contains("waterflow"))
            || effectSource.contains("effects/water")
        {
            return applyWaterRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }

        let executor = resolveShaderExecutor(for: runtimePass)
        switch executor {
        case .genericImage:
            return applyGenericImageRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .blend:
            return applyBlendRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .waterFlow:
            return applyWaterFlowRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .water:
            return applyWaterRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .blur:
            return applyBlurRuntimePass(
                to: image,
                originalImage: originalImage,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .shake:
            return applyShakeRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .vhs:
            return applyVHSRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .foliage:
            return applyFoliageRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .iris:
            return applyIris(to: image, effect: effect, time: time, settings: settings)
        case .refraction:
            return applyRefraction(to: image, effect: effect, time: time, settings: settings)
        case .xray:
            return applyXRay(to: image, effect: effect, time: time, settings: settings)
        case .godRays:
            return applyGodRays(to: image, effect: effect, time: time, settings: settings)
        case .caustics:
            return applyCausticsRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .shimmer:
            return applyShimmerRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .audioBar:
            return applyAudioBarRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .depthParallax:
            return applyDepthParallaxRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .localContrast:
            return applyLocalContrastRuntimePass(
                to: image, originalImage: originalImage, effect: effect, runtimePass: runtimePass,
                time: time, settings: settings)
        case .tint:
            return applyTintRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .fluidSimulation:
            return applyFluidSimulationRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .shine:
            return applyShineRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .chromaticAberration:
            return applyChromaticAberrationRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .legacyHeuristic:
            return applyLegacyHeuristicShaderPass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
    }

    private static func resolveShaderExecutor(for runtimePass: SceneShaderRuntimePass)
        -> SceneShaderPassExecutor
    {
        let cacheKey = runtimePass.cacheKey

        shaderExecutorCacheLock.lock()
        if let cached = shaderExecutorCache[cacheKey] {
            shaderExecutorCacheLock.unlock()
            return cached
        }
        shaderExecutorCacheLock.unlock()

        let resolved: SceneShaderPassExecutor
        if runtimePass.mslTranslation.isTranslatable {
            switch runtimePass.mslTranslation.kind {
            case .genericImage:
                resolved = .genericImage
            case .blend:
                resolved = .blend
            case .waterFlow:
                resolved = .waterFlow
            case .water:
                resolved = .water
            case .blur:
                resolved = .blur
            case .shake:
                resolved = .shake
            case .vhs:
                resolved = .vhs
            case .foliage:
                resolved = .foliage
            case .iris:
                resolved = .iris
            case .refraction:
                resolved = .refraction
            case .xray:
                resolved = .xray
            case .godRays:
                resolved = .godRays
            case .caustics:
                resolved = .caustics
            case .shimmer:
                resolved = .shimmer
            case .audioBar:
                resolved = .audioBar
            case .depthParallax:
                resolved = .depthParallax
            case .localContrast:
                resolved = .localContrast
            case .tint:
                resolved = .tint
            case .fluidSimulation:
                resolved = .fluidSimulation
            case .shine:
                resolved = .shine
            case .chromaticAberration:
                resolved = .chromaticAberration
            case .unsupported, .missingStage:
                resolved = .legacyHeuristic
            }
        } else {
            resolved = .legacyHeuristic
        }

        shaderExecutorCacheLock.lock()
        shaderExecutorCache[cacheKey] = resolved
        shaderExecutorCacheLock.unlock()
        return resolved
    }

    private static func applyLegacyHeuristicShaderPass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let shaderName = runtimePass.shaderName.lowercased()
        if shaderName.contains("shadow") || shaderName.contains("opacity") {
            return applyBlend(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("spin") {
            return applyShakeRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("tone_mapping") || shaderName.contains("grading")
            || shaderName.contains("color_grading") || shaderName.contains("hue_shift")
            || shaderName.contains("psyhue")
        {
            return applyToneMappingRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("colorkey") || shaderName.contains("crt_scan")
            || shaderName.contains("lens_dist") || shaderName.contains("chromatic")
        {
            return applyChromaticAberrationRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("sharpness") || shaderName.contains("localcontrast") {
            return applyLocalContrastRuntimePass(
                to: image,
                originalImage: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("audio_bar") || shaderName.contains("audiobar") {
            return applyAudioBarRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("topographic") || shaderName.contains("depthparallax") {
            return applyDepthParallaxRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("blend") {
            return applyBlend(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("scroll") {
            return applyWaterFlow(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("waterflow") || shaderName.contains("flow") {
            return applyWaterFlow(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("water") {
            return applyWater(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("foliage") || shaderName.contains("leaf") {
            return applyFoliageRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("iris") {
            return applyIris(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("refract") {
            return applyRefraction(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("xray") {
            return applyXRay(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("god") || shaderName.contains("shaft") {
            return applyGodRays(to: image, effect: effect, time: time, settings: settings)
        }
        logShaderRuntimeDiagnostics(for: effect, pass: runtimePass)
        return image
    }

    private static func applyBlendRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let framebufferSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture0", "framebuffer"], fallback: 0)
        let blendSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture1", "blend"], fallback: 1)
        let baseImage =
            runtimeTextureImage(
                at: framebufferSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image) ?? image
        guard
            let blendCIImage = runtimeTextureImage(
                at: blendSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image)
        else {
            return image
        }

        let alphaMultiply = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["alphamultiply", "alpha", "opacity"],
                uniformKeys: ["g_alphamultiply"],
                fallback: 1,
                time: time,
                settings: settings),
            0,
            1)
        let multiply = max(
            0,
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["multiply"],
                uniformKeys: ["g_multiply"],
                fallback: 1,
                time: time,
                settings: settings))
        let opacityMaskSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture2", "opacitymask", "mask"], fallback: 2)
        let useOpacityMask = runtimeComboEnabled(
            runtimePass: runtimePass, name: "opacitymask", fallback: false)
        let opacityMaskImage =
            (useOpacityMask
                ? runtimeTextureImage(
                    at: opacityMaskSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image) : nil)
            ?? CIImage(color: .white).cropped(to: extent)
        let writeAlpha = runtimeComboEnabled(
            runtimePass: runtimePass, name: "writealpha", fallback: false)
        let blendMode = Float(
            runtimeBlendMode(
                effect: effect, runtimePass: runtimePass, time: time, settings: settings))

        logRuntimePassOnce(
            runtimePass,
            message:
                "blend slots fb=\(framebufferSlot) blend=\(blendSlot) opacity=\(opacityMaskSlot) opacityMask=\(useOpacityMask) writeAlpha=\(writeAlpha) blendMode=\(Int(blendMode))"
        )

        guard
            let blended = blendApplyKernel.apply(
                extent: extent,
                arguments: [
                    baseImage,
                    blendCIImage,
                    opacityMaskImage,
                    blendMode,
                    Float(multiply),
                    Float(alphaMultiply),
                    writeAlpha ? Float(1) : Float(0),
                ])?.cropped(to: extent)
        else {
            return image
        }
        return blended
    }

    private static func applyWaterFlowRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let speed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["speed"],
            uniformKeys: ["g_flowspeed", "g_speed"],
            fallback: 1.0,
            time: time,
            settings: settings)
        let strength = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["strength"],
                uniformKeys: ["g_flowamp", "g_strength"],
                fallback: 1.0,
                time: time,
                settings: settings), 0.01, 2)
        let phaseScale = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["phasescale"],
                uniformKeys: ["g_flowphasescale"],
                fallback: 2.0,
                time: time,
                settings: settings), 0.01, 10)

        let flowSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture1", "flow", "flowmap"], fallback: 1)
        let phaseSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture2", "phase", "offset"], fallback: 2)
        let speedText = String(format: "%.3f", speed)
        let strengthText = String(format: "%.3f", strength)
        let phaseScaleText = String(format: "%.3f", phaseScale)

        logRuntimePassOnce(
            runtimePass,
            message:
                "waterflow slots flow=\(flowSlot) phase=\(phaseSlot) speed=\(speedText) strength=\(strengthText) phaseScale=\(phaseScaleText)"
        )

        let flowMapCIImage =
            runtimeTextureImage(
                at: flowSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image)
            ?? CIImage(color: CIColor(red: 0.498, green: 0.498, blue: 0, alpha: 1)).cropped(
                to: extent)

        let phaseMapCIImage =
            runtimeTextureImage(
                at: phaseSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image)
            ?? CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(
                to: extent)

        let maxDisplace = Float(max(extent.width, extent.height) * strength * 0.1)
        guard
            let warped = waterFlowKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(dx: -CGFloat(maxDisplace) * 2, dy: -CGFloat(maxDisplace) * 2)
                },
                arguments: [
                    image,
                    flowMapCIImage,
                    phaseMapCIImage,
                    Float(time),
                    Float(speed),
                    Float(strength),
                    Float(phaseScale),
                    Float(extent.width),
                    Float(extent.height),
                ])?.cropped(to: extent)
        else {
            return image
        }

        return warped
    }

    private static func applyWaterRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        if isWaterWavesPass(runtimePass, effect: effect) {
            return applyWaterWavesRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if isWaterRipplePass(runtimePass, effect: effect) {
            return applyWaterRippleRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        return applyWater(to: image, effect: effect, time: time, settings: settings)
    }

    private static func applyFoliageRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent

        // MODE=1 is vertex sway in WE. In image-space rendering we cannot move mesh vertices,
        // so approximate it with UV sway instead of freezing the pass.
        let mode = runtimeComboInt(runtimePass: runtimePass, name: "mode", fallback: 0)
        if mode == 1 {
            logRuntimePassOnce(
                runtimePass, message: "foliage mode=vertex, approximating with UV sway")
        }

        let strength = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["strength", "amount"],
                uniformKeys: ["g_strength"],
                fallback: 0.4,
                time: time,
                settings: settings), 0.01, 1)
        let noiseScale = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["scale", "noisescale"],
                uniformKeys: ["g_noisescale", "g_scale"],
                fallback: 0.05,
                time: time,
                settings: settings), 0, 1)
        let ratio = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["ratio"],
                uniformKeys: ["g_ratio"],
                fallback: 0.3,
                time: time,
                settings: settings), 0.01, 10)
        let speed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["speeduv", "speed"],
            uniformKeys: ["g_speed"],
            fallback: 5,
            time: time,
            settings: settings)
        let effectiveSpeed = speed * 3
        let phase = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["phase"],
            uniformKeys: ["g_phase"],
            fallback: 0.5,
            time: time,
            settings: settings)
        let power = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["power"],
                uniformKeys: ["g_power"],
                fallback: 1,
                time: time,
                settings: settings), 0.01, 2)
        let direction = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["scrolldirection", "direction"],
            uniformKeys: ["g_direction"],
            fallback: 0,
            time: time,
            settings: settings)

        let maskSlot = samplerSlot(
            in: runtimePass,
            preferredNames: ["g_texture1", "mask", "opacity"],
            fallback: 1)
        let noiseSlot = samplerSlot(
            in: runtimePass,
            preferredNames: ["g_texture2", "noise"],
            fallback: 2)
        let maskReference = runtimePass.rawTextureReferences[maskSlot]?.lowercased() ?? ""
        let useMaskCombo = runtimeComboEnabled(
            runtimePass: runtimePass,
            name: "mask",
            fallback: effect.textureImage(at: maskSlot) != nil || effect.primaryMaskImage != nil)
        let useMask = useMaskCombo && !maskReference.contains("util/white")

        let maskImage =
            (useMask
                ? runtimeTextureImage(
                    at: maskSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image)
                : nil)
            ?? CIImage(color: .white).cropped(to: extent)

        let baseScale = max(0.005, abs(noiseScale))
        let noiseAspect = max(0.01, ratio)
        let noiseTranslation = CGPoint(x: time * effectiveSpeed * 16, y: time * effectiveSpeed * 9)
        let noiseImage: CIImage
        if let authoredNoise = runtimeTextureImage(
            at: noiseSlot,
            effect: effect,
            runtimePass: runtimePass,
            extent: extent,
            sourceImage: image)
        {
            noiseImage =
                tiledTexture(
                    authoredNoise,
                    extent: extent,
                    scale: CGSize(width: baseScale, height: baseScale * noiseAspect),
                    translation: noiseTranslation
                ) ?? authoredNoise
        } else {
            // Fallback to smoothed noise so foliage sway remains broad and organic,
            // instead of high-frequency pixel shimmer.
            let procedural = smoothedProceduralNoise(extent: extent)
            noiseImage =
                tiledTexture(
                    procedural,
                    extent: extent,
                    scale: CGSize(width: baseScale, height: baseScale * noiseAspect),
                    translation: noiseTranslation
                ) ?? procedural
        }

        // Mirror WE UV-mode scaling:
        // amp = strength^2 * 0.005, then multiplied by summed 4-wave terms and
        // rotated direction weights derived from aspect+ratio.
        let aspect = max(0.0001, (extent.width / max(extent.height, 1)) * ratio)
        let baseDirectionX = 1 / aspect
        let baseDirectionY = aspect
        let cosDirection = cos(direction)
        let sinDirection = sin(direction)
        let directionWeightX = baseDirectionX * cosDirection - baseDirectionY * sinDirection
        let directionWeightY = baseDirectionX * sinDirection + baseDirectionY * cosDirection
        let amplitudeScale = strength * strength * 0.005 * 4
        let amountX = Float(extent.width * amplitudeScale * directionWeightX)
        let amountY = Float(extent.height * amplitudeScale * directionWeightY)

        guard
            let warped = foliageWarpKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(dx: -abs(CGFloat(amountX)) * 2, dy: -abs(CGFloat(amountY)) * 2)
                },
                arguments: [
                    image,
                    noiseImage,
                    Float(time),
                    amountX,
                    amountY,
                    Float(effectiveSpeed),
                    Float(phase),
                    Float(power),
                ])?.cropped(to: extent)
        else {
            return image
        }

        if useMask {
            return blendWithMask(input: warped, background: image, mask: maskImage) ?? warped
        }
        return warped
    }

    private static func applyWaterWavesRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let primaryDirectionAngle = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["direction"],
            uniformKeys: ["g_direction"],
            fallback: effect.double(["direction"], fallback: 0, at: time, settings: settings),
            time: time,
            settings: settings)
        let primaryDirection = shaderDirectionVector(angle: primaryDirectionAngle)
        let primaryScale = min(
            max(
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["scale"],
                    uniformKeys: ["g_scale"],
                    fallback: effect.double(["scale"], fallback: 200, at: time, settings: settings),
                    time: time,
                    settings: settings) / 10,
                0.1),
            1000)
        let primarySpeed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["speed"],
            uniformKeys: ["g_speed"],
            fallback: effect.double(["speed"], fallback: 5, at: time, settings: settings),
            time: time,
            settings: settings)
        let primaryExponent = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["exponent"],
            uniformKeys: ["g_exponent"],
            fallback: effect.double(["exponent"], fallback: 1, at: time, settings: settings),
            time: time,
            settings: settings)
        let primaryStrengthRaw = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["strength"],
            uniformKeys: ["g_strength"],
            fallback: effect.double(["strength"], fallback: 0.1, at: time, settings: settings),
            time: time,
            settings: settings)
        let primaryStrength = min(max(primaryStrengthRaw, 0), 1)

        let hasDualWaves = runtimeComboEnabled(
            runtimePass: runtimePass,
            name: "dualwaves",
            fallback: effect.hasValue(["direction2", "speed2", "scale2", "exponent2", "offset2"]))
        let secondaryDirectionAngle = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["direction2"],
            uniformKeys: ["g_direction2"],
            fallback: effect.double(["direction2"], fallback: 0, at: time, settings: settings),
            time: time,
            settings: settings)
        let secondaryDirection = shaderDirectionVector(angle: secondaryDirectionAngle)
        let secondaryScale = min(
            max(
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["scale2"],
                    uniformKeys: ["g_scale2"],
                    fallback: effect.double(["scale2"], fallback: 66, at: time, settings: settings),
                    time: time,
                    settings: settings) / 10,
                0.1),
            1000)
        let secondarySpeed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["speed2"],
            uniformKeys: ["g_speed2"],
            fallback: effect.double(["speed2"], fallback: 3, at: time, settings: settings),
            time: time,
            settings: settings)
        let secondaryExponent = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["exponent2"],
            uniformKeys: ["g_exponent2"],
            fallback: effect.double(
                ["exponent2"], fallback: primaryExponent, at: time, settings: settings),
            time: time,
            settings: settings)
        let secondaryOffset = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["offset2"],
            uniformKeys: ["g_offset2"],
            fallback: effect.double(["offset2"], fallback: 0, at: time, settings: settings),
            time: time,
            settings: settings)

        let maskSlot = samplerSlot(
            in: runtimePass,
            preferredNames: ["g_texture1", "mask", "opacity"],
            fallback: 1)
        let useMask = runtimeComboEnabled(
            runtimePass: runtimePass,
            name: "mask",
            fallback: effect.textureImage(at: maskSlot) != nil || effect.primaryMaskImage != nil)
        let maskImage =
            (useMask
                ? runtimeTextureImage(
                    at: maskSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image)
                : nil)
            ?? preparedMask(effect.primaryMaskImage, extent: extent)
            ?? CIImage(color: .white).cropped(to: extent)
        let maskMetadata = effect.textureResolution(at: maskSlot)

        let timeOffsetSlot = samplerSlot(
            in: runtimePass,
            preferredNames: ["g_texture2", "timeoffset", "phase"],
            fallback: 2)
        let useTimeOffset = runtimeComboEnabled(
            runtimePass: runtimePass,
            name: "timeoffset",
            fallback: effect.textureImage(at: timeOffsetSlot) != nil)
        let timeOffsetImage =
            (useTimeOffset
                ? runtimeTextureImage(
                    at: timeOffsetSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image)
                : nil)
            ?? CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: extent)
        let timeOffsetMetadata = effect.textureResolution(at: timeOffsetSlot)

        let displacement = CGFloat(max(extent.width, extent.height) * pow(primaryStrength, 2) * 2)
        guard
            let distortedImage = waterWavesKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(dx: -displacement, dy: -displacement)
                },
                arguments: [
                    image,
                    maskImage,
                    timeOffsetImage,
                    Float(time),
                    Float(extent.width),
                    Float(extent.height),
                    Float(maskImage.extent.width),
                    Float(maskImage.extent.height),
                    Float(maskMetadata?.uvScale.width ?? 1),
                    Float(maskMetadata?.uvScale.height ?? 1),
                    Float(timeOffsetImage.extent.width),
                    Float(timeOffsetImage.extent.height),
                    Float(timeOffsetMetadata?.uvScale.width ?? 1),
                    Float(timeOffsetMetadata?.uvScale.height ?? 1),
                    Float(primaryDirection.x),
                    Float(primaryDirection.y),
                    Float(primaryScale),
                    Float(primarySpeed),
                    Float(primaryExponent),
                    Float(primaryStrength),
                    Float(secondaryDirection.x),
                    Float(secondaryDirection.y),
                    Float(secondaryScale),
                    Float(secondarySpeed),
                    Float(secondaryExponent),
                    Float(secondaryOffset),
                    hasDualWaves ? Float(1) : Float(0),
                    useTimeOffset ? Float(1) : Float(0),
                ])
        else {
            return image
        }

        return distortedImage.cropped(to: extent)
    }

    private static func applyBlurRuntimePass(
        to image: CIImage,
        originalImage: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let lowerName = runtimePass.shaderName.lowercased()
        let extent = image.extent

        if lowerName.contains("sharpen") {
            let radius = max(
                0.25,
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["radius"],
                    uniformKeys: ["u_radius", "g_radius"],
                    fallback: 1,
                    time: time,
                    settings: settings))
            let strength = clamp(
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["strength"],
                    uniformKeys: ["u_strength", "g_strength"],
                    fallback: 1,
                    time: time,
                    settings: settings), 0, 5)
            let maskSlot = samplerSlot(
                in: runtimePass, preferredNames: ["g_texture1", "opacitymask", "mask"], fallback: 1)
            let useMask =
                runtimeTextureImage(
                    at: maskSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image) != nil
            let invertMask = runtimeComboEnabled(
                runtimePass: runtimePass, name: "invert", fallback: false)
            guard
                let sharpened = filterOutput(
                    named: "CIUnsharpMask",
                    parameters: [
                        kCIInputImageKey: image,
                        kCIInputRadiusKey: max(0.5, radius * 2),
                        kCIInputIntensityKey: strength,
                    ])?.cropped(to: extent)
            else {
                return image
            }

            guard useMask,
                var maskImage = runtimeTextureImage(
                    at: maskSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image)
            else {
                return sharpened
            }

            if invertMask {
                maskImage =
                    filterOutput(named: "CIColorInvert", parameters: [kCIInputImageKey: maskImage])?
                    .cropped(to: extent) ?? maskImage
            }
            return blendWithMask(input: sharpened, background: image, mask: maskImage)?.cropped(
                to: extent) ?? sharpened
        }

        if lowerName.contains("downsample") {
            let downsample = runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["downsample", "scale", "factor"],
                uniformKeys: ["g_downsample", "g_scale"],
                fallback: 4,
                time: time,
                settings: settings)
            let factor = max(1, downsample)
            let downScale = 1.0 / factor
            guard
                let reduced = filterOutput(
                    named: "CILanczosScaleTransform",
                    parameters: [
                        kCIInputImageKey: image,
                        kCIInputScaleKey: downScale,
                        kCIInputAspectRatioKey: 1.0,
                    ])
            else {
                return image
            }
            return resized(reduced, to: extent)
        }

        if lowerName.contains("gaussian") {
            let radius = max(
                0.5,
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["radius", "sigma", "blur", "strength"],
                    uniformKeys: ["g_blur", "g_sigma", "g_radius"],
                    fallback: 6,
                    time: time,
                    settings: settings))
            return filterOutput(
                named: "CIGaussianBlur",
                parameters: [
                    kCIInputImageKey: image,
                    kCIInputRadiusKey: radius,
                ])?.cropped(to: extent) ?? image
        }

        if lowerName.contains("combine") {
            let maskSlot = samplerSlot(
                in: runtimePass, preferredNames: ["g_texture1", "opacitymask", "mask"], fallback: 1)
            let originalSlot = samplerSlot(
                in: runtimePass, preferredNames: ["g_texture2", "albedo", "base", "original"],
                fallback: 2)
            let blendStrength = clamp(
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["strength", "multiply", "alpha"],
                    uniformKeys: ["g_strength", "g_multiply", "g_alpha"],
                    fallback: 1,
                    time: time,
                    settings: settings),
                0,
                1)
            var blurSource = image
            if blendStrength < 0.999 {
                blurSource = multiplyAlpha(blurSource, alpha: blendStrength)
            }

            let originalBase =
                runtimeTextureImage(
                    at: originalSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: originalImage)
                ?? originalImage

            if let maskImage = runtimeTextureImage(
                at: maskSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image),
                let composited = blendWithMask(
                    input: blurSource, background: originalBase, mask: maskImage)
            {
                return composited.cropped(to: extent)
            }

            return blurSource.cropped(to: extent)
        }

        return image
    }

    private static func applyShakeRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        // Follow the canonical shake shader contract:
        // g_Texture0=source, g_Texture1=flow map, g_Texture2=time offset, g_Texture3=opacity mask.
        let flowSlot = 1
        let timeOffsetSlot = 2
        let maskSlot = 3

        // g_Texture1 is the authored shake direction map (flowmask), even when file names contain "mask".

        let flowMap =
            runtimeTextureImage(
                at: flowSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image)
            ?? CIImage(color: CIColor(red: 0.498, green: 0.498, blue: 0.0, alpha: 1.0)).cropped(
                to: extent)

        let timeOffsetImage =
            runtimeTextureImage(
                at: timeOffsetSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image)
            ?? CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: extent)

        // Follow per-pass texture bindings from scene/material exactly.
        // In many projects, slot 2/3 defaults are util/white and should not be treated
        // as authored masks unless explicitly overridden by the pass.
        let timeOffsetReference =
            runtimePass.rawTextureReferences[timeOffsetSlot]?.lowercased() ?? ""
        let maskReference = runtimePass.rawTextureReferences[maskSlot]?.lowercased() ?? ""
        let useTimeOffset =
            !timeOffsetReference.isEmpty
            && !timeOffsetReference.contains("util/white")
        let useMask =
            !maskReference.isEmpty
            && !maskReference.contains("util/white")

        let explicitMaskImage = runtimeTextureImage(
            at: maskSlot,
            effect: effect,
            runtimePass: runtimePass,
            extent: extent,
            sourceImage: image)
        let maskImage =
            (useMask ? explicitMaskImage : nil)
            ?? clearImage(extent: extent)

        let ampRaw = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["amp", "amplitude", "strength"],
            uniformKeys: ["g_amp", "g_strength"],
            fallback: 0.1,
            time: time,
            settings: settings)
        // Keep shake subtle on thin silhouettes (hair/clothes): the shader applies amp^2,
        // so large authored values can quickly become destructive in our CI path.
        let amp = ampRaw  //min(max(ampRaw, 0), 0.5) * 0.35
        let speed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["speed", "frequency"],
            uniformKeys: ["g_speed", "g_frequency"],
            fallback: 1,
            time: time,
            settings: settings)
        let friction = runtimeVector(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["friction"],
            uniformKeys: ["g_friction"],
            fallback: [1, 1],
            time: time,
            settings: settings)
        let bounds = runtimeVector(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["bounds"],
            uniformKeys: ["g_bounds"],
            fallback: [0, 1],
            time: time,
            settings: settings)
        let directionMode = runtimeComboInt(
            runtimePass: runtimePass, name: "direction", fallback: 0)

        let boundsMin = Float(bounds.value(at: 0, fallback: 0))
        let boundsMax = Float(bounds.value(at: 1, fallback: 1))
        let frictionX = Float(max(0.01, friction.value(at: 0, fallback: 1)))
        let frictionY = Float(max(0.01, friction.value(at: 1, fallback: 1)))

        let shakeArguments: [Any] = [
            image,
            flowMap,
            timeOffsetImage,
            maskImage,
            Float(time),
            Float(speed),
            Float(amp),
            frictionX,
            frictionY,
            boundsMin,
            boundsMax,
            Float(directionMode),
            useTimeOffset ? Float(1) : Float(0),
            useMask ? Float(1) : Float(0),
            Float(extent.width),
            Float(extent.height),
        ]

        logRuntimePassOnce(
            runtimePass,
            message: String(
                format:
                    "shake params ampRaw=%.4f amp=%.4f speed=%.3f bounds=[%.3f, %.3f] friction=[%.3f, %.3f] mask=%@",
                ampRaw,
                amp,
                speed,
                Double(boundsMin),
                Double(boundsMax),
                Double(frictionX),
                Double(frictionY),
                useMask ? "on" : "off"))

        guard
            let shaken = shakeRuntimeKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    let expansion = CGFloat(
                        max(
                            1, extent.width * CGFloat(amp * amp), extent.height * CGFloat(amp * amp)
                        ) * 2)
                    return rect.insetBy(dx: -expansion, dy: -expansion)
                },
                arguments: shakeArguments)
        else {
            return image
        }

        return shaken.cropped(to: extent)
    }

    private static func applyPulseRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent

        let speed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["speed"],
            uniformKeys: ["g_pulsespeed", "g_speed"],
            fallback: 3,
            time: time,
            settings: settings)
        let phase = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["phase"],
            uniformKeys: ["g_pulsephase"],
            fallback: 0,
            time: time,
            settings: settings)
        let amount = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["amount"],
            uniformKeys: ["g_pulseamount"],
            fallback: 1,
            time: time,
            settings: settings)
        let power = max(
            0.01,
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["power"],
                uniformKeys: ["g_power"],
                fallback: 1,
                time: time,
                settings: settings))
        let noiseAmount = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["noiseamount"],
            uniformKeys: ["g_noiseamount"],
            fallback: 0,
            time: time,
            settings: settings)
        let noiseSpeed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["noisespeed"],
            uniformKeys: ["g_noisespeed"],
            fallback: 0.5,
            time: time,
            settings: settings)

        let boundsVector = effect.vector(
            ["bounds"], fallback: [0, 1], at: time, settings: settings)
        let boundsMin = boundsVector.value(at: 0, fallback: 0)
        let boundsMax = boundsVector.value(at: 1, fallback: 1)
        let pulseInput = sin(time * speed + phase) * 0.5 + 0.5
        let thresholded = smoothstep(boundsMin, boundsMax, pulseInput)
        let noise = noiseAmount > 0 ? ((sin(time * noiseSpeed * 6) * 0.5 + 0.5) * noiseAmount) : 0
        let pulse = clamp(pow(max(0, thresholded * amount + noise), power), 0, 1)

        let pulseColorEnabled = runtimeComboEnabled(
            runtimePass: runtimePass, name: "pulsecolor", fallback: true)
        let pulseAlphaEnabled = runtimeComboEnabled(
            runtimePass: runtimePass, name: "pulsealpha", fallback: false)
        let maskSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture2", "opacitymask", "mask"], fallback: 2)
        let useMask = runtimeComboEnabled(
            runtimePass: runtimePass, name: "mask",
            fallback: effect.textureImage(at: maskSlot) != nil)
        let maskImage =
            useMask
            ? (runtimeTextureImage(
                at: maskSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image) ?? CIImage(color: .white).cropped(to: extent))
            : CIImage(color: .white).cropped(to: extent)

        var current = image
        let pulseBlendMode = Float(
            runtimeBlendMode(
                effect: effect, runtimePass: runtimePass, time: time, settings: settings))
        if pulseColorEnabled {
            let tintLow = effect.vector(
                ["tintlow"], fallback: [1, 1, 1], at: time, settings: settings)
            let tintHigh = effect.vector(
                ["tinthigh"], fallback: [1, 1, 1], at: time, settings: settings)
            let tint = SIMD3<Double>(
                mix(tintLow.value(at: 0, fallback: 1), tintHigh.value(at: 0, fallback: 1), pulse),
                mix(tintLow.value(at: 1, fallback: 1), tintHigh.value(at: 1, fallback: 1), pulse),
                mix(tintLow.value(at: 2, fallback: 1), tintHigh.value(at: 2, fallback: 1), pulse))
            let tintImage = CIImage(
                color: CIColor(
                    red: CGFloat(clamp(tint.x, 0, 1)),
                    green: CGFloat(clamp(tint.y, 0, 1)),
                    blue: CGFloat(clamp(tint.z, 0, 1)),
                    alpha: CGFloat(pulse))
            )
            .cropped(to: extent)
            if let blended = blendApplyKernel.apply(
                extent: extent,
                arguments: [
                    current,
                    tintImage,
                    maskImage,
                    pulseBlendMode,
                    Float(1),
                    Float(1),
                    Float(0),
                ])?.cropped(to: extent)
            {
                current = blended
            }
        }

        if pulseAlphaEnabled {
            let alphaPulsed = multiplyAlpha(current, alpha: pulse).cropped(to: extent)
            if useMask,
                let masked = blendWithMask(input: alphaPulsed, background: current, mask: maskImage)
            {
                current = masked.cropped(to: extent)
            } else {
                current = alphaPulsed
            }
        }

        logRuntimePassOnce(
            runtimePass,
            message: String(
                format:
                    "pulse params speed=%.3f phase=%.3f amount=%.3f power=%.3f bounds=[%.3f, %.3f] pulse=%.3f blendMode=%d pulseColor=%@ pulseAlpha=%@ mask=%@",
                speed,
                phase,
                amount,
                power,
                boundsMin,
                boundsMax,
                pulse,
                Int(pulseBlendMode),
                pulseColorEnabled ? "on" : "off",
                pulseAlphaEnabled ? "on" : "off",
                useMask ? "on" : "off"))

        return current
    }

    private static func applyVHSRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let noiseAlpha = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["noisealpha", "noise", "grain"],
            uniformKeys: ["g_noisealpha", "g_noise"],
            fallback: 0.08,
            time: time,
            settings: settings)
        let saturation = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["saturation"],
            uniformKeys: ["g_saturation"],
            fallback: 0.85,
            time: time,
            settings: settings)
        let contrast = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["contrast"],
            uniformKeys: ["g_contrast"],
            fallback: 1.08,
            time: time,
            settings: settings)

        let graded =
            filterOutput(
                named: "CIColorControls",
                parameters: [
                    kCIInputImageKey: image,
                    kCIInputSaturationKey: saturation,
                    kCIInputContrastKey: contrast,
                    kCIInputBrightnessKey: -0.01,
                ])?.cropped(to: extent) ?? image

        guard noiseAlpha > 0.001 else { return graded }
        let noise = proceduralNoise(
            extent: extent, translation: CGPoint(x: time * 34, y: time * 21))
        let noiseOverlay = multiplyAlpha(noise, alpha: min(0.25, noiseAlpha))
        return filterOutput(
            named: "CISoftLightBlendMode",
            parameters: [
                kCIInputImageKey: noiseOverlay,
                kCIInputBackgroundImageKey: graded,
            ])?.cropped(to: extent) ?? graded
    }

    // MARK: - Caustics

    private static func applyCausticsRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let scale = min(
            max(
                runtimeDouble(
                    effect: effect, runtimePass: runtimePass,
                    materialKeys: ["scale"], uniformKeys: ["u_scale"],
                    fallback: 1.0, time: time, settings: settings),
                0.1),
            5)
        let speedScale = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["speed"],
            uniformKeys: ["u_speed"],
            fallback: 1,
            time: time,
            settings: settings)
        let timeOffset = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["timeoffset"],
            uniformKeys: ["u_timeoffset"],
            fallback: 0,
            time: time,
            settings: settings)
        let glow = clamp(
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["glow"], uniformKeys: ["u_glow"],
                fallback: 0.4, time: time, settings: settings), 0, 2)
        let color1 = runtimeVector(
            effect: effect, runtimePass: runtimePass,
            materialKeys: ["color1"], uniformKeys: ["u_color1"],
            fallback: [1.0, 0.85, 0.4], time: time, settings: settings)
        let color2 = runtimeVector(
            effect: effect, runtimePass: runtimePass,
            materialKeys: ["color2"], uniformKeys: ["u_color2"],
            fallback: [0.3, 0.6, 1.0], time: time, settings: settings)
        let maskSlot = samplerSlot(
            in: runtimePass,
            preferredNames: ["g_texture1", "mask", "opacity"],
            fallback: 1)
        let useMask = runtimeComboEnabled(
            runtimePass: runtimePass,
            name: "mask",
            fallback: effect.textureImage(at: maskSlot) != nil || effect.primaryMaskImage != nil)
        let maskImage =
            (useMask
                ? runtimeTextureImage(
                    at: maskSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image)
                : nil)
            ?? preparedMask(effect.primaryMaskImage, extent: extent)

        guard glow > 0.005 else { return image }

        let speed = (time * speedScale + timeOffset) * scale
        let noise1 = proceduralNoise(
            extent: extent, translation: CGPoint(x: speed * 17, y: speed * 13))
        let noise2 = proceduralNoise(
            extent: extent, translation: CGPoint(x: -speed * 11, y: speed * 19))

        let pattern1 =
            filterOutput(
                named: "CIColorControls",
                parameters: [
                    kCIInputImageKey: noise1,
                    kCIInputSaturationKey: 0,
                    kCIInputContrastKey: 4.0,
                    kCIInputBrightnessKey: -0.3,
                ])?.cropped(to: extent) ?? noise1
        let pattern2 =
            filterOutput(
                named: "CIColorControls",
                parameters: [
                    kCIInputImageKey: noise2,
                    kCIInputSaturationKey: 0,
                    kCIInputContrastKey: 4.0,
                    kCIInputBrightnessKey: -0.3,
                ])?.cropped(to: extent) ?? noise2

        let intensity = glow * settings.overlayStrength * 0.25
        let c1 = colorized(
            pattern1,
            red: color1.value(at: 0, fallback: 1.0) * intensity,
            green: color1.value(at: 1, fallback: 0.85) * intensity,
            blue: color1.value(at: 2, fallback: 0.4) * intensity)
        let c2 = colorized(
            pattern2,
            red: color2.value(at: 0, fallback: 0.3) * intensity * 0.6,
            green: color2.value(at: 1, fallback: 0.6) * intensity * 0.6,
            blue: color2.value(at: 2, fallback: 1.0) * intensity * 0.6)

        let combined =
            filterOutput(
                named: "CIAdditionCompositing",
                parameters: [
                    kCIInputImageKey: c1,
                    kCIInputBackgroundImageKey: c2,
                ])?.cropped(to: extent) ?? c1

        let screened =
            filterOutput(
                named: "CIScreenBlendMode",
                parameters: [
                    kCIInputImageKey: combined,
                    kCIInputBackgroundImageKey: image,
                ])?.cropped(to: extent) ?? image

        if let maskImage,
            let masked = blendWithMask(input: screened, background: image, mask: maskImage)
        {
            return masked.cropped(to: extent)
        }

        return screened
    }

    // MARK: - Shimmer

    private static func applyShimmerRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let amount = clamp(
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["amount"], uniformKeys: ["u_amount"],
                fallback: 0.5, time: time, settings: settings), 0, 2)
        let scale = max(
            0.01,
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["scale"], uniformKeys: ["u_scale"],
                fallback: 1.0, time: time, settings: settings))
        let timeoffsetScale = max(
            0.01,
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["timeoffsetscale"], uniformKeys: ["u_timeoffsetScale"],
                fallback: 1.0, time: time, settings: settings))

        guard amount > 0.005 else { return image }

        let tx = time * scale * timeoffsetScale * 60
        let ty = time * scale * timeoffsetScale * 37
        let noise = proceduralNoise(
            extent: extent, translation: CGPoint(x: tx, y: ty))

        let sharpNoise =
            filterOutput(
                named: "CIColorControls",
                parameters: [
                    kCIInputImageKey: noise,
                    kCIInputSaturationKey: 0,
                    kCIInputContrastKey: 6.0,
                    kCIInputBrightnessKey: -0.45,
                ])?.cropped(to: extent) ?? noise

        let luminanceMask =
            filterOutput(
                named: "CIColorControls",
                parameters: [
                    kCIInputImageKey: image,
                    kCIInputSaturationKey: 0,
                    kCIInputContrastKey: 1.5,
                    kCIInputBrightnessKey: -0.15,
                ])?.cropped(to: extent) ?? image

        let maskedShimmer =
            filterOutput(
                named: "CIMultiplyCompositing",
                parameters: [
                    kCIInputImageKey: sharpNoise,
                    kCIInputBackgroundImageKey: luminanceMask,
                ])?.cropped(to: extent) ?? sharpNoise

        let intensity = amount * settings.overlayStrength * 0.3
        let scaled = colorized(maskedShimmer, red: intensity, green: intensity, blue: intensity)

        return
            filterOutput(
                named: "CIAdditionCompositing",
                parameters: [
                    kCIInputImageKey: scaled,
                    kCIInputBackgroundImageKey: image,
                ])?.cropped(to: extent) ?? image
    }

    // MARK: - Depth Parallax

    private static func applyDepthParallaxRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let strength = clamp(
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["strength", "amount", "parallaxstrength"],
                uniformKeys: ["u_strength", "u_amount"],
                fallback: 0.05, time: time, settings: settings), 0, 0.3)

        guard strength > 0.001 else { return image }

        let pointer = normalizedPointerPosition()
        let maxDisplace = max(extent.width, extent.height) * strength

        if let depthNSImage = effect.textureImage(at: 1),
            let depthCI = ciImage(from: depthNSImage),
            let displaced = filterOutput(
                named: "CIDisplacementDistortion",
                parameters: [
                    kCIInputImageKey: image,
                    "inputDisplacementImage": resized(depthCI, to: extent),
                    kCIInputScaleKey: maxDisplace * 0.5,
                ])?.cropped(to: extent)
        {
            return displaced
        }

        let dx = pointer.x * maxDisplace
        let dy = pointer.y * maxDisplace
        return image.transformed(by: CGAffineTransform(translationX: dx, y: dy)).cropped(to: extent)
    }

    // MARK: - Local Contrast

    private static func applyLocalContrastRuntimePass(
        to image: CIImage,
        originalImage: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let shaderName = runtimePass.shaderName.lowercased()

        if shaderName.contains("downsample") {
            let small = CGRect(
                origin: .zero,
                size: CGSize(
                    width: max(1, (extent.width / 4).rounded()),
                    height: max(1, (extent.height / 4).rounded())))
            return resized(image, to: small)
        }

        if shaderName.contains("gaussian") {
            return
                filterOutput(
                    named: "CIGaussianBlur",
                    parameters: [
                        kCIInputImageKey: image,
                        kCIInputRadiusKey: 4.0,
                    ])?.cropped(to: extent) ?? image
        }

        // combine pass
        let amount = max(
            0,
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["amount", "strength", "contrast"],
                uniformKeys: ["g_Amount", "g_amount"],
                fallback: 1.0, time: time, settings: settings))
        guard amount > 0.001 else { return originalImage }

        let blurRadius = max(
            1, min(originalImage.extent.width, originalImage.extent.height) * 0.08)
        return
            filterOutput(
                named: "CIUnsharpMask",
                parameters: [
                    kCIInputImageKey: originalImage,
                    kCIInputRadiusKey: blurRadius,
                    kCIInputIntensityKey: amount,
                ])?.cropped(to: originalImage.extent) ?? originalImage
    }

    // MARK: - Tint

    private static func applyTintRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let colorVec = runtimeVector(
            effect: effect, runtimePass: runtimePass,
            materialKeys: ["color", "tint", "tinthigh"],
            uniformKeys: ["u_color", "g_color", "g_Tint"],
            fallback: [1, 1, 1], time: time, settings: settings)
        let opacity = clamp(
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["opacity", "amount", "strength"],
                uniformKeys: ["u_opacity", "g_opacity"],
                fallback: 1.0, time: time, settings: settings), 0, 1)

        let r = colorVec.value(at: 0, fallback: 1)
        let g = colorVec.value(at: 1, fallback: 1)
        let b = colorVec.value(at: 2, fallback: 1)

        if abs(r - 1) < 0.005 && abs(g - 1) < 0.005 && abs(b - 1) < 0.005 { return image }

        let tinted =
            filterOutput(
                named: "CIColorMatrix",
                parameters: [
                    kCIInputImageKey: image,
                    "inputRVector": CIVector(x: r, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: g, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: b, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                    "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                ])?.cropped(to: extent) ?? image

        guard opacity < 0.999 else { return tinted }

        let mask = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: opacity)).cropped(
            to: extent)
        return blendWithMask(input: tinted, background: image, mask: mask)?.cropped(to: extent)
            ?? tinted
    }

    // MARK: - Fluid Simulation

    private static func applyFluidSimulationRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let shaderName = runtimePass.shaderName.lowercased()
        let extent = image.extent

        // Preparatory field passes (curl, vorticity, divergence, clear, pressure,
        // gradientsubtract, advection, normal) are pass-throughs; only combine applies output.
        guard shaderName.contains("combine") else { return image }

        let alpha = clamp(
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["alpha", "opacity", "strength"],
                uniformKeys: ["u_Alpha", "u_alpha"],
                fallback: 0.3, time: time, settings: settings), 0, 1)
        guard alpha > 0.005 else { return image }

        let velAngle = runtimeDouble(
            effect: effect, runtimePass: runtimePass,
            materialKeys: ["velocityangle", "angle"],
            uniformKeys: ["u_ConstantVelocityAngle"],
            fallback: 0.0, time: time, settings: settings)
        let velStrength = max(
            0,
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["velocitystrength", "strength"],
                uniformKeys: ["u_ConstantVelocityStrength"],
                fallback: 1.0, time: time, settings: settings))

        let noiseScale = extent.width * 0.015
        let dx = CGFloat(cos(velAngle) * velStrength * time * 8)
        let dy = CGFloat(sin(velAngle) * velStrength * time * 8)

        let noise = proceduralNoise(
            extent: extent,
            translation: CGPoint(x: dx * noiseScale, y: dy * noiseScale))

        let distorted =
            filterOutput(
                named: "CIDisplacementDistortion",
                parameters: [
                    kCIInputImageKey: image,
                    "inputDisplacementImage": noise,
                    kCIInputScaleKey: noiseScale * alpha * 0.5,
                ])?.cropped(to: extent) ?? image

        let mask = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: alpha)).cropped(
            to: extent)
        return blendWithMask(input: distorted, background: image, mask: mask)?.cropped(to: extent)
            ?? distorted
    }

    // MARK: - Shine (Bloom)

    private static func applyShineRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let radius = max(
            1,
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["radius", "size", "blurradius"],
                uniformKeys: ["u_radius", "g_radius"],
                fallback: 8.0, time: time, settings: settings))
        let strength = clamp(
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["strength", "intensity", "amount"],
                uniformKeys: ["u_strength", "u_intensity"],
                fallback: 0.4, time: time, settings: settings) * settings.overlayStrength, 0, 2)

        guard strength > 0.005 else { return image }

        guard
            let blurred = filterOutput(
                named: "CIGaussianBlur",
                parameters: [
                    kCIInputImageKey: image,
                    kCIInputRadiusKey: radius,
                ])?.cropped(to: extent)
        else { return image }

        let scaled = colorized(
            blurred, red: strength * 0.5, green: strength * 0.5, blue: strength * 0.5)
        return
            filterOutput(
                named: "CIScreenBlendMode",
                parameters: [
                    kCIInputImageKey: scaled,
                    kCIInputBackgroundImageKey: image,
                ])?.cropped(to: extent) ?? image
    }

    // MARK: - Chromatic Aberration

    private static func applyToneMappingRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let alpha = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["opacity", "alpha"],
                uniformKeys: ["u_alpha"],
                fallback: 1,
                time: time,
                settings: settings),
            0,
            1)
        guard alpha > 0.001 else { return image }

        let exposure = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["exposureadjustment", "exposure", "brightness"],
                uniformKeys: ["u_exposureadjustment", "u_exposure"],
                fallback: 1,
                time: time,
                settings: settings),
            0.05,
            4)
        let white = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["whiteadjustment", "whitelevel", "white"],
                uniformKeys: ["u_whiteadjustment"],
                fallback: 2,
                time: time,
                settings: settings),
            0.1,
            16)
        let lumaSaturation = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["lumasaturation", "saturation"],
                uniformKeys: ["u_lumasaturation", "u_saturation"],
                fallback: 1,
                time: time,
                settings: settings),
            0,
            3)
        let gammaIn = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["displayinitgamma", "initgamma"],
                uniformKeys: ["u_displayinitgamma", "u_displaygamma"],
                fallback: 2.2,
                time: time,
                settings: settings),
            1,
            4)
        let gammaOut = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["displaygamma", "gamma"],
                uniformKeys: ["u_displaygamma"],
                fallback: 2.2,
                time: time,
                settings: settings),
            1,
            4)
        let mode = runtimeComboInt(runtimePass: runtimePass, name: "tonemap", fallback: 0)

        let linear =
            filterOutput(
                named: "CIGammaAdjust",
                parameters: [
                    kCIInputImageKey: image,
                    "inputPower": gammaIn,
                ])?.cropped(to: extent) ?? image

        guard
            let mapped = toneMapApplyKernel.apply(
                extent: extent,
                arguments: [
                    linear,
                    Float(exposure),
                    Float(white),
                    Float(lumaSaturation),
                    Float(mode),
                ])
        else {
            return image
        }

        let gammaCorrected =
            filterOutput(
                named: "CIGammaAdjust",
                parameters: [
                    kCIInputImageKey: mapped,
                    "inputPower": 2.2 / gammaOut,
                ])?.cropped(to: extent) ?? mapped

        guard alpha < 0.999 else { return gammaCorrected }
        let mask = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: alpha)).cropped(
            to: extent)
        return blendWithMask(input: gammaCorrected, background: image, mask: mask)?.cropped(
            to: extent)
            ?? gammaCorrected
    }

    private static func applyChromaticAberrationRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let direction = runtimeVector(
            effect: effect, runtimePass: runtimePass,
            materialKeys: ["direction", "offset"],
            uniformKeys: ["u_Direction", "u_direction"],
            fallback: [1, 0], time: time, settings: settings)
        let amount = max(
            0,
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["amount", "strength", "scale"],
                uniformKeys: ["u_amount", "u_scale"],
                fallback: 2.0, time: time, settings: settings))

        guard amount > 0.1 else { return image }

        let dx = CGFloat(direction.value(at: 0, fallback: 1)) * amount
        let dy = CGFloat(direction.value(at: 1, fallback: 0)) * amount

        let rChannel =
            filterOutput(
                named: "CIColorMatrix",
                parameters: [
                    kCIInputImageKey: image.transformed(
                        by: CGAffineTransform(translationX: dx, y: dy)
                    ).cropped(to: extent),
                    "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                ]) ?? image

        let gChannel =
            filterOutput(
                named: "CIColorMatrix",
                parameters: [
                    kCIInputImageKey: image,
                    "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                ]) ?? image

        let bChannel =
            filterOutput(
                named: "CIColorMatrix",
                parameters: [
                    kCIInputImageKey: image.transformed(
                        by: CGAffineTransform(translationX: -dx, y: -dy)
                    ).cropped(to: extent),
                    "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                ]) ?? image

        let rg =
            filterOutput(
                named: "CIAdditionCompositing",
                parameters: [
                    kCIInputImageKey: rChannel,
                    kCIInputBackgroundImageKey: gChannel,
                ])?.cropped(to: extent) ?? gChannel
        return
            filterOutput(
                named: "CIAdditionCompositing",
                parameters: [
                    kCIInputImageKey: bChannel,
                    kCIInputBackgroundImageKey: rg,
                ])?.cropped(to: extent) ?? image
    }

    // MARK: - Audio Bar

    private static func applyAudioBarRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let bands = settings.scriptRuntime?.audioBands ?? Array(repeating: 0.02, count: 16)
        guard !bands.isEmpty else { return image }

        let amount = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["amount", "strength", "opacity"],
                uniformKeys: ["u_amount", "u_BarOpacity", "g_strength"],
                fallback: 0.6,
                time: time,
                settings: settings),
            0,
            1)
        guard amount > 0.001 else { return image }

        let aa = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["aasmoothness", "smooth", "smoothness"],
                uniformKeys: ["u_AASmoothness", "u_smooth"],
                fallback: 1,
                time: time,
                settings: settings),
            0.25,
            4)
        let barWidth = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["width", "barwidth", "scale"],
                uniformKeys: ["u_width", "u_scale"],
                fallback: 0.86,
                time: time,
                settings: settings),
            0.2,
            2.2)
        let glow = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["glow", "intensity"],
                uniformKeys: ["u_glow", "g_intensity"],
                fallback: 0.3,
                time: time,
                settings: settings),
            0,
            2)
        let tint = runtimeVector(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["color", "tint", "color1"],
            uniformKeys: ["u_color1", "g_color1"],
            fallback: [1, 1, 1],
            time: time,
            settings: settings)

        let rotated = floor(time * 30).truncatingRemainder(dividingBy: Double(bands.count))
        let orderedBands = (0..<bands.count).map { index in
            bands[(index + Int(rotated)) % bands.count]
        }
        let barImage = audioBarImage(
            size: extent.size,
            bands: orderedBands,
            color: SIMD3<Float>(
                Float(tint.value(at: 0, fallback: 1)),
                Float(tint.value(at: 1, fallback: 1)),
                Float(tint.value(at: 2, fallback: 1))),
            opacity: Float(amount),
            barWidth: Float(barWidth),
            smoothness: Float(aa),
            glow: Float(glow))

        return filterOutput(
            named: "CIScreenBlendMode",
            parameters: [
                kCIInputImageKey: barImage,
                kCIInputBackgroundImageKey: image,
            ])?.cropped(to: extent) ?? image
    }

    private static func applyWaterRippleRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let textureScale = min(
            max(
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["scale"],
                    uniformKeys: ["g_scale"],
                    fallback: 1,
                    time: time,
                    settings: settings),
                0),
            10)
        let ratio = min(
            max(
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["ratio"],
                    uniformKeys: ["g_ratio"],
                    fallback: 1,
                    time: time,
                    settings: settings),
                0),
            10)
        let animationSpeed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["animationspeed", "speed"],
            uniformKeys: ["g_animationspeed", "g_speed"],
            fallback: 0.15,
            time: time,
            settings: settings)
        let scrollSpeed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["scrollspeed"],
            uniformKeys: ["g_scrollspeed"],
            fallback: 0,
            time: time,
            settings: settings)
        let direction = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["scrolldirection", "direction"],
            uniformKeys: ["g_direction"],
            fallback: 0,
            time: time,
            settings: settings)
        let strength = min(
            max(
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["ripplestrength", "strength"],
                    uniformKeys: ["g_strength"],
                    fallback: 0.02,
                    time: time,
                    settings: settings),
                0),
            1)

        guard
            let resolvedNormal = resolveWaterRippleNormalTexture(
                effect: effect,
                runtimePass: runtimePass)
        else {
            logRuntimePassOnce(
                runtimePass, message: "waterripple missing normal map; skipping pass")
            // If we cannot resolve a normal map from pass bindings, skip this pass
            // instead of rendering procedural noise that diverges from WE's intent.
            return image
        }

        guard let normalBase = ciImage(from: resolvedNormal.image).map({ resized($0, to: extent) }),
            let normalTiled = filterOutput(
                named: "CIAffineTile", parameters: [kCIInputImageKey: normalBase])
        else {
            logRuntimePassOnce(
                runtimePass, message: "waterripple normal map decode failed; skipping pass")
            return image
        }

        let maskSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture1", "mask", "opacity"], fallback: 1)
        let useMask = runtimeComboEnabled(
            runtimePass: runtimePass, name: "mask",
            fallback: effect.textureImage(at: maskSlot) != nil)
        let runtimeMask =
            useMask
            ? runtimeTextureImage(
                at: maskSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image)
            : nil
        let maskImage =
            runtimeMask
            ?? preparedMask(effect.primaryMaskImage, extent: extent)
            ?? CIImage(color: .white).cropped(to: extent)

        let scaleText = String(format: "%.3f", textureScale)
        let ratioText = String(format: "%.3f", ratio)
        let rippleStrengthText = String(format: "%.3f", strength)
        logRuntimePassOnce(
            runtimePass,
            message:
                "waterripple normalSlot=\(resolvedNormal.slot) maskSlot=\(maskSlot) useMask=\(useMask) scale=\(scaleText) ratio=\(ratioText) strength=\(rippleStrengthText)"
        )

        let displacementX = Float(extent.width * pow(strength, 2))
        let displacementY = Float(extent.height * pow(strength, 2))
        let maxDisplacement = CGFloat(max(abs(displacementX), abs(displacementY)))
        let useMaskValue: Float = useMask ? 1 : 0
        guard
            let distorted = waterRippleRuntimeKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(dx: -maxDisplacement * 2, dy: -maxDisplacement * 2)
                },
                arguments: [
                    image,
                    maskImage,
                    normalTiled,
                    Float(time),
                    Float(animationSpeed),
                    Float(scrollSpeed),
                    Float(direction),
                    Float(textureScale),
                    Float(ratio),
                    Float(strength),
                    Float(extent.width),
                    Float(extent.height),
                    useMaskValue,
                ])?.cropped(to: extent)
        else {
            return image
        }

        return distorted
    }

    private static func resolveWaterRippleNormalTexture(
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass
    ) -> (slot: Int, image: NSImage)? {
        // Prefer sampler bindings that explicitly look like normal-map inputs.
        let preferredByName = runtimePass.samplerBindings
            .filter { binding in
                let name = binding.name.lowercased()
                return name.contains("normal") || name.contains("ripple")
                    || name.contains("texture2")
            }
            .map(\.textureIndex)

        // Then prefer raw texture references that include normal/ripple hints.
        let preferredByReference = runtimePass.rawTextureReferences
            .filter { _, reference in
                let lower = reference.lowercased()
                return lower.contains("normal") || lower.contains("ripple")
            }
            .map(\.key)

        let fallbackCandidates = [2, 1, 0]
        var candidates: [Int] = []
        for slot in preferredByName + preferredByReference + fallbackCandidates {
            if !candidates.contains(slot) {
                candidates.append(slot)
            }
        }

        for slot in candidates {
            if let image = effect.textureImage(at: slot) {
                return (slot: slot, image: image)
            }
        }
        return nil
    }

    private static func logRuntimePassOnce(_ runtimePass: SceneShaderRuntimePass, message: String) {
        runtimeLogLock.lock()
        if runtimeLoggedPassKeys.contains(runtimePass.cacheKey) {
            runtimeLogLock.unlock()
            return
        }
        runtimeLoggedPassKeys.insert(runtimePass.cacheKey)
        runtimeLogLock.unlock()
        print("[ScenePlayer][INFO][ShaderRuntime] pass \(runtimePass.shaderName): \(message)")
    }

    private static func samplerSlot(
        in runtimePass: SceneShaderRuntimePass,
        preferredNames: [String],
        fallback: Int
    ) -> Int {
        let normalized = preferredNames.map { $0.lowercased() }
        for binding in runtimePass.samplerBindings {
            let name = binding.name.lowercased()
            if normalized.contains(where: { name.contains($0) }) {
                return binding.textureIndex
            }
        }
        return fallback
    }

    private static func runtimeTextureImage(
        at slot: Int,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        extent: CGRect,
        sourceImage: CIImage
    ) -> CIImage? {
        if let binding = runtimePass.samplerBindings.first(where: { $0.textureIndex == slot }) {
            let bindingName = binding.name.lowercased()
            if slot == 0 || bindingName.contains("g_texture0")
                || bindingName.contains("framebuffer")
            {
                return sourceImage
            }
            if let rawReference = binding.rawReference,
                isRenderTargetReference(rawReference)
            {
                return sourceImage
            }
        } else if slot == 0 {
            // Default slot 0 to current framebuffer/layer content when metadata is incomplete.
            return sourceImage
        }

        if let textureContent = runtimePass.textureContentsByIndex[slot],
            case .image(let image) = textureContent,
            let ciImage = ciImage(from: image)
        {
            return resized(ciImage, to: extent)
        }

        guard let image = effect.textureImage(at: slot),
            let ciImage = ciImage(from: image)
        else {
            return nil
        }
        return resized(ciImage, to: extent)
    }

    private static func runtimeDouble(
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        materialKeys: [String],
        uniformKeys: [String],
        fallback: Double,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> Double {
        if let value = runtimeConstantValue(runtimePass: runtimePass, keys: materialKeys) {
            return value.sampledDouble(at: time, settings: settings) ?? value.doubleValue
                ?? fallback
        }
        if effect.hasValue(materialKeys) {
            return effect.double(materialKeys, fallback: fallback, at: time, settings: settings)
        }
        if let value = runtimeUniformValue(runtimePass: runtimePass, keys: uniformKeys) {
            return value.sampledDouble(at: time, settings: settings) ?? value.doubleValue
                ?? fallback
        }
        let hasPointerScaleUniform = uniformKeys.contains { key in
            normalizedUniformLookupName(key).contains("pointerscale")
        }
        if hasPointerScaleUniform {
            return max(0, settings.cursorParallaxStrength)
        }
        return fallback
    }

    private static func runtimeVector(
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        materialKeys: [String],
        uniformKeys: [String],
        fallback: [Double],
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> [Double] {
        if let value = runtimeConstantValue(runtimePass: runtimePass, keys: materialKeys) {
            return value.sampledVector(at: time, settings: settings) ?? value.vectorValue
                ?? fallback
        }
        if effect.hasValue(materialKeys) {
            return effect.vector(materialKeys, fallback: fallback, at: time, settings: settings)
        }
        if let value = runtimeUniformValue(runtimePass: runtimePass, keys: uniformKeys) {
            return value.sampledVector(at: time, settings: settings) ?? value.vectorValue
                ?? fallback
        }
        let hasPointerVectorUniform = uniformKeys.contains { key in
            let normalized = normalizedUniformLookupName(key)
            return normalized.contains("pointerposition")
                || normalized.contains("parallaxposition")
                || normalized.contains("usernewposition")
        }
        if hasPointerVectorUniform {
            let pointer = normalizedPointerPosition()
            let scale = max(0, settings.cursorParallaxStrength)
            return [Double(pointer.x * scale), Double(pointer.y * scale)]
        }
        return fallback
    }

    private static func runtimeConstantValue(
        runtimePass: SceneShaderRuntimePass,
        keys: [String]
    ) -> SceneJSONValue? {
        for key in keys {
            let normalized = key.lowercased()
            if let direct = runtimePass.constants[normalized] {
                return direct
            }
            if let partial = runtimePass.constants.first(where: { $0.key.contains(normalized) })?
                .value
            {
                return partial
            }
        }
        return nil
    }

    private static func runtimeBlendMode(
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> Int {
        if effect.hasValue(["blendmode"]) {
            return Int(
                effect.double(["blendmode"], fallback: 0, at: time, settings: settings).rounded())
        }
        if let combo = runtimePass.combos["blendmode"] {
            return Int((combo.doubleValue ?? 0).rounded())
        }
        if let uniform = runtimeUniformValue(runtimePass: runtimePass, keys: ["g_blendmode"]) {
            return Int((uniform.doubleValue ?? 0).rounded())
        }
        if runtimePass.shaderName.lowercased().contains("pulse") {
            // Pulse shaders default BLENDMODE to 9 in authoring metadata.
            return 9
        }
        return 2
    }

    private static func runtimeComboEnabled(
        runtimePass: SceneShaderRuntimePass,
        name: String,
        fallback: Bool
    ) -> Bool {
        guard let comboValue = runtimePass.combos[name.lowercased()] else {
            return fallback
        }
        if let boolValue = comboValue.boolValue {
            return boolValue
        }
        if let doubleValue = comboValue.doubleValue {
            return doubleValue > 0.5
        }
        return fallback
    }

    private static func runtimeComboInt(
        runtimePass: SceneShaderRuntimePass,
        name: String,
        fallback: Int
    ) -> Int {
        guard let comboValue = runtimePass.combos[name.lowercased()] else {
            return fallback
        }
        if let doubleValue = comboValue.doubleValue {
            return Int(doubleValue.rounded())
        }
        if let boolValue = comboValue.boolValue {
            return boolValue ? 1 : 0
        }
        return fallback
    }

    private static func runtimeUniformValue(
        runtimePass: SceneShaderRuntimePass,
        keys: [String]
    ) -> SceneJSONValue? {
        let normalizedKeys = Set(keys.map { normalizedUniformLookupName($0) })
        return runtimePass.uniformBindings.entries.first(where: { entry in
            normalizedKeys.contains(normalizedUniformLookupName(entry.layout.name))
        })?.value
    }

    private static func normalizedUniformLookupName(_ value: String) -> String {
        value
            .lowercased()
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) || $0 == "_" }
            .map(String.init)
            .joined()
    }

    private static func smoothstep(_ edge0: Double, _ edge1: Double, _ value: Double) -> Double {
        if abs(edge1 - edge0) < 0.0001 {
            return value >= edge1 ? 1 : 0
        }
        let t = clamp((value - edge0) / (edge1 - edge0), 0, 1)
        return t * t * (3 - 2 * t)
    }

    private static func mix(_ a: Double, _ b: Double, _ t: Double) -> Double {
        a + (b - a) * t
    }

    private static func isWaterRipplePass(
        _ runtimePass: SceneShaderRuntimePass,
        effect: SceneEffectInstance
    ) -> Bool {
        let shaderName = runtimePass.shaderName.lowercased()
        let effectSource = effect.source.lowercased()
        if shaderName.contains("waterwaves") || effectSource.contains("waterwaves") {
            return false
        }
        if shaderName.contains("waves") && !shaderName.contains("ripple") {
            return false
        }
        if shaderName.contains("ripple") {
            return true
        }
        if runtimePass.samplerBindings.contains(where: { $0.name.lowercased().contains("texture2") }
        ) {
            return true
        }
        return effect.textureImage(at: 2) != nil
    }

    private static func isWaterWavesPass(
        _ runtimePass: SceneShaderRuntimePass,
        effect: SceneEffectInstance
    ) -> Bool {
        let shaderName = runtimePass.shaderName.lowercased()
        let effectSource = effect.source.lowercased()
        return shaderName.contains("waterwaves") || effectSource.contains("waterwaves")
    }

    private static func applyGenericImageRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let binding =
            runtimePass.samplerBindings.first { $0.textureIndex == 0 }
            ?? runtimePass.samplerBindings.first
        let slot = binding?.textureIndex ?? 0

        let sampled: CIImage
        let bindingName = binding?.name.lowercased() ?? ""
        if slot == 0 || bindingName.contains("g_texture0") || bindingName.contains("framebuffer") {
            sampled = image
        } else if let rawReference = binding?.rawReference, isRenderTargetReference(rawReference) {
            sampled = image
        } else if let sampledImage = effect.textureImage(at: slot),
            let sampledCIImage = ciImage(from: sampledImage)
        {
            sampled = resized(sampledCIImage, to: extent)
        } else {
            sampled = image
        }

        let alpha = clamp(
            effect.double(
                ["alphamultiply", "alpha", "opacity"], fallback: 1, at: time, settings: settings),
            0,
            1)
        if alpha < 0.999 {
            return multiplyAlpha(sampled, alpha: alpha).cropped(to: extent)
        }
        return sampled.cropped(to: extent)
    }

    private static func isRenderTargetReference(_ reference: String) -> Bool {
        let lower = reference.lowercased()
        return lower.contains("_rt_") || lower.contains("framebuffer")
    }

    private static func logShaderRuntimeDiagnostics(
        for effect: SceneEffectInstance,
        pass: SceneShaderRuntimePass? = nil
    ) {
        let passes = pass.map { [$0] } ?? effect.shaderPasses
        let diagnostics =
            passes
            .flatMap(\.diagnostics)
            .sorted()
        guard !diagnostics.isEmpty else { return }
        print(
            "[ScenePlayer][INFO][ShaderRuntime] skipped \(effect.source): \(diagnostics.joined(separator: "; "))"
        )
    }

    private static let waterWarpKernel: CIKernel = {
        let source = """
            kernel vec4 waterWarp(sampler image, sampler normalMap, float strength) {
                vec2 d = destCoord();
                vec4 normal = sample(normalMap, samplerTransform(normalMap, d));
                vec2 offset = (normal.rg * 2.0 - 1.0) * strength;
                return sample(image, samplerTransform(image, d + offset));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile water warp kernel")
        }
        return kernel
    }()

    private static let blendApplyKernel: CIColorKernel = {
        let source = """
            kernel vec4 blendApply(
                __sample baseImage,
                __sample blendImage,
                __sample opacityMask,
                float blendMode,
                float multiply,
                float alphaMultiply,
                float writeAlpha
            ) {
                vec4 base = baseImage;
                vec4 blend = blendImage;
                float maskValue = clamp(opacityMask.r, 0.0, 1.0);
                float factor = clamp(blend.a * max(multiply, 0.0) * maskValue, 0.0, 1.0);

                vec3 blendedRGB;
                if (abs(blendMode - 6.0) < 0.5 || abs(blendMode - 9.0) < 0.5 || abs(blendMode - 11.0) < 0.5) {
                    vec3 screen = 1.0 - (1.0 - base.rgb) * (1.0 - blend.rgb);
                    blendedRGB = mix(base.rgb, screen, factor);
                } else if (abs(blendMode - 21.0) < 0.5 || abs(blendMode - 31.0) < 0.5) {
                    blendedRGB = clamp(base.rgb + blend.rgb * factor, 0.0, 1.0);
                } else if (abs(blendMode - 28.0) < 0.5) {
                    vec3 mult = base.rgb * blend.rgb;
                    blendedRGB = mix(base.rgb, mult, factor);
                } else {
                    blendedRGB = mix(base.rgb, blend.rgb, factor);
                }

                float outAlpha = base.a;
                if (writeAlpha > 0.5) {
                    outAlpha = clamp(blend.a * alphaMultiply, 0.0, 1.0);
                }
                return vec4(blendedRGB, outAlpha);
            }
            """
        guard let kernel = CIColorKernel(source: source) else {
            fatalError("Failed to compile blend apply kernel")
        }
        return kernel
    }()

    private static let toneMapApplyKernel: CIColorKernel = {
        let source = """
            kernel vec4 toneMapApply(
                __sample inputPixel,
                float exposure,
                float whitePoint,
                float saturation,
                float mode
            ) {
                vec3 color = max(inputPixel.rgb * max(exposure, 0.001), vec3(0.0));
                float safeWhite = max(whitePoint, 0.001);
                vec3 mapped = color;

                if (abs(mode - 1.0) < 0.5) {
                    mapped = 1.0 - exp(-color / safeWhite);
                } else if (abs(mode - 2.0) < 0.5) {
                    mapped = log(1.0 + color) / log(1.0 + safeWhite);
                } else if (abs(mode - 5.0) < 0.5) {
                    mapped = exp(-1.0 / (2.72 * color + 0.15));
                } else if (abs(mode - 6.0) < 0.5) {
                    vec3 x = max(color - 0.004, vec3(0.0));
                    mapped = (x * (6.2 * x + 0.5)) / max(safeWhite * x * (6.2 * x + 1.7) + 0.06, vec3(0.06));
                } else {
                    mapped = (color * (1.0 + color / (safeWhite * safeWhite))) / (1.0 + color);
                }

                float luma = dot(mapped, vec3(0.2126, 0.7152, 0.0722));
                mapped = mix(vec3(luma), mapped, clamp(saturation, 0.0, 3.0));
                return vec4(clamp(mapped, 0.0, 1.0), inputPixel.a);
            }
            """
        guard let kernel = CIColorKernel(source: source) else {
            fatalError("Failed to compile tone map kernel")
        }
        return kernel
    }()

    private static let dualWaterRippleKernel: CIKernel = {
        let source = """
            kernel vec4 dualWaterRippleWarp(sampler image, sampler normalMapPrimary, sampler normalMapSecondary, float strength) {
                vec2 d = destCoord();
                vec4 base = sample(image, samplerTransform(image, d));
                vec3 n1 = sample(normalMapPrimary, samplerTransform(normalMapPrimary, d)).xyz * 2.0 - 1.0;
                vec3 n2 = sample(normalMapSecondary, samplerTransform(normalMapSecondary, d)).xyz * 2.0 - 1.0;
                vec3 normal = normalize(vec3(n1.xy + n2.xy, max(n1.z, 0.001)));
                vec2 offset = normal.xy * strength;
                vec4 warped = sample(image, samplerTransform(image, d + offset));
                float keepBase = 1.0 - step(0.001, warped.a);
                return mix(warped, base, keepBase * base.a);
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile dual water ripple kernel")
        }
        return kernel
    }()

    private static let maskedDualWaterRippleKernel: CIKernel = {
        let source = """
            kernel vec4 maskedDualWaterRippleWarp(
                sampler image,
                sampler maskImage,
                sampler normalMapPrimary,
                sampler normalMapSecondary,
                float strengthX,
                float strengthY
            ) {
                vec2 d = destCoord();
                vec4 base = sample(image, samplerTransform(image, d));
                vec4 maskSample = sample(maskImage, samplerTransform(maskImage, d));
                float mask = maskSample.r;
                vec3 n1 = sample(normalMapPrimary, samplerTransform(normalMapPrimary, d)).xyz * 2.0 - 1.0;
                vec3 n2 = sample(normalMapSecondary, samplerTransform(normalMapSecondary, d)).xyz * 2.0 - 1.0;
                vec3 normal = normalize(vec3(n1.xy + n2.xy, max(n1.z, 0.001)));
                vec2 offset = vec2(normal.x * strengthX, normal.y * strengthY) * mask;
                vec4 warped = sample(image, samplerTransform(image, d + offset));
                float keepBase = 1.0 - step(0.001, warped.a);
                return mix(warped, base, keepBase * base.a);
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile masked dual water ripple kernel")
        }
        return kernel
    }()

    private static let waterRippleRuntimeKernel: CIKernel = {
        let source = """
            kernel vec4 waterRippleRuntime(
                sampler image,
                sampler maskImage,
                sampler normalMap,
                float time,
                float animationSpeed,
                float scrollSpeed,
                float direction,
                float scale,
                float ratio,
                float strength,
                float width,
                float height,
                float useMask
            ) {
                vec2 d = destCoord();
                vec2 size = vec2(max(width, 1.0), max(height, 1.0));
                vec2 uv = d / size;

                float mask = 1.0;
                if (useMask > 0.5) {
                    mask = sample(maskImage, samplerTransform(maskImage, d)).r;
                }

                float anim = time * animationSpeed * animationSpeed;
                float scrollAmount = scrollSpeed * scrollSpeed * time;
                vec2 scroll = vec2(-sin(direction), cos(direction)) * scrollAmount;

                vec2 coords1 = (uv + anim + scroll) * scale;
                vec2 coords2 = (uv * 1.333 - anim + scroll) * scale;

                float rippleTextureAdjustment = width / max(height, 1.0);
                coords1.x *= rippleTextureAdjustment;
                coords2.x *= rippleTextureAdjustment;
                coords1.y *= ratio;
                coords2.y *= ratio;

                vec2 p1 = vec2(coords1.x * width, coords1.y * height);
                vec2 p2 = vec2(coords2.x * width, coords2.y * height);

                vec3 n1 = sample(normalMap, samplerTransform(normalMap, p1)).xyz * 2.0 - 1.0;
                vec3 n2 = sample(normalMap, samplerTransform(normalMap, p2)).xyz * 2.0 - 1.0;
                vec3 normal = normalize(vec3(n1.xy + n2.xy, max(n1.z, 0.001)));

                vec2 texCoord = d + normal.xy * strength * strength * vec2(width, height) * mask;
                return sample(image, samplerTransform(image, texCoord));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile water ripple runtime kernel")
        }
        return kernel
    }()

    private static let foliageWarpKernel: CIKernel = {
        let source = """
            kernel vec4 foliageWarp(sampler image, sampler noiseImage, float time, float amountX, float amountY, float speed, float phase, float power) {
                vec2 d = destCoord();
                vec3 noise = sample(noiseImage, samplerTransform(noiseImage, d)).rgb;
                float phaseValue = (noise.g * 6.2831853 + noise.r * 10.0 + noise.b * 5.0) * phase;

                vec4 sines = phaseValue + speed * time * vec4(1.0, -0.16161616, 0.0083333, -0.00019841);
                vec4 csines = 0.4 + phaseValue + speed * time * vec4(-0.5, 0.041666666, -0.0013888889, 0.000024801587);
                sines = sin(sines);
                csines = sin(csines);

                float safePower = max(power, 0.01);
                sines = pow(abs(sines), vec4(safePower)) * sign(sines);
                csines = pow(abs(csines), vec4(safePower)) * sign(csines);

                float waveX = dot(sines, vec4(0.25));
                float waveY = dot(csines, vec4(0.25));
                vec2 offset = vec2(waveX * amountX, waveY * amountY);
                return sample(image, samplerTransform(image, d + offset));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile foliage warp kernel")
        }
        return kernel
    }()

    // MARK: - Flow-map (waterflow) kernel
    // Implements the cycle-blend flow map technique from waterflow.frag:
    //   Two interleaved UV cycles (offset 0.5 apart) are blended using
    //   a triangle wave so that the displacement loops seamlessly.
    private static let waterFlowKernel: CIKernel = {
        let source = """
            kernel vec4 waterFlowWarp(
                sampler image,
                sampler flowMap,
                sampler phaseMap,
                float time,
                float speed,
                float strength,
                float phaseScale,
                float imageWidth,
                float imageHeight
            ) {
                vec2 d = destCoord();
                vec2 uv = vec2(d.x / max(imageWidth, 1.0), d.y / max(imageHeight, 1.0));

                // Sample flow map (rg encode direction, centered at 0.498)
                vec4 flowSample = sample(flowMap, samplerTransform(flowMap, d));
                vec2 flowMask = (flowSample.rg - vec2(0.498, 0.498)) * 2.0;
                float flowAmount = length(flowMask);

                // Phase offset texture (sampled at scaled UVs)
                vec2 phaseCoord = vec2(uv.x * phaseScale * imageWidth, uv.y * phaseScale * imageHeight);
                float flowPhase = sample(phaseMap, samplerTransform(phaseMap, phaseCoord)).r;

                // Four cycle fractions: two pairs offset by 0.25 and 0.5
                float t = time * speed;
                float c0 = fract(t);
                float c1 = fract(t + 0.5);
                float c2 = fract(t + 0.25);
                float c3 = fract(t + 0.75);

                // Triangle-wave blend weights
                float blend  = 2.0 * abs(c0 - 0.5);
                float blend2 = 2.0 * abs(c2 - 0.5);

                // UV offsets (centered cycles)
                vec2 off0 = flowMask * (c0 - 0.5) * strength * 0.1;
                vec2 off1 = flowMask * (c1 - 0.5) * strength * 0.1;
                vec2 off2 = flowMask * (c2 - 0.5) * strength * 0.1;
                vec2 off3 = flowMask * (c3 - 0.5) * strength * 0.1;

                // Pixel-space offsets
                vec2 s0 = vec2(off0.x * imageWidth, off0.y * imageHeight);
                vec2 s1 = vec2(off1.x * imageWidth, off1.y * imageHeight);
                vec2 s2 = vec2(off2.x * imageWidth, off2.y * imageHeight);
                vec2 s3 = vec2(off3.x * imageWidth, off3.y * imageHeight);

                // Sample image at four offset positions
                vec4 col0 = sample(image, samplerTransform(image, d + s0));
                vec4 col1 = sample(image, samplerTransform(image, d + s1));
                vec4 col2 = sample(image, samplerTransform(image, d + s2));
                vec4 col3 = sample(image, samplerTransform(image, d + s3));

                // Blend pair A and pair B
                vec4 flowAlbedo  = mix(col0, col1, blend);
                vec4 flowAlbedo2 = mix(col2, col3, blend2);

                // Cross-fade the two pairs using phase texture
                float t2 = smoothstep(0.2, 0.8, flowPhase);
                vec4 flowResult = mix(flowAlbedo, flowAlbedo2, t2);

                // Base sample for zero-flow areas
                vec4 albedo = sample(image, samplerTransform(image, d));

                return mix(albedo, flowResult, clamp(flowAmount, 0.0, 1.0));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile waterflow warp kernel")
        }
        return kernel
    }()

    private static let irisWarpKernel: CIKernel = {
        let source = """
            kernel vec4 irisWarp(sampler image, float offsetX, float offsetY) {
                vec2 d = destCoord();
                return sample(image, samplerTransform(image, d + vec2(offsetX, offsetY)));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile iris warp kernel")
        }
        return kernel
    }()

    private static let irisMaskedWarpKernel: CIKernel = {
        let source = """
            kernel vec4 irisMaskedWarp(sampler image, sampler maskImage, float offsetX, float offsetY) {
                vec2 d = destCoord();
                float mask = sample(maskImage, samplerTransform(maskImage, d)).r;
                vec2 shifted = d + vec2(offsetX, offsetY) * mask;
                return sample(image, samplerTransform(image, shifted));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile iris masked warp kernel")
        }
        return kernel
    }()

    private static let waveWarpKernel: CIKernel = {
        let source = """
            kernel vec4 waveWarp(
                sampler image,
                float time,
                float direction,
                float wavelength,
                float speed,
                float strength,
                float exponent,
                float directionSecondary,
                float wavelengthSecondary,
                float speedSecondary,
                float strengthSecondary,
                float exponentSecondary,
                float phaseSecondary
            ) {
                vec2 d = destCoord();

                vec2 dirPrimary = vec2(cos(direction), -sin(direction));
                vec2 perpPrimary = vec2(-dirPrimary.y, dirPrimary.x);
                float phasePrimary = dot(d, dirPrimary) / max(wavelength, 1.0) + time * speed;
                float wavePrimary = sin(phasePrimary);
                wavePrimary = sign(wavePrimary) * pow(abs(wavePrimary), max(exponent, 0.01));
                vec2 offset = perpPrimary * wavePrimary * strength;

                if (abs(strengthSecondary) > 0.0001) {
                    vec2 dirSecondary = vec2(cos(directionSecondary), -sin(directionSecondary));
                    vec2 perpSecondary = vec2(-dirSecondary.y, dirSecondary.x);
                    float phaseValueSecondary = dot(d, dirSecondary) / max(wavelengthSecondary, 1.0)
                        + time * speedSecondary + phaseSecondary;
                    float waveSecondary = sin(phaseValueSecondary);
                    waveSecondary = sign(waveSecondary) * pow(abs(waveSecondary), max(exponentSecondary, 0.01));
                    offset += perpSecondary * waveSecondary * strengthSecondary;
                }

                return sample(image, samplerTransform(image, d + offset));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile wave warp kernel")
        }
        return kernel
    }()

    private static let waterWavesKernel: CIKernel = {
        let source = """
            kernel vec4 waterWavesWarp(
                sampler image,
                sampler maskImage,
                sampler timeOffsetImage,
                float time,
                float width,
                float height,
                float maskWidth,
                float maskHeight,
                float maskScaleX,
                float maskScaleY,
                float timeOffsetWidth,
                float timeOffsetHeight,
                float timeOffsetScaleX,
                float timeOffsetScaleY,
                float directionX,
                float directionY,
                float scale,
                float speed,
                float exponent,
                float strength,
                float direction2X,
                float direction2Y,
                float scale2,
                float speed2,
                float exponent2,
                float offset2,
                float dualWaves,
                float useTimeOffset
            ) {
                vec2 d = destCoord();
                vec2 size = vec2(max(width, 1.0), max(height, 1.0));
                vec2 uv = d / size;
                vec2 maskSize = vec2(max(maskWidth, 1.0), max(maskHeight, 1.0));
                vec2 timeOffsetSize = vec2(max(timeOffsetWidth, 1.0), max(timeOffsetHeight, 1.0));
                vec2 maskCoord = uv * maskSize * vec2(maskScaleX, maskScaleY);
                vec2 timeOffsetCoord = uv * timeOffsetSize * vec2(timeOffsetScaleX, timeOffsetScaleY);
                vec4 maskSample = sample(maskImage, samplerTransform(maskImage, maskCoord));
                float mask = maskSample.r;

                float distance1 = time * speed + dot(uv, vec2(directionX, directionY)) * scale;

                float phaseOffset = 0.0;
                if (useTimeOffset > 0.5) {
                    phaseOffset = sample(timeOffsetImage, samplerTransform(timeOffsetImage, timeOffsetCoord)).r * 6.28318530718;
                    distance1 += phaseOffset;
                }

                float value1 = sin(distance1);
                float sign1 = sign(value1);
                value1 = pow(abs(value1), max(exponent, 0.01));

                float wave = value1 * sign1;
                if (dualWaves > 0.5) {
                    float distance2 = (time + offset2) * speed2 + dot(uv, vec2(direction2X, direction2Y)) * scale2;
                    if (useTimeOffset > 0.5) {
                        distance2 += phaseOffset;
                    }
                    float value2 = sin(distance2);
                    float sign2 = sign(value2);
                    value2 = pow(abs(value2), max(exponent2, 0.01));
                    wave *= value2 * sign2;
                }

                vec2 offsetDirection = vec2(directionY, -directionX);
                vec2 displaced = uv + offsetDirection * wave * (strength * strength) * mask;
                vec2 clampedUV = clamp(displaced, vec2(0.001, 0.001), vec2(0.999, 0.999));
                return sample(image, samplerTransform(image, clampedUV * size));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile water waves kernel")
        }
        return kernel
    }()

    private static let shakeRuntimeKernel: CIKernel = {
        let source = """
            kernel vec4 shakeRuntimeWarp(
                sampler image,
                sampler flowMap,
                sampler timeOffsetImage,
                sampler maskImage,
                float time,
                float speed,
                float amp,
                float frictionX,
                float frictionY,
                float boundsMin,
                float boundsMax,
                float directionMode,
                float useTimeOffset,
                float useMask,
                float width,
                float height
            ) {
                vec2 d = destCoord();
                vec2 size = vec2(max(width, 1.0), max(height, 1.0));

                float phase = 0.0;
                if (useTimeOffset > 0.5) {
                    phase = sample(timeOffsetImage, samplerTransform(timeOffsetImage, d)).r * 6.28318530718;
                }

                vec2 flowColors = sample(flowMap, samplerTransform(flowMap, d)).rg;
                // Flow masks are authored in WE's texture color space; convert from linear
                // sampling back to gamma-ish space so neutral 0.498 stays neutral.
                flowColors = pow(clamp(flowColors, vec2(0.0), vec2(1.0)), vec2(0.45454545));
                // Core Image and WE use different screen-space Y orientation for sampling.
                // Flip only Y so authored direction maps (e.g. Blink) move in the same
                // perceptual direction as Wallpaper Engine.
                vec2 flowMask = vec2(flowColors.x - 0.498, 0.498 - flowColors.y) * 2.0;

                float t = speed * time + phase;
                float shaped = sin(fract(t / 6.28318530718) * 6.28318530718);
                shaped = shaped * 0.498 + 0.5;
                float base = step(0.0, cos(t));
                shaped = mix(1.0 - pow(max(0.0, 1.0 - shaped), max(frictionX, 0.01)), pow(clamp(shaped, 0.0, 1.0), max(frictionY, 0.01)), base);

                float boundsInv = 1.0 / max(0.0001, boundsMax - boundsMin);
                float offset = clamp((shaped - boundsMin) * boundsInv, 0.0, 1.0);

                if (directionMode < 0.5) {
                    offset = offset * 2.0 - 1.0;
                } else if (directionMode > 1.5) {
                    offset = offset - 1.0;
                }

                vec2 pixelOffset = offset * amp * amp * flowMask * size;
                vec2 warpedCoord = d + pixelOffset;
                vec4 warped = sample(image, samplerTransform(image, warpedCoord));

                if (useMask > 0.5) {
                    float mask = sample(maskImage, samplerTransform(maskImage, warpedCoord)).r;
                    vec4 original = sample(image, samplerTransform(image, d));
                    return mix(original, warped, clamp(mask, 0.0, 1.0));
                }

                return warped;
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile shake runtime kernel")
        }
        return kernel
    }()

    private static let thresholdKernel: CIColorKernel = {
        let source = """
            kernel vec4 thresholdKernel(__sample image, __sample noiseImage, float threshold, float noiseAmount, float noiseSmoothness) {
                float luminance = dot(image.rgb, vec3(0.11, 0.59, 0.3));
                float visible = step(threshold, luminance) * image.a;
                float noiseAlpha = mix(1.0, smoothstep(0.5 - noiseSmoothness, 0.5 + noiseSmoothness, noiseImage.r), clamp(noiseAmount, 0.0, 1.0));
                float alpha = visible * noiseAlpha;
                return vec4(alpha, alpha, alpha, alpha);
            }
            """
        guard let kernel = CIColorKernel(source: source) else {
            fatalError("Failed to compile threshold kernel")
        }
        return kernel
    }()

    private static let godRaysCast30Kernel: CIKernel = {
        let source = """
            kernel vec4 godRaysCast30(sampler image, float rayLength, float intensity, vec3 rayColor, float centerX, float centerY, float directionAngle, float radial, float width, float height) {
                vec2 d = destCoord();
                vec2 size = vec2(max(width, 1.0), max(height, 1.0));
                vec2 uv = d / size;

                vec2 direction;
                if (radial > 0.5) {
                    direction = vec2(centerX, centerY) - uv;
                } else {
                    float a = directionAngle;
                    direction = vec2(sin(a), cos(a)) * 0.5;
                }

                float dist = max(length(direction), 0.0001);
                direction /= dist;
                dist *= rayLength;

                vec2 sampleUV = uv + direction * dist;
                vec2 stepUV = direction * dist / 29.0;
                vec4 acc = vec4(0.0);

                for (int i = 0; i < 30; ++i) {
                    vec2 sampleCoord = sampleUV * size;
                    vec4 s = sample(image, samplerTransform(image, sampleCoord));
                    float w = float(i) / 29.0;
                    acc += s * w;
                    sampleUV -= stepUV;
                }

                vec3 rgb = acc.rgb * rayColor * (intensity * 0.1);
                float a = clamp(acc.a * (intensity * 0.1), 0.0, 1.0);
                return vec4(rgb, a);
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile god rays cast30 kernel")
        }
        return kernel
    }()

    private static let godRaysCast50Kernel: CIKernel = {
        let source = """
            kernel vec4 godRaysCast50(sampler image, float rayLength, float intensity, vec3 rayColor, float centerX, float centerY, float directionAngle, float radial, float width, float height) {
                vec2 d = destCoord();
                vec2 size = vec2(max(width, 1.0), max(height, 1.0));
                vec2 uv = d / size;

                vec2 direction;
                if (radial > 0.5) {
                    direction = vec2(centerX, centerY) - uv;
                } else {
                    float a = directionAngle;
                    direction = vec2(sin(a), cos(a)) * 0.5;
                }

                float dist = max(length(direction), 0.0001);
                direction /= dist;
                dist *= rayLength;

                vec2 sampleUV = uv + direction * dist;
                vec2 stepUV = direction * dist / 49.0;
                vec4 acc = vec4(0.0);

                for (int i = 0; i < 50; ++i) {
                    vec2 sampleCoord = sampleUV * size;
                    vec4 s = sample(image, samplerTransform(image, sampleCoord));
                    float w = float(i) / 49.0;
                    acc += s * w;
                    sampleUV -= stepUV;
                }

                float sampleIntensity = 0.1 * (30.0 / 50.0);
                vec3 rgb = acc.rgb * rayColor * (intensity * sampleIntensity);
                float a = clamp(acc.a * (intensity * sampleIntensity), 0.0, 1.0);
                return vec4(rgb, a);
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile god rays cast50 kernel")
        }
        return kernel
    }()

    private static let godRaysCombineAddKernel: CIColorKernel = {
        let source = """
            kernel vec4 godRaysCombineAdd(__sample rays, __sample baseImage) {
                float opacity = clamp(rays.a, 0.0, 1.0);
                vec3 added = min(baseImage.rgb + rays.rgb, vec3(1.0));
                vec3 mixed = mix(baseImage.rgb, added, opacity);
                float outAlpha = clamp(baseImage.a + rays.a, 0.0, 1.0);
                return vec4(mixed, outAlpha);
            }
            """
        guard let kernel = CIColorKernel(source: source) else {
            fatalError("Failed to compile god rays combine kernel")
        }
        return kernel
    }()

    private static let xrayMaskKernel: CIKernel = {
        let source = """
            kernel vec4 xrayMask(sampler revealAlpha, sampler blendShape, float multiply) {
                vec2 d = destCoord();
                float reveal = sample(revealAlpha, samplerTransform(revealAlpha, d)).a;
                vec4 shape = sample(blendShape, samplerTransform(blendShape, d));
                float blend = max(shape.r, shape.a);
                float alpha = clamp(reveal * blend * multiply, 0.0, 1.0);
                return vec4(alpha, alpha, alpha, alpha);
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile xray mask kernel")
        }
        return kernel
    }()

    static func render(
        image: NSImage,
        baseMaskImage: NSImage?,
        effects: [SceneEffectInstance],
        copyBackground: Bool,
        sceneBackgroundColor: Color,
        targetSize: CGSize,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> NSImage {
        let rendered = renderCIImage(
            image: image,
            baseMaskImage: baseMaskImage,
            effects: effects,
            copyBackground: copyBackground,
            sceneBackgroundColor: sceneBackgroundColor,
            targetSize: targetSize,
            time: time,
            settings: settings)
        return nsImage(from: rendered, size: targetSize) ?? image
    }

    private static func applyBlend(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        guard let blendImage = effect.textureImage(at: 1),
            let blendCIImage = ciImage(from: blendImage)
        else {
            return image
        }

        var source = resized(blendCIImage, to: extent)
        let alpha = clamp(
            effect.double(
                ["alphamultiply", "alpha", "opacity"], fallback: 1, at: time, settings: settings)
                * effect.double(["multiply"], fallback: 1, at: time, settings: settings),
            0,
            1)
        if alpha < 0.999 {
            source = multiplyAlpha(source, alpha: alpha)
        }

        if let mask = preparedMask(effect.primaryMaskImage, extent: extent),
            let masked = blendWithMask(input: source, background: image, mask: mask)
        {
            return masked.cropped(to: extent)
        }

        let blendMode = Int(
            effect.double(["blendmode"], fallback: 0, at: time, settings: settings).rounded())
        let filterName: String
        switch blendMode {
        case 6, 11:
            filterName = "CIScreenBlendMode"
        case 21, 31:
            filterName = "CIAdditionCompositing"
        case 28:
            filterName = "CIMultiplyBlendMode"
        default:
            filterName = "CISourceOverCompositing"
        }

        return filterOutput(
            named: filterName,
            parameters: [
                kCIInputImageKey: source,
                kCIInputBackgroundImageKey: image,
            ])?.cropped(to: extent) ?? image
    }

    // MARK: - Flow map (waterflow) effect
    // Implements the WallpaperEngine waterflow.frag/vert technique:
    //   g_Texture0 = source image, g_Texture1 = flow map, g_Texture2 = phase offset
    private static func applyWaterFlow(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let speed = effect.double(["speed"], fallback: 1.0, at: time, settings: settings)
        let strength = effect.double(["strength"], fallback: 1.0, at: time, settings: settings)
        let phaseScale = effect.double(["phasescale"], fallback: 2.0, at: time, settings: settings)

        // g_Texture1 = flow map (rg encodes direction)
        guard let flowMapImage = effect.textureImage(at: 1) else {
            return image
        }
        let flowMapCIImage =
            ciImage(from: flowMapImage).flatMap { resized($0, to: extent) }
            ?? CIImage(color: CIColor(red: 0.498, green: 0.498, blue: 0, alpha: 1)).cropped(
                to: extent)

        // g_Texture2 = phase offset map (optional — falls back to a uniform 0.5)
        let phaseMapCIImage: CIImage
        if let phaseImage = effect.textureImage(at: 2), let ci = ciImage(from: phaseImage) {
            phaseMapCIImage = resized(ci, to: extent)
        } else {
            phaseMapCIImage = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
                .cropped(to: extent)
        }

        let maxDisplace = Float(max(extent.width, extent.height) * strength * 0.1)
        guard
            let warped = waterFlowKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(dx: -CGFloat(maxDisplace) * 2, dy: -CGFloat(maxDisplace) * 2)
                },
                arguments: [
                    image,
                    flowMapCIImage,
                    phaseMapCIImage,
                    Float(time),
                    Float(speed),
                    Float(strength),
                    Float(phaseScale),
                    Float(extent.width),
                    Float(extent.height),
                ])?.cropped(to: extent)
        else {
            return image
        }

        // The flow mask image is NOT a layer mask; no blendWithMask here.
        return warped
    }

    private static func applyWater(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let lowerSource = effect.source.lowercased()
        if lowerSource.contains("waterwaves") {
            return applyWaterWaves(to: image, effect: effect, time: time, settings: settings)
        }
        if lowerSource.contains("waterripple") || effect.textureImage(at: 2) != nil {
            return applyWaterRipple(to: image, effect: effect, time: time, settings: settings)
        }
        return applyProceduralWater(
            to: image,
            effect: effect,
            time: time,
            settings: settings)
    }

    private static func applyWaterRipple(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let textureScale = max(
            0.01, effect.double(["scale"], fallback: 1, at: time, settings: settings))
        let ratio = max(0.01, effect.double(["ratio"], fallback: 1, at: time, settings: settings))
        let animationSpeed = effect.double(
            ["animationspeed", "speed"], fallback: 0.15, at: time, settings: settings)
        let scrollSpeed = effect.double(["scrollspeed"], fallback: 0, at: time, settings: settings)
        let direction = effect.double(
            ["scrolldirection", "direction"], fallback: 0, at: time, settings: settings)
        let strength = effect.double(
            ["ripplestrength", "strength"], fallback: 0.02, at: time, settings: settings)
        let aspect = max(0.01, extent.width / max(extent.height, 1))
        let animationOffset = time * pow(animationSpeed, 2)
        let scrollOffset = CGPoint(
            x: -sin(direction) * pow(scrollSpeed, 2) * time,
            y: cos(direction) * pow(scrollSpeed, 2) * time)
        let primaryTranslation = CGPoint(
            x: (animationOffset + scrollOffset.x) * extent.width,
            y: (animationOffset + scrollOffset.y) * extent.height)
        let secondaryTranslation = CGPoint(
            x: (-animationOffset + scrollOffset.x) * extent.width,
            y: (-animationOffset + scrollOffset.y) * extent.height)
        let primaryScale = CGSize(width: textureScale * aspect, height: textureScale * ratio)
        let secondaryScale = CGSize(
            width: primaryScale.width * 1.333, height: primaryScale.height * 1.333)

        guard
            let normalMapPrimary = tiledTexture(
                effect.textureImage(at: 2),
                extent: extent,
                scale: primaryScale,
                translation: primaryTranslation),
            let normalMapSecondary = tiledTexture(
                effect.textureImage(at: 2),
                extent: extent,
                scale: secondaryScale,
                translation: secondaryTranslation)
        else {
            return applyProceduralWater(
                to: image,
                effect: effect,
                time: time,
                settings: settings)
        }

        let maskImage =
            preparedMask(effect.textureImage(at: 1), extent: extent)
            ?? preparedMask(effect.primaryMaskImage, extent: extent)
            ?? CIImage(color: .white).cropped(to: extent)
        let displacementX = Float(extent.width * pow(strength, 2))
        let displacementY = Float(extent.height * pow(strength, 2))
        guard
            let distorted = maskedDualWaterRippleKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(
                        dx: -CGFloat(abs(displacementX) * 2), dy: -CGFloat(abs(displacementY) * 2))
                },
                arguments: [
                    image, maskImage, normalMapPrimary, normalMapSecondary, displacementX,
                    displacementY,
                ])?.cropped(to: extent)
        else {
            return image
        }

        return distorted
    }

    private static func applyWaterWaves(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let primaryDirection = shaderDirectionVector(
            angle: effect.double(["direction"], fallback: 0, at: time, settings: settings))
        let primaryScale = min(
            max(effect.double(["scale"], fallback: 200, at: time, settings: settings) / 10, 0.1),
            1000)
        let primarySpeed = effect.double(["speed"], fallback: 5, at: time, settings: settings)
        let primaryExponent = effect.double(["exponent"], fallback: 1, at: time, settings: settings)
        let primaryStrengthRaw = effect.double(
            ["strength"], fallback: 0.1, at: time, settings: settings)
        // Wallpaper Engine exposes strength in [0.01, 1]; clamp out-of-range workshop values.
        let primaryStrength = min(max(primaryStrengthRaw, 0), 1)

        let hasDualWaves = effect.hasValue([
            "direction2", "speed2", "scale2", "exponent2", "offset2",
        ])
        let secondaryDirection = shaderDirectionVector(
            angle: effect.double(["direction2"], fallback: 0, at: time, settings: settings))
        let secondaryScale = min(
            max(effect.double(["scale2"], fallback: 66, at: time, settings: settings) / 10, 0.1),
            1000)
        let secondarySpeed = effect.double(["speed2"], fallback: 3, at: time, settings: settings)
        let secondaryExponent = effect.double(
            ["exponent2"], fallback: primaryExponent, at: time, settings: settings)
        let secondaryOffset = effect.double(["offset2"], fallback: 0, at: time, settings: settings)
        let maskImage =
            effect.textureImage(at: 1).flatMap { ciImage(from: $0) }
            ?? preparedMask(effect.primaryMaskImage, extent: extent)
            ?? clearImage(extent: extent)
        let hasWaterwavesMask = effect.textureImage(at: 1) != nil || effect.primaryMaskImage != nil
        let maskMetadata = effect.textureResolution(at: 1)
        let timeOffsetImage =
            effect.textureImage(at: 2).flatMap { ciImage(from: $0) }
            ?? CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: extent)
        let timeOffsetMetadata = effect.textureResolution(at: 2)
        let timeValue = Float(time)
        let extentWidthValue = Float(extent.width)
        let extentHeightValue = Float(extent.height)
        let maskWidthValue = Float(maskImage.extent.width)
        let maskHeightValue = Float(maskImage.extent.height)
        let maskScaleXValue = Float(maskMetadata?.uvScale.width ?? 1)
        let maskScaleYValue = Float(maskMetadata?.uvScale.height ?? 1)
        let timeOffsetWidthValue = Float(timeOffsetImage.extent.width)
        let timeOffsetHeightValue = Float(timeOffsetImage.extent.height)
        let timeOffsetScaleXValue = Float(timeOffsetMetadata?.uvScale.width ?? 1)
        let timeOffsetScaleYValue = Float(timeOffsetMetadata?.uvScale.height ?? 1)
        let primaryDirectionXValue = Float(primaryDirection.x)
        let primaryDirectionYValue = Float(primaryDirection.y)
        let primaryScaleValue = Float(primaryScale)
        let primarySpeedValue = Float(primarySpeed)
        let primaryExponentValue = Float(primaryExponent)
        let primaryStrengthValue = Float(primaryStrength)
        let secondaryDirectionXValue = Float(secondaryDirection.x)
        let secondaryDirectionYValue = Float(secondaryDirection.y)
        let secondaryScaleValue = Float(secondaryScale)
        let secondarySpeedValue = Float(secondarySpeed)
        let secondaryExponentValue = Float(secondaryExponent)
        let secondaryOffsetValue = Float(secondaryOffset)
        let dualWavesValue = hasDualWaves ? Float(1) : Float(0)
        let useTimeOffsetValue = effect.textureImage(at: 2) != nil ? Float(1) : Float(0)
        let displacement = CGFloat(max(extent.width, extent.height) * pow(primaryStrength, 2) * 2)
        let waterWavesArguments: [Any] = [
            image,
            maskImage,
            timeOffsetImage,
            timeValue,
            extentWidthValue,
            extentHeightValue,
            maskWidthValue,
            maskHeightValue,
            maskScaleXValue,
            maskScaleYValue,
            timeOffsetWidthValue,
            timeOffsetHeightValue,
            timeOffsetScaleXValue,
            timeOffsetScaleYValue,
            primaryDirectionXValue,
            primaryDirectionYValue,
            primaryScaleValue,
            primarySpeedValue,
            primaryExponentValue,
            primaryStrengthValue,
            secondaryDirectionXValue,
            secondaryDirectionYValue,
            secondaryScaleValue,
            secondarySpeedValue,
            secondaryExponentValue,
            secondaryOffsetValue,
            dualWavesValue,
            useTimeOffsetValue,
        ]

        guard
            let distortedImage = waterWavesKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    return rect.insetBy(dx: -displacement, dy: -displacement)
                },
                arguments: waterWavesArguments)
        else {
            return image
        }

        if !hasWaterwavesMask {
            return image
        }

        return distortedImage.cropped(to: extent)
    }

    private static func applyProceduralWater(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let extentLength = max(extent.width, extent.height)
        let primaryScale = max(
            1, effect.double(["scale"], fallback: 12, at: time, settings: settings))
        let primaryDirection = effect.double(
            ["direction", "scrolldirection"], fallback: 0, at: time, settings: settings)
        let primarySpeed = effect.double(
            ["speed", "animationspeed"], fallback: 1.2, at: time, settings: settings)
        let primaryStrength = effect.double(
            ["strength", "ripplestrength"], fallback: 0.12, at: time, settings: settings)
        let primaryExponent = effect.double(["exponent"], fallback: 1, at: time, settings: settings)
        let wavelength = Float(max(8, extentLength / primaryScale))
        let amplitude = Float(extentLength * primaryStrength * 0.028)

        let dualWave =
            effect.double(
                ["dualwaves", "dualwave", "secondwave"], fallback: 0, at: time, settings: settings)
            > 0.5
        let secondaryDirection = effect.double(
            ["direction2", "directionsecondary"], fallback: primaryDirection + (.pi / 2), at: time,
            settings: settings)
        let secondaryScale = max(
            1,
            effect.double(
                ["scale2", "scalesecondary"], fallback: primaryScale * 0.7, at: time,
                settings: settings))
        let secondarySpeed = effect.double(
            ["speed2", "speedsecondary"], fallback: primarySpeed * 0.85, at: time,
            settings: settings)
        let secondaryStrengthValue =
            dualWave
            ? effect.double(
                ["strength2", "strengthsecondary"], fallback: primaryStrength * 0.55, at: time,
                settings: settings)
            : 0
        let secondaryAmplitude = Float(extentLength * secondaryStrengthValue * 0.022)
        let secondaryExponent = effect.double(
            ["exponent2", "exponentsecondary"], fallback: primaryExponent, at: time,
            settings: settings)
        let secondaryPhase = effect.double(
            ["offset2", "offset", "timingoffset"], fallback: .pi / 2, at: time, settings: settings)

        guard
            let distorted = waveWarpKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    let expansion = CGFloat(max(abs(amplitude), abs(secondaryAmplitude)) * 2.5)
                    return rect.insetBy(dx: -expansion, dy: -expansion)
                },
                arguments: [
                    image,
                    Float(time),
                    Float(primaryDirection),
                    wavelength,
                    Float(primarySpeed),
                    amplitude,
                    Float(primaryExponent),
                    Float(secondaryDirection),
                    Float(max(8, extentLength / secondaryScale)),
                    Float(secondarySpeed),
                    secondaryAmplitude,
                    Float(secondaryExponent),
                    Float(secondaryPhase),
                ])?.cropped(to: extent)
        else {
            return image
        }

        if let mask = preparedMask(effect.primaryMaskImage, extent: extent) {
            return blendWithMask(input: distorted, background: image, mask: mask) ?? distorted
        }
        return distorted
    }

    private static func applyFoliage(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let strength = effect.double(
            ["strength", "amount"], fallback: 0.4, at: time, settings: settings)
        let noiseScale = effect.double(
            ["scale", "noisescale"], fallback: 0.05, at: time, settings: settings)
        let ratio = effect.double(["ratio"], fallback: 0.3, at: time, settings: settings)
        let speed = effect.double(
            ["speeduv", "speed"], fallback: 5, at: time, settings: settings)
        let effectiveSpeed = speed * 3
        let phase = effect.double(["phase"], fallback: 0.5, at: time, settings: settings)
        let power = effect.double(["power"], fallback: 1, at: time, settings: settings)
        let direction = effect.double(
            ["scrolldirection", "direction"], fallback: 0, at: time, settings: settings)

        // Match WE shader intent (strength^2 driven).
        let baseAmount = max(extent.width, extent.height) * strength * strength * 0.005
        let amount = baseAmount
        let amountX = Float(cos(direction) * amount)
        let amountY = Float(sin(direction) * amount * ratio)
        let noiseImage: CIImage
        if let authoredNoise = effect.textureImage(at: 2) {
            let baseScale = max(0.005, abs(noiseScale))
            let noiseAspect = max(0.01, ratio)
            let noiseTranslation = CGPoint(
                x: time * effectiveSpeed * 16, y: time * effectiveSpeed * 9)
            // Convert texture-pixel scale to screen-UV scale so small authored noise textures
            // do not become overly high-frequency on large output frames.
            let noiseSize = authoredNoise.size
            let normalizedScale = CGSize(
                width: baseScale * max(0.0001, noiseSize.width / max(extent.width, 1)),
                height: baseScale * noiseAspect
                    * max(0.0001, noiseSize.height / max(extent.height, 1))
            )
            noiseImage =
                tiledTexture(
                    authoredNoise,
                    extent: extent,
                    scale: normalizedScale,
                    translation: noiseTranslation
                ) ?? proceduralNoise(extent: extent, translation: noiseTranslation)
        } else {
            let baseScale = max(0.005, abs(noiseScale))
            let noiseAspect = max(0.01, ratio)
            let noiseTranslation = CGPoint(
                x: time * effectiveSpeed * 16, y: time * effectiveSpeed * 9)
            let procedural = smoothedProceduralNoise(extent: extent)
            noiseImage =
                tiledTexture(
                    procedural,
                    extent: extent,
                    scale: CGSize(width: baseScale, height: baseScale * noiseAspect),
                    translation: noiseTranslation
                ) ?? procedural
        }

        guard
            let warped = foliageWarpKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(dx: -abs(CGFloat(amountX)) * 2, dy: -abs(CGFloat(amountY)) * 2)
                },
                arguments: [
                    image,
                    noiseImage,
                    Float(time),
                    amountX,
                    amountY,
                    Float(effectiveSpeed),
                    Float(phase),
                    Float(power),
                ])?.cropped(to: extent)
        else {
            return image
        }

        let foliageMask =
            preparedMask(effect.textureImage(at: 1), extent: extent)
            ?? preparedMask(effect.primaryMaskImage, extent: extent)

        if let mask = foliageMask {
            logEffectOnce(
                effect,
                message: String(
                    format:
                        "foliage params strength=%.3f speed=%.3f scale=%.4f ratio=%.3f dir=%.3f amount=(%.4f, %.4f) maxPx=%.3f mask=on",
                    strength,
                    speed,
                    noiseScale,
                    ratio,
                    direction,
                    Double(amountX),
                    Double(amountY),
                    Double(max(abs(amountX), abs(amountY)))))
            return blendWithMask(input: warped, background: image, mask: mask) ?? warped
        }

        logEffectOnce(
            effect,
            message: String(
                format:
                    "foliage params strength=%.3f speed=%.3f scale=%.4f ratio=%.3f dir=%.3f amount=(%.4f, %.4f) maxPx=%.3f mask=off",
                strength,
                speed,
                noiseScale,
                ratio,
                direction,
                Double(amountX),
                Double(amountY),
                Double(max(abs(amountX), abs(amountY)))))
        return warped
    }

    private static func logEffectOnce(_ effect: SceneEffectInstance, message: String) {
        runtimeLogLock.lock()
        if runtimeLoggedPassKeys.contains(effect.cacheKey) {
            runtimeLogLock.unlock()
            return
        }
        runtimeLoggedPassKeys.insert(effect.cacheKey)
        runtimeLogLock.unlock()
        print("[ScenePlayer][INFO][ShaderRuntime] effect \(effect.source): \(message)")
    }

    // MARK: - Iris (automatic eye movement) effect
    // Matches the math in iris.vert exactly:
    //   Uses floor(time*speed) to pick two random look-targets per saccade
    //   and smoothly blends between them based on frac(time*speed) ^ roughness.
    //   An additional sin/cos wobble scaled by noiseAmount is added on top.
    private static func applyIris(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent

        let speed = effect.double(["speed"], fallback: 1.0, at: time, settings: settings)
        let rough = max(0.01, effect.double(["rough"], fallback: 0.2, at: time, settings: settings))
        let noiseAmount = effect.double(
            ["noiseamount"], fallback: 0.5, at: time, settings: settings)
        let phase = effect.double(["phase"], fallback: 0.0, at: time, settings: settings)
        let scalePt = effect.vector(["scale"], fallback: [1, 1], at: time, settings: settings)
        let scaleX = scalePt.value(at: 0, fallback: 1.0)
        let scaleY = scalePt.value(at: 1, fallback: scaleX)

        // --- Replicate iris.vert saccade math ---
        let t = time * speed + phase
        let lowDt = floor(t)
        let fracT = t - lowDt

        // Saccade end-points  (matching the vec4/vec2 sin calls in iris.vert)
        let m2x = sin(1.9 * lowDt)
        let m2y = sin(1.9 * (lowDt + 1))
        let m4_0 = sin(2.5 * lowDt + 1)
        let m4_1 = sin(2.5 * lowDt + 2)
        let m4_2 = sin(2.5 * (lowDt + 1) + 1)
        let m4_3 = sin(2.5 * (lowDt + 1) + 2)

        let moveStartX = m2x + m4_0
        let moveStartY = m2x + m4_1
        let moveEndX = m2y + m4_2
        let moveEndY = m2y + m4_3

        // Smooth interpolation: smoothstep(1 - rough, 1, cos(frac*pi) * -0.5 + 0.5)
        let cosVal = cos(fracT * .pi) * -0.5 + 0.5
        let lo = max(0, 1.0 - rough)
        let blend = max(0, min(1, (cosVal - lo) / max(1e-6, 1.0 - lo)))
        let blend3 = blend * blend * (3 - 2 * blend)  // smoothstep

        var daX = moveStartX + (moveEndX - moveStartX) * blend3
        var daY = moveStartY + (moveEndY - moveStartY) * blend3

        // Additional sin/cos wobble
        daX += sin(t) * noiseAmount
        daY += cos(t) * noiseAmount

        // Scale and convert to pixel-space offset  (g_Scale * 0.001 in iris.vert)
        let offsetX = Float(daX * scaleX * 0.001 * Double(extent.width))
        let offsetY = Float(daY * scaleY * 0.001 * Double(extent.height))

        let maxOff = CGFloat(max(abs(offsetX), abs(offsetY))) * 2
        let maskImage =
            preparedMask(effect.textureImage(at: 1), extent: extent)
            ?? preparedMask(effect.primaryMaskImage, extent: extent)

        if let maskImage,
            let maskedWarp = irisMaskedWarpKernel.apply(
                extent: extent,
                roiCallback: { _, rect in rect.insetBy(dx: -maxOff, dy: -maxOff) },
                arguments: [image, maskImage, offsetX, offsetY])?.cropped(to: extent)
        {
            return maskedWarp
        }

        guard
            let warped = irisWarpKernel.apply(
                extent: extent,
                roiCallback: { _, rect in rect.insetBy(dx: -maxOff, dy: -maxOff) },
                arguments: [image, offsetX, offsetY])?.cropped(to: extent)
        else {
            return image
        }

        return warped
    }

    private static func applyRefraction(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let scale = effect.vector(["scale"], fallback: [1, 1], at: time, settings: settings)
        let strength = effect.double(["strength"], fallback: 0.08, at: time, settings: settings)
        let textureScale = CGSize(
            width: max(0.01, scale.value(at: 0, fallback: 1)),
            height: max(0.01, scale.value(at: 1, fallback: scale.value(at: 0, fallback: 1))))

        guard
            let normalMap = tiledTexture(
                effect.textureImage(at: 1),
                extent: extent,
                scale: textureScale,
                translation: .zero)
        else {
            return image
        }

        let signedStrength = Float(strength >= 0 ? 1 : -1)
        let extentLength = Double(max(extent.width, extent.height))
        let strengthMagnitude = pow(abs(strength), 2) * 0.9
        let displacement = Float(extentLength * strengthMagnitude) * signedStrength
        guard
            let distorted = waterWarpKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(
                        dx: -CGFloat(abs(displacement) * 2), dy: -CGFloat(abs(displacement) * 2))
                },
                arguments: [image, normalMap, displacement])?.cropped(to: extent)
        else {
            return image
        }

        if let mask = preparedMask(effect.primaryMaskImage, extent: extent) {
            return blendWithMask(input: distorted, background: image, mask: mask) ?? distorted
        }
        return distorted
    }

    private static func applyXRay(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        guard let sourceImage = effect.textureImage(at: 1),
            let sourceCIImage = ciImage(from: sourceImage)
        else {
            return image
        }

        let size = clamp(
            effect.double(["size", "pointerscale"], fallback: 0.2, at: time, settings: settings), 0,
            1)
        guard size > 0.001 else { return image }

        let pointer = normalizedPointerPosition(referenceFrame: activePointerReferenceFrame())
        let center = CGPoint(
            x: extent.minX + ((pointer.x + 1) * 0.5 * extent.width),
            y: extent.minY + ((pointer.y + 1) * 0.5 * extent.height))
        let radius = max(10, max(extent.width, extent.height) * size * 0.5)
        let edgeSoftness = clamp(
            effect.double(
                ["softness", "edge", "smooth"], fallback: 0.18, at: time, settings: settings),
            0.04,
            0.45)
        let multiply = max(
            0,
            effect.double(
                ["multiply", "strength", "opacity"], fallback: 1, at: time, settings: settings))
        let source = resized(sourceCIImage, to: extent)
        let revealAlpha = alphaMaskImage(from: source)
        let blendShape = xrayBlendShape(
            extent: extent,
            center: center,
            radius: radius,
            edgeSoftness: edgeSoftness,
            blendImage: effect.textureImage(at: 2))
        guard
            var mask = xrayMaskKernel.apply(
                extent: extent,
                roiCallback: { _, rect in rect },
                arguments: [revealAlpha, blendShape, Float(multiply)])?.cropped(to: extent)
        else {
            return image
        }

        if let opacityMask = preparedMask(effect.primaryMaskImage, extent: extent),
            let combinedMask = filterOutput(
                named: "CIMultiplyCompositing",
                parameters: [
                    kCIInputImageKey: mask,
                    kCIInputBackgroundImageKey: opacityMask,
                ])
        {
            mask = combinedMask.cropped(to: extent)
        }

        return blendWithMask(input: source, background: image, mask: mask)?.cropped(to: extent)
            ?? image
    }

    private static func applyGodRays(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let halfExtent = CGRect(
            x: 0,
            y: 0,
            width: max(1, floor(extent.width * 0.5)),
            height: max(1, floor(extent.height * 0.5)))
        let halfSource = resized(image, to: halfExtent)

        let maskImage = preparedMask(effect.primaryMaskImage, extent: halfExtent)
        let noiseScale = max(
            0.01,
            effect.double(["noisescale"], fallback: 3, at: time, settings: settings))
        let noiseSpeed = effect.double(
            ["noisespeed"], fallback: 0.15, at: time, settings: settings)

        let authoredNoise = preparedMask(effect.textureImage(at: 2), extent: halfExtent)
        let noise =
            (authoredNoise != nil
                ? tiledTexture(
                    authoredNoise!,
                    extent: halfExtent,
                    scale: CGSize(width: noiseScale, height: noiseScale),
                    translation: CGPoint(x: time * noiseSpeed * 180, y: time * noiseSpeed * 120))
                : nil)
            ?? smoothedProceduralNoise(extent: halfExtent)

        let threshold = Float(
            effect.double(
                ["raythreshold", "threshold"], fallback: 0.5, at: time, settings: settings))
        let noiseAmount = Float(
            effect.double(["noiseamount"], fallback: 0, at: time, settings: settings))
        let noiseSmoothness = Float(
            effect.double(["noisesmoothness"], fallback: 0.2, at: time, settings: settings))

        guard
            var rays = thresholdKernel.apply(
                extent: halfExtent,
                arguments: [halfSource, noise, threshold, noiseAmount, noiseSmoothness])
        else {
            return image
        }

        if let mask = maskImage,
            let maskedRays = blendWithMask(
                input: rays, background: clearImage(extent: halfExtent), mask: mask)
        {
            rays = maskedRays
        }

        let rayLength = effect.double(
            ["raylength", "length"], fallback: 0.5, at: time, settings: settings)
        let intensity = Float(
            effect.double(
                ["rayintensity", "intensity", "strength"], fallback: 1, at: time, settings: settings
            ))
        let color = effect.vector(["color"], fallback: [1, 1, 1], at: time, settings: settings)
        let centerVector = effect.vector(
            ["center", "origin"], fallback: [0.5, 0.5], at: time, settings: settings)
        let centerX = Float(centerVector.value(at: 0, fallback: 0.5))
        let centerY = Float(1 - centerVector.value(at: 1, fallback: 0.5))
        let directionAngle = Float(
            effect.double(["direction", "angle"], fallback: .pi, at: time, settings: settings))
        let isRadial = effect.hasValue(["center", "origin"]) ? 1.0 as Float : 0.0 as Float
        let highQuality =
            effect.double(["quality", "samples"], fallback: 0, at: time, settings: settings) >= 1

        let castKernel = highQuality ? godRaysCast50Kernel : godRaysCast30Kernel
        guard
            let casted = castKernel.apply(
                extent: halfExtent,
                roiCallback: { _, rect in
                    rect.insetBy(dx: -halfExtent.width, dy: -halfExtent.height)
                },
                arguments: [
                    rays,
                    Float(clamp(rayLength, 0.01, 1.0)),
                    intensity,
                    CIVector(
                        x: color.value(at: 0, fallback: 1),
                        y: color.value(at: 1, fallback: 1),
                        z: color.value(at: 2, fallback: 1)),
                    centerX,
                    centerY,
                    directionAngle,
                    isRadial,
                    Float(halfExtent.width),
                    Float(halfExtent.height),
                ])?.cropped(to: halfExtent)
        else {
            return image
        }
        rays = casted

        let blurScale = effect.vector(
            ["blurscale"], fallback: [1, 1], at: time, settings: settings)
        let blurRadius = max(
            0.5, 2.5 * max(blurScale.value(at: 0, fallback: 1), blurScale.value(at: 1, fallback: 1))
        )
        rays =
            filterOutput(
                named: "CIGaussianBlur",
                parameters: [
                    kCIInputImageKey: rays,
                    kCIInputRadiusKey: blurRadius,
                ])?.cropped(to: halfExtent) ?? rays

        let upscaledRays = resized(rays, to: extent)
        return godRaysCombineAddKernel.apply(extent: extent, arguments: [upscaledRays, image])
            ?? image
    }

    private static func radialXRayMask(
        extent: CGRect,
        center: CGPoint,
        radius: CGFloat,
        edgeSoftness: Double
    ) -> CIImage {
        let clampedSoftness = clamp(edgeSoftness, 0.04, 0.45)
        let innerRatio = CGFloat(1 - clampedSoftness)
        guard
            let gradient = filterOutput(
                named: "CIRadialGradient",
                parameters: [
                    "inputCenter": CIVector(cgPoint: center),
                    "inputRadius0": max(0, radius * innerRatio),
                    "inputRadius1": radius,
                    "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 1),
                    "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
                ])?.cropped(to: extent)
        else {
            return clearImage(extent: extent)
        }
        return gradient
    }

    private static func xrayBlendShape(
        extent: CGRect,
        center: CGPoint,
        radius: CGFloat,
        edgeSoftness: Double,
        blendImage: NSImage?
    ) -> CIImage {
        guard let blendImage, let blendCIImage = ciImage(from: blendImage) else {
            return radialXRayMask(
                extent: extent,
                center: center,
                radius: radius,
                edgeSoftness: edgeSoftness)
        }

        let targetRect = CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2)
        let sx = targetRect.width / max(blendCIImage.extent.width, 1)
        let sy = targetRect.height / max(blendCIImage.extent.height, 1)
        return
            blendCIImage
            .transformed(
                by: CGAffineTransform(
                    translationX: -blendCIImage.extent.minX, y: -blendCIImage.extent.minY)
            )
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .transformed(by: CGAffineTransform(translationX: targetRect.minX, y: targetRect.minY))
            .cropped(to: extent)
    }

    private static func colorized(_ image: CIImage, red: Double, green: Double, blue: Double)
        -> CIImage
    {
        filterOutput(
            named: "CIColorMatrix",
            parameters: [
                kCIInputImageKey: image,
                "inputRVector": CIVector(x: red, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: green, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: blue, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ]) ?? image
    }

    private static func multiplyAlpha(_ image: CIImage, alpha: Double) -> CIImage {
        filterOutput(
            named: "CIColorMatrix",
            parameters: [
                kCIInputImageKey: image,
                "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha),
            ]) ?? image
    }

    private static func alphaMaskImage(from image: CIImage) -> CIImage {
        filterOutput(
            named: "CIColorMatrix",
            parameters: [
                kCIInputImageKey: image,
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])?.cropped(to: image.extent) ?? image
    }

    private static func preparedMask(_ image: NSImage?, extent: CGRect) -> CIImage? {
        guard let image, let ciImage = ciImage(from: image) else { return nil }
        return resized(ciImage, to: extent)
    }

    private static func shaderDirectionVector(angle: Double) -> CGPoint {
        CGPoint(x: -sin(angle), y: cos(angle))
    }

    private static func tiledTexture(
        _ image: NSImage?,
        extent: CGRect,
        scale: CGSize,
        translation: CGPoint
    ) -> CIImage? {
        guard let image, let ciImage = ciImage(from: image) else { return nil }
        let scaled = ciImage.transformed(
            by: CGAffineTransform(
                scaleX: 1 / max(scale.width, 0.01), y: 1 / max(scale.height, 0.01))
        )
        .transformed(by: CGAffineTransform(translationX: translation.x, y: translation.y))
        return filterOutput(named: "CIAffineTile", parameters: [kCIInputImageKey: scaled])?.cropped(
            to: extent)
    }

    private static func tiledTexture(
        _ image: CIImage,
        extent: CGRect,
        scale: CGSize,
        translation: CGPoint
    ) -> CIImage? {
        let scaled = image.transformed(
            by: CGAffineTransform(
                scaleX: 1 / max(scale.width, 0.01), y: 1 / max(scale.height, 0.01))
        )
        .transformed(by: CGAffineTransform(translationX: translation.x, y: translation.y))
        return filterOutput(named: "CIAffineTile", parameters: [kCIInputImageKey: scaled])?.cropped(
            to: extent)
    }

    private static func smoothedProceduralNoise(extent: CGRect) -> CIImage {
        let noise =
            filterOutput(named: "CIRandomGenerator", parameters: [:]) ?? clearImage(extent: extent)
        let blurRadius = max(4.0, min(extent.width, extent.height) * 0.015)
        return
            (filterOutput(
                named: "CIGaussianBlur",
                parameters: [
                    kCIInputImageKey: noise,
                    kCIInputRadiusKey: blurRadius,
                ])?.cropped(to: extent)) ?? noise.cropped(to: extent)
    }

    private static func proceduralNoise(extent: CGRect, translation: CGPoint) -> CIImage {
        let noise =
            filterOutput(named: "CIRandomGenerator", parameters: [:]) ?? clearImage(extent: extent)
        return noise.transformed(
            by: CGAffineTransform(translationX: translation.x, y: translation.y)
        )
        .cropped(to: extent)
    }

    private static func blendWithMask(input: CIImage, background: CIImage, mask: CIImage)
        -> CIImage?
    {
        filterOutput(
            named: "CIBlendWithMask",
            parameters: [
                kCIInputImageKey: input,
                kCIInputBackgroundImageKey: background,
                kCIInputMaskImageKey: mask,
            ])
    }

    private static func resized(_ image: CIImage, to extent: CGRect) -> CIImage {
        let sx = extent.width / max(image.extent.width, 1)
        let sy = extent.height / max(image.extent.height, 1)
        return image.transformed(by: CGAffineTransform(scaleX: sx, y: sy)).cropped(to: extent)
    }

    private static func ciImage(from image: NSImage) -> CIImage? {
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return CIImage(cgImage: cgImage)
        }
        guard let tiff = image.tiffRepresentation,
            let bitmap = NSBitmapImageRep(data: tiff),
            let cgImage = bitmap.cgImage
        else {
            return nil
        }
        return CIImage(cgImage: cgImage)
    }

    private static func nsImage(from image: CIImage, size: CGSize) -> NSImage? {
        guard let cgImage = context.createCGImage(image, from: image.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: size)
    }

    private static func clearImage(extent: CGRect) -> CIImage {
        CIImage(color: .clear).cropped(to: extent)
    }

    private static func audioBarImage(
        size: CGSize,
        bands: [Double],
        color: SIMD3<Float>,
        opacity: Float,
        barWidth: Float,
        smoothness: Float,
        glow: Float
    ) -> CIImage {
        let pixelWidth = max(1, Int(size.width.rounded()))
        let pixelHeight = max(1, Int(size.height.rounded()))
        let bytesPerPixel = 4
        let bytesPerRow = pixelWidth * bytesPerPixel
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * pixelHeight)

        let bandCount = max(1, bands.count)
        let barSpan = Float(pixelWidth) / Float(bandCount)
        let halfSpan = max(0.5, barSpan * max(0.1, min(1.0, barWidth)) * 0.5)
        let softness = max(1, smoothness * 2)

        for x in 0..<pixelWidth {
            let fx = Float(x) + 0.5
            let bandIndex = min(bandCount - 1, max(0, Int(fx / max(1, barSpan))))
            let centerX = (Float(bandIndex) + 0.5) * barSpan
            let band = max(0, min(1, Float(bands[bandIndex])))
            let barHeight = max(1, band * Float(pixelHeight) * 0.92)
            let edgeDistance = abs(fx - centerX)
            let horizontalMask = max(0, 1 - (edgeDistance - halfSpan) / softness)
            if horizontalMask <= 0 { continue }

            for y in 0..<pixelHeight {
                let fy = Float(y)
                let vertical = max(0, min(1, (barHeight - fy) / max(1, softness * 2)))
                if vertical <= 0 { continue }

                let glowFactor = 1 + glow * 0.4
                let alpha = max(0, min(1, vertical * horizontalMask * opacity * glowFactor))
                let index = y * bytesPerRow + x * bytesPerPixel
                buffer[index] = UInt8(max(0, min(255, color.x * 255)))
                buffer[index + 1] = UInt8(max(0, min(255, color.y * 255)))
                buffer[index + 2] = UInt8(max(0, min(255, color.z * 255)))
                buffer[index + 3] = UInt8(max(0, min(255, alpha * 255)))
            }
        }

        guard
            let provider = CGDataProvider(data: Data(buffer) as CFData),
            let cgImage = CGImage(
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent)
        else {
            return clearImage(extent: CGRect(origin: .zero, size: size))
        }

        return CIImage(cgImage: cgImage)
            .transformed(
                by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -size.height)
            )
            .cropped(to: CGRect(origin: .zero, size: size))
    }

    private static func solidColorImage(_ color: Color, extent: CGRect) -> CIImage? {
        let nsColor = NSColor(color)
        let cgColor = nsColor.cgColor
        return CIImage(color: CIColor(cgColor: cgColor)).cropped(to: extent)
    }

    private static func filterOutput(named name: String, parameters: [String: Any]) -> CIImage? {
        CIFilter(name: name, parameters: parameters)?.outputImage
    }

    private static func activePointerReferenceFrame() -> CGRect? {
        guard
            let window = NSApp.keyWindow ?? NSApp.mainWindow,
            let contentView = window.contentView
        else {
            return nil
        }
        return window.convertToScreen(contentView.bounds)
    }

    private static func normalizedPointerPosition(referenceFrame: CGRect? = nil) -> CGPoint {
        let location = NSEvent.mouseLocation
        let frame: CGRect
        if let referenceFrame,
            referenceFrame.width > 1,
            referenceFrame.height > 1
        {
            frame = referenceFrame
        } else {
            let screen = NSScreen.screens.first { $0.frame.contains(location) } ?? NSScreen.main
            frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let normalizedX = ((location.x - frame.minX) / max(frame.width, 1)) * 2 - 1
        let normalizedY = ((location.y - frame.minY) / max(frame.height, 1)) * 2 - 1
        return CGPoint(
            x: min(1, max(-1, normalizedX)),
            y: min(1, max(-1, normalizedY)))
    }
}
