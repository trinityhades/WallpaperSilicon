import AppKit
import Foundation
import SwiftUI

enum SceneTextureSelectionMode: String, CaseIterable, Identifiable {
    case automatic
    case preferBaseColor
    case firstResolved

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic:
            return "Automatic"
        case .preferBaseColor:
            return "Base Color"
        case .firstResolved:
            return "First Resolved"
        }
    }

    var detail: String {
        switch self {
        case .automatic:
            return "Score textures and avoid masks and helper maps."
        case .preferBaseColor:
            return "Bias hard toward diffuse and albedo-like textures."
        case .firstResolved:
            return "Use the first texture path exactly as found."
        }
    }
}

enum SceneWallpaperScaleMode: String, CaseIterable, Identifiable {
    case center
    case stretch
    case cover
    case fill
    case free
    case fit

    static var allCases: [SceneWallpaperScaleMode] {
        [.cover, .center, .stretch, .fill, .free]
    }

    var id: String { rawValue }

    var normalizedForDisplay: SceneWallpaperScaleMode {
        self == .fit ? .fill : self
    }

    var title: String {
        switch self {
        case .center, .fit:
            return "Center"
        case .stretch:
            return "Stretch"
        case .cover:
            return "Cover"
        case .fill:
            return "Fill"
        case .free:
            return "Free"
        }
    }

    var detail: String {
        switch self {
        case .center, .fit:
            return "Center at the wallpaper's authored size."
        case .stretch:
            return "Stretch to fill; aspect ratio may be ignored."
        case .cover:
            return "Cover the screen while preserving aspect ratio; content may be cropped."
        case .fill:
            return "Scale to fit while preserving aspect ratio."
        case .free:
            return "Use fit scaling with free positioning."
        }
    }
}

enum SceneWallpaperImageFilter: String, CaseIterable, Identifiable {
    case none
    case grayscale
    case sepia
    case invert

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none:
            return "None"
        case .grayscale:
            return "Grayscale"
        case .sepia:
            return "Sepia"
        case .invert:
            return "Invert"
        }
    }
}

struct SceneWallpaperPropertySettings {
    let schemeColor: Color
    let scaleMode: SceneWallpaperScaleMode
    let position: Double
    let flipHorizontally: Bool
    let imageFilter: SceneWallpaperImageFilter
    let showColorOptions: Bool
    var verticalPosition = 50.0

    /// Where a picture of `content` size sits in the viewport. Moving it up or down needs room, so a
    /// picture that just covers the screen is enlarged as far as the move takes.
    func placement(viewport: CGSize, content: CGSize) -> (scale: CGFloat, offset: CGSize) {
        let up = CGFloat(clamp(verticalPosition, 0, 100) / 50 - 1)
        let slack = content.height - viewport.height
        var scale: CGFloat = 1
        var vertical = -slack / 2 * up
        if up != 0, slack > -1 {
            let shift = abs(up) * max(slack / 2, viewport.height * 0.15)
            scale = max(1, (viewport.height + 2 * shift) / max(1, content.height))
            vertical = up > 0 ? -shift : shift
        }
        let horizontal = (content.width * scale - viewport.width) * CGFloat(0.5 - clamp(position, 0, 100) / 100)
        return (scale, CGSize(width: horizontal, height: vertical))
    }

    static let `default` = SceneWallpaperPropertySettings(
        schemeColor: Color(red: 0.12, green: 0.08, blue: 1.0),
        scaleMode: .cover,
        position: 50,
        flipHorizontally: false,
        imageFilter: .none,
        showColorOptions: false)
}

struct SceneRenderDebugSettings {
    let showBaseContent: Bool
    let showEffectOverlays: Bool
    let showParticles: Bool
    let showHoverInspector: Bool
    let showLayerLab: Bool
    let layerLabTargetID: String
    let layerLabEffectIndex: Int
    let forceNormalBlend: Bool
    let overlayStrength: Double
    let rayBlur: Double
    let cursorParallaxStrength: Double
    let colorAdjustmentStrength: Double
    let textScale: Double
    let playbackSpeed: Double
    let wallpaperProperties: SceneWallpaperPropertySettings
    let enableDirectMetalShake: Bool
    let directMetalAnimationRate: Double
    let scriptRuntime: SceneScriptRuntime?
    let effectTimingProfiler: SceneEffectTimingProfiler?
    let frameTimingProfiler: SceneFrameTimingProfiler?

    private var adaptiveBudgetMilliseconds: Double? {
        guard let profiler = frameTimingProfiler else { return nil }
        // Use real cadence first (includes GPU/presentation stalls), then CPU frame cost.
        let cadence = profiler.cadenceFrameMilliseconds
        let cpu = profiler.frameAverageMilliseconds
        if cadence > 0 {
            return max(cadence, cpu)
        }
        if cpu > 0 {
            return cpu
        }
        return nil
    }

    private var adaptiveQualityLevel: Int {
        guard let frameMs = adaptiveBudgetMilliseconds else {
            return 0
        }
        if frameMs >= 40 {
            return 3
        }
        if frameMs >= 32 {
            return 2
        }
        if frameMs >= 24 {
            return 1
        }
        return 0
    }

    var adaptiveParticleStride: Int {
        switch adaptiveQualityLevel {
        case 3:
            return 3
        case 2:
            return 2
        default:
            return 1
        }
    }

    var adaptiveRaySampleScale: Double {
        switch adaptiveQualityLevel {
        case 3:
            return 0.5
        case 2:
            return 0.65
        case 1:
            return 0.8
        default:
            return 1.0
        }
    }

    var adaptiveImageProcessingScale: CGFloat {
        switch adaptiveQualityLevel {
        case 3:
            return 0.6
        case 2:
            return 0.75
        case 1:
            return 0.88
        default:
            return 1.0
        }
    }
}

struct SceneSceneSettings {
    let bloomEnabled: Bool
    let bloomStrength: Double
    let bloomThreshold: Double
    let bloomHdrFeather: Double
    let bloomHdrIterations: Int
    let bloomHdrScatter: Double
    let bloomHdrStrength: Double
    let bloomHdrThreshold: Double
    let cameraParallaxEnabled: Bool
    let cameraParallaxAmount: Double
    let cameraParallaxDelay: Double
    let cameraParallaxMouseInfluence: Double
    let cameraFadeEnabled: Bool
    let cameraPreviewEnabled: Bool
    let cameraShakeEnabled: Bool
    let cameraShakeAmplitude: Double
    let cameraShakeRoughness: Double
    let cameraShakeSpeed: Double
    let zoom: Double
    let ambientColor: Color?
    let skylightColor: Color?
    private let bloomStrengthSource: SceneJSONValue?
    private let bloomThresholdSource: SceneJSONValue?
    private let cameraParallaxEnabledSource: SceneJSONValue?
    private let cameraParallaxAmountSource: SceneJSONValue?
    private let cameraParallaxMouseInfluenceSource: SceneJSONValue?
    private let cameraShakeAmplitudeSource: SceneJSONValue?
    private let cameraShakeRoughnessSource: SceneJSONValue?
    private let cameraShakeSpeedSource: SceneJSONValue?
    private let zoomSource: SceneJSONValue?

    init(
        bloomEnabled: Bool = false,
        bloomStrength: Double = 0,
        bloomThreshold: Double = 0,
        bloomHdrFeather: Double = 0,
        bloomHdrIterations: Int = 0,
        bloomHdrScatter: Double = 0,
        bloomHdrStrength: Double = 0,
        bloomHdrThreshold: Double = 0,
        cameraParallaxEnabled: Bool = false,
        cameraParallaxAmount: Double = 0,
        cameraParallaxDelay: Double = 0,
        cameraParallaxMouseInfluence: Double = 0,
        cameraFadeEnabled: Bool = false,
        cameraPreviewEnabled: Bool = false,
        cameraShakeEnabled: Bool = false,
        cameraShakeAmplitude: Double = 0,
        cameraShakeRoughness: Double = 0,
        cameraShakeSpeed: Double = 0,
        zoom: Double = 1,
        ambientColor: Color? = nil,
        skylightColor: Color? = nil,
        bloomStrengthSource: SceneJSONValue? = nil,
        bloomThresholdSource: SceneJSONValue? = nil,
        cameraParallaxEnabledSource: SceneJSONValue? = nil,
        cameraParallaxAmountSource: SceneJSONValue? = nil,
        cameraParallaxMouseInfluenceSource: SceneJSONValue? = nil,
        cameraShakeAmplitudeSource: SceneJSONValue? = nil,
        cameraShakeRoughnessSource: SceneJSONValue? = nil,
        cameraShakeSpeedSource: SceneJSONValue? = nil,
        zoomSource: SceneJSONValue? = nil
    ) {
        self.bloomEnabled = bloomEnabled
        self.bloomStrength = bloomStrength
        self.bloomThreshold = bloomThreshold
        self.bloomHdrFeather = bloomHdrFeather
        self.bloomHdrIterations = bloomHdrIterations
        self.bloomHdrScatter = bloomHdrScatter
        self.bloomHdrStrength = bloomHdrStrength
        self.bloomHdrThreshold = bloomHdrThreshold
        self.cameraParallaxEnabled = cameraParallaxEnabled
        self.cameraParallaxAmount = cameraParallaxAmount
        self.cameraParallaxDelay = cameraParallaxDelay
        self.cameraParallaxMouseInfluence = cameraParallaxMouseInfluence
        self.cameraFadeEnabled = cameraFadeEnabled
        self.cameraPreviewEnabled = cameraPreviewEnabled
        self.cameraShakeEnabled = cameraShakeEnabled
        self.cameraShakeAmplitude = cameraShakeAmplitude
        self.cameraShakeRoughness = cameraShakeRoughness
        self.cameraShakeSpeed = cameraShakeSpeed
        self.zoom = zoom
        self.ambientColor = ambientColor
        self.skylightColor = skylightColor
        self.bloomStrengthSource = bloomStrengthSource
        self.bloomThresholdSource = bloomThresholdSource
        self.cameraParallaxEnabledSource = cameraParallaxEnabledSource
        self.cameraParallaxAmountSource = cameraParallaxAmountSource
        self.cameraParallaxMouseInfluenceSource = cameraParallaxMouseInfluenceSource
        self.cameraShakeAmplitudeSource = cameraShakeAmplitudeSource
        self.cameraShakeRoughnessSource = cameraShakeRoughnessSource
        self.cameraShakeSpeedSource = cameraShakeSpeedSource
        self.zoomSource = zoomSource
    }

    init(general: SceneGeneral?) {
        bloomEnabled = general?.bloom ?? false
        bloomStrength = general?.bloomstrength?.doubleValue ?? 2
        bloomThreshold = general?.bloomthreshold?.doubleValue ?? 0.65
        bloomHdrFeather = general?.bloomhdrfeather?.doubleValue ?? 0
        bloomHdrIterations = Int(general?.bloomhdriterations?.doubleValue ?? 0)
        bloomHdrScatter = general?.bloomhdrscatter?.doubleValue ?? 0
        bloomHdrStrength = general?.bloomhdrstrength?.doubleValue ?? 0
        bloomHdrThreshold = general?.bloomhdrthreshold?.doubleValue ?? 0
        cameraParallaxEnabled = general?.cameraparallax?.boolValue ?? false
        cameraParallaxAmount = general?.cameraparallaxamount?.doubleValue ?? 0
        cameraParallaxDelay = general?.cameraparallaxdelay?.doubleValue ?? 0
        cameraParallaxMouseInfluence = general?.cameraparallaxmouseinfluence?.doubleValue ?? 0
        cameraFadeEnabled = general?.camerafade ?? false
        cameraPreviewEnabled = general?.camerapreview ?? false
        cameraShakeEnabled = general?.camerashake ?? false
        cameraShakeAmplitude = general?.camerashakeamplitude?.doubleValue ?? 0
        cameraShakeRoughness = general?.camerashakeroughness?.doubleValue ?? 0
        cameraShakeSpeed = general?.camerashakespeed?.doubleValue ?? 0
        zoom = general?.zoom?.doubleValue ?? 1
        ambientColor = general?.ambientColor
        skylightColor = general?.skylightColor
        bloomStrengthSource = general?.bloomstrength
        bloomThresholdSource = general?.bloomthreshold
        cameraParallaxEnabledSource = general?.cameraparallax
        cameraParallaxAmountSource = general?.cameraparallaxamount
        cameraParallaxMouseInfluenceSource = general?.cameraparallaxmouseinfluence
        cameraShakeAmplitudeSource = general?.camerashakeamplitude
        cameraShakeRoughnessSource = general?.camerashakeroughness
        cameraShakeSpeedSource = general?.camerashakespeed
        zoomSource = general?.zoom
    }

    func zoomScale(at time: TimeInterval, settings: SceneRenderDebugSettings) -> Double {
        zoomSource?.sampledDouble(at: time, settings: settings) ?? zoom
    }

    func shakeOffset(at time: TimeInterval, settings: SceneRenderDebugSettings) -> CGSize {
        guard cameraShakeEnabled, cameraShakeAmplitude > 0 else { return .zero }
        let speed = max(
            0.1,
            cameraShakeSpeedSource?.sampledDouble(at: time, settings: settings) ?? cameraShakeSpeed)
        let roughness = max(
            0.2,
            cameraShakeRoughnessSource?.sampledDouble(at: time, settings: settings)
                ?? cameraShakeRoughness)
        let amplitude = CGFloat(
            cameraShakeAmplitudeSource?.sampledDouble(at: time, settings: settings)
                ?? cameraShakeAmplitude)
        let primary = amplitude * 8
        let secondary = amplitude * 3 * CGFloat(roughness)
        let x =
            sin(time * speed * .pi * 2.1) * primary
            + sin(time * speed * roughness * .pi * 5.7 + 1.7) * secondary
        let y =
            cos(time * speed * .pi * 1.9 + 0.9) * primary
            + cos(time * speed * roughness * .pi * 4.9 + 0.4) * secondary
        return CGSize(width: x, height: y)
    }

    func isParallaxEnabled(at time: TimeInterval, settings: SceneRenderDebugSettings) -> Bool {
        cameraParallaxEnabledSource?.sampledDouble(at: time, settings: settings)
            .map { $0 != 0 } ?? cameraParallaxEnabled
    }

    /// Where the camera leans, following the pointer by the authored mouse influence.
    /// A negative influence leans away from the pointer.
    func parallaxDisplacement(at time: TimeInterval, settings: SceneRenderDebugSettings,
        pointerPosition: CGPoint) -> CGPoint {
        guard isParallaxEnabled(at: time, settings: settings) else { return .zero }
        let influence = (cameraParallaxMouseInfluenceSource?.sampledDouble(at: time, settings: settings)
            ?? cameraParallaxMouseInfluence) * max(0, settings.cursorParallaxStrength)
        return CGPoint(x: pointerPosition.x * influence, y: pointerPosition.y * influence)
    }

    /// Canvas offset (y down) of something at the given parallax depth.
    func parallaxOffset(depth: CGSize, canvasSize: CGSize, at time: TimeInterval,
        settings: SceneRenderDebugSettings, displacement: CGPoint) -> CGSize {
        guard displacement != .zero, depth != .zero else { return .zero }
        let amount = 0.5 * (cameraParallaxAmountSource?.sampledDouble(at: time, settings: settings)
            ?? cameraParallaxAmount)
        return CGSize(width: -displacement.x * amount * canvasSize.width * depth.width,
            height: displacement.y * amount * canvasSize.height * depth.height)
    }

    func bloomParameters(
        for layerSize: CGSize,
        at time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> (blurRadius: CGFloat, opacity: Double) {
        guard bloomEnabled, bloomStrength > 0 else { return (0, 0) }
        let currentBloomStrength =
            bloomStrengthSource?.sampledDouble(at: time, settings: settings)
            ?? bloomStrength
        let sizeFactor = max(layerSize.width, layerSize.height)
        let blurRadius = clamp(sizeFactor * 0.018 * currentBloomStrength, 1.5, 40)
        let threshold = clamp(
            bloomThresholdSource?.sampledDouble(at: time, settings: settings) ?? bloomThreshold,
            0,
            1)
        let opacity = clamp((currentBloomStrength * 0.12) * (1 - threshold * 0.65), 0.02, 0.55)
        return (blurRadius, opacity)
    }

    func bloomShaderParameters(at time: TimeInterval, settings: SceneRenderDebugSettings) -> SIMD2<Float> {
        SIMD2(Float(max(0, bloomStrengthSource?.sampledDouble(at: time, settings: settings) ?? bloomStrength)),
            Float(clamp(bloomThresholdSource?.sampledDouble(at: time, settings: settings) ?? bloomThreshold, 0, 1)))
    }
}

