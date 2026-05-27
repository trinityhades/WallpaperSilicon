import AVFoundation
import AppKit
import WebKit
import SwiftUI

struct SceneStatusView: View {
    let document: SceneRenderDocument

    var body: some View {
        HStack(spacing: 8) {
            Label(
                "\(document.supportedObjectCount)/\(document.objectCount)",
                systemImage: "square.3.layers.3d")
            if document.videoLayerCount > 0 {
                Label("\(document.videoLayerCount)", systemImage: "film")
            }
            if document.soundCount > 0 {
                Label("\(document.soundCount)", systemImage: "speaker.wave.2")
            }
            if document.effectCount > 0 {
                Label("\(document.effectCount)", systemImage: "sparkles")
            }
            if document.particleCount > 0 {
                Label("\(document.particleCount)", systemImage: "circle.hexagongrid")
            }
            SceneDiagnosticIndicator(diagnostics: document.diagnostics)
        }
        .font(.caption)
        .foregroundStyle(.white.opacity(0.86))
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct SceneDiagnosticIndicator: View {
    @ObservedObject var diagnostics: ScenePlayerDiagnostics

    var body: some View {
        let errorCount = diagnostics.count(for: .error)
        let warningCount = diagnostics.count(for: .warning)
        if errorCount > 0 || warningCount > 0 {
            Button {
                copyDiagnostics()
            } label: {
                Label(
                    "\(errorCount > 0 ? errorCount : warningCount)",
                    systemImage: errorCount > 0 ? "xmark.octagon" : "exclamationmark.triangle")
            }
            .buttonStyle(.plain)
            .foregroundStyle(errorCount > 0 ? .red : .yellow)
            .help(helpText(errorCount: errorCount, warningCount: warningCount))
        }
    }

    private func helpText(errorCount: Int, warningCount: Int) -> String {
        if errorCount > 0 {
            return
                "\(errorCount) scene player error(s), \(warningCount) warning(s). Click to copy diagnostics."
        }
        return "\(warningCount) scene player warning(s). Click to copy diagnostics."
    }

    private func copyDiagnostics() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(diagnostics.failureReport, forType: .string)
    }
}

struct SceneRenderDebugPanel: View {
    @Binding var isExpanded: Bool
    @Binding var showBaseContent: Bool
    @Binding var showEffectOverlays: Bool
    @Binding var showParticles: Bool
    @Binding var showHoverInspector: Bool
    @Binding var showLayerLab: Bool
    @Binding var layerLabTargetID: String
    @Binding var layerLabEffectIndex: Int
    @Binding var forceNormalBlend: Bool
    @Binding var overlayStrength: Double
    @Binding var rayBlur: Double
    @Binding var cursorParallaxStrength: Double
    @Binding var colorAdjustmentStrength: Double
    @Binding var textScale: Double
    @Binding var playbackSpeed: Double
    @Binding var wallpaperSchemeColor: Color
    @Binding var wallpaperScaleMode: SceneWallpaperScaleMode
    @Binding var wallpaperPosition: Double
    @Binding var wallpaperFlipHorizontally: Bool
    @Binding var wallpaperImageFilter: SceneWallpaperImageFilter
    @Binding var wallpaperShowColorOptions: Bool
    @Binding var enableDirectMetalShake: Bool
    @Binding var directMetalAnimationRate: Double
    @Binding var textureSelectionMode: SceneTextureSelectionMode
    let labLayerTargets: [SceneLayerLabTarget]
    @Binding var audioSettings: SceneAudioSettings
    let audioTracks: [SceneAudioTrackDescriptor]
    @ObservedObject var scriptRuntime: SceneScriptRuntime
    @ObservedObject var effectTimingProfiler: SceneEffectTimingProfiler
    @ObservedObject var frameTimingProfiler: SceneFrameTimingProfiler
    let reset: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button {
                    isExpanded.toggle()
                } label: {
                    Image(systemName: isExpanded ? "sidebar.right" : "slider.horizontal.3")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 48, height: 48)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.92))
                .help("Scene render debug controls")

                if isExpanded {
                    Text("Scene Tools")
                        .font(.headline)
                        .padding(.leading, 2)
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 48)
            .background(.black.opacity(0.55))

            if isExpanded {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Scene Render Debug")
                            .font(.headline)

                        SceneWallpaperPropertiesSection(
                            schemeColor: $wallpaperSchemeColor,
                            playbackSpeed: $playbackSpeed,
                            scaleMode: $wallpaperScaleMode,
                            position: $wallpaperPosition,
                            flipHorizontally: $wallpaperFlipHorizontally,
                            imageFilter: $wallpaperImageFilter,
                            showColorOptions: $wallpaperShowColorOptions,
                            runtime: scriptRuntime)

                        Divider()

                        Picker("Texture", selection: $textureSelectionMode) {
                            ForEach(SceneTextureSelectionMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)

                        Text(textureSelectionMode.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Toggle("Show base content", isOn: $showBaseContent)
                        Toggle("Show effect overlays", isOn: $showEffectOverlays)
                        Toggle("Show particles", isOn: $showParticles)
                        Toggle("Hover inspector", isOn: $showHoverInspector)
                        Toggle("Layer lab", isOn: $showLayerLab)
                        Toggle(
                            "Direct metal effects",
                            isOn: $enableDirectMetalShake)

                        SceneDebugSliderRow(
                            title: "Direct metal rate",
                            value: $directMetalAnimationRate,
                            range: 0.1...2.0,
                            format: "%.2f")

                        if showLayerLab {
                            Picker("Lab target", selection: $layerLabTargetID) {
                                Text("Auto / first layer").tag("")
                                ForEach(labLayerTargets) { target in
                                    Text(target.displayTitle).tag(target.id)
                                }
                            }
                            .pickerStyle(.menu)

                            if let target = labLayerTargets.first(where: {
                                $0.id == layerLabTargetID
                            }) {
                                Text(target.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }

                        Toggle("Force normal blend", isOn: $forceNormalBlend)

                        SceneDebugSliderRow(
                            title: "Overlay strength",
                            value: $overlayStrength,
                            range: 0...1,
                            format: "%.2f")

                        SceneDebugSliderRow(
                            title: "Ray blur",
                            value: $rayBlur,
                            range: 0...1,
                            format: "%.2f")

                        SceneDebugSliderRow(
                            title: "Cursor parallax",
                            value: $cursorParallaxStrength,
                            range: 0...2,
                            format: "%.2f")

                        SceneDebugSliderRow(
                            title: "Color adjustments",
                            value: $colorAdjustmentStrength,
                            range: 0...1,
                            format: "%.2f")

                        SceneDebugSliderRow(
                            title: "Text scale",
                            value: $textScale,
                            range: 0.5...3,
                            format: "%.2f")

                        SceneAudioControlPanel(audioSettings: $audioSettings, tracks: audioTracks)

                        SceneFrameTimingSection(profiler: frameTimingProfiler)

                        SceneEffectTimingSection(profiler: effectTimingProfiler)

                        HStack {
                            Spacer()
                            Button("Reset", action: reset)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: isExpanded ? 360 : 48)
        .background(.regularMaterial)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(.white.opacity(0.08))
                .frame(width: 1)
        }
    }
}

struct SceneWallpaperPropertiesSection: View {
    @Binding var schemeColor: Color
    @Binding var playbackSpeed: Double
    @Binding var scaleMode: SceneWallpaperScaleMode
    @Binding var position: Double
    @Binding var flipHorizontally: Bool
    @Binding var imageFilter: SceneWallpaperImageFilter
    @Binding var showColorOptions: Bool
    @ObservedObject var runtime: SceneScriptRuntime

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Properties", systemImage: "slider.horizontal.3")
                .font(.headline)

            ColorPicker("Scheme color", selection: $schemeColor, supportsOpacity: false)

            SceneDebugSliderRow(
                title: "Playback rate",
                value: $playbackSpeed,
                range: 0...3,
                format: "%.2f")

            Picker("Alignment", selection: $scaleMode) {
                ForEach(SceneWallpaperScaleMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.menu)

            SceneDebugSliderRow(
                title: "Position",
                value: $position,
                range: 0...100,
                format: "%.0f")

            Toggle("Flip", isOn: $flipHorizontally)

            Picker("Image filter", selection: $imageFilter) {
                ForEach(SceneWallpaperImageFilter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .pickerStyle(.menu)

            Toggle("Show color options", isOn: $showColorOptions)

            if !wallpaperPropertyControls.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(wallpaperPropertyControls) { control in
                        SceneScriptControlGroupView(control: control, runtime: runtime)
                    }
                }
            }
        }
    }

    private var wallpaperPropertyControls: [SceneScriptControlGroup] {
        runtime.controls.filter { $0.id == "project-user-properties" }
    }
}

private struct SceneWallpaperImageFilterModifier: ViewModifier {
    let filter: SceneWallpaperImageFilter

    @ViewBuilder
    func body(content: Content) -> some View {
        switch filter {
        case .none:
            content
        case .grayscale:
            content.saturation(0)
        case .sepia:
            content
                .saturation(0.45)
                .colorMultiply(Color(red: 1.0, green: 0.84, blue: 0.58))
        case .invert:
            content.colorInvert()
        }
    }
}

struct SceneDebugSliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range)
        }
    }
}

struct HTMLPreviewView: NSViewRepresentable {
    let html: String

    func makeNSView(context: Context) -> WKWebView {
        let prefs = WKPreferences()
        prefs.javaScriptEnabled = false
        let config = WKWebViewConfiguration()
        config.preferences = prefs
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsBackForwardNavigationGestures = false
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let body = """
        <html><head><meta name='viewport' content='width=device-width,initial-scale=1'/><style>body{font-family:-apple-system; font-size:13px; color: #FFFFFF; background: transparent; margin:0; padding:6px;} img{max-width:100%; height:auto; display:block;} a{color:#58a6ff;}</style></head><body>
        \(html)
        </body></html>
        """
        webView.loadHTMLString(body, baseURL: nil)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    class Coordinator: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }
    }
}

struct SceneScriptDebugSection: View {
    @ObservedObject var runtime: SceneScriptRuntime

    var body: some View {
        if !runtime.controls.isEmpty {
            Divider()

            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Enable SceneScript values", isOn: $runtime.enabled)

                    SceneAudioMeterView(levels: runtime.audioBands)

                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(runtime.controls) { control in
                                SceneScriptControlGroupView(
                                    control: control,
                                    runtime: runtime)
                            }
                        }
                    }
                    .frame(maxHeight: 360)
                }
            } label: {
                Label("Scene Scripts (\(runtime.controls.count))", systemImage: "curlybraces")
            }
        }
    }
}

struct SceneEffectTimingSection: View {
    @ObservedObject var profiler: SceneEffectTimingProfiler

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                if profiler.topEntries.isEmpty {
                    Text("Collecting samples...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(profiler.topEntries) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(entry.id)
                                .font(.caption)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(String(format: "%.2f ms", entry.averageMilliseconds))
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.9))
                            Text(String(format: "%.0f%%", entry.share * 100))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Label("Effect timing", systemImage: "timer")
                Spacer()
                Button {
                    copyTiming()
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.plain)
                .help("Copy effect timing to clipboard")
            }
        }
    }

    private func copyTiming() {
        var lines: [String] = []
        if profiler.topEntries.isEmpty {
            lines.append("Effect timing: collecting samples...")
        } else {
            lines.append("Effect timing:")
            for entry in profiler.topEntries {
                lines.append(String(format: "%@: %.2f ms (%.0f%%)", entry.id, entry.averageMilliseconds, entry.share * 100))
            }
        }
        let payload = lines.joined(separator: "\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(payload, forType: .string)
    }
}

struct SceneFrameTimingSection: View {
    @ObservedObject var profiler: SceneFrameTimingProfiler

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                if profiler.cadenceFrameMilliseconds > 0 {
                    HStack(spacing: 10) {
                        Text(String(format: "Cadence %.2f ms", profiler.cadenceFrameMilliseconds))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.92))
                        Text(String(format: "%.1f fps", profiler.cadenceFPS))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Collecting samples...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if profiler.frameAverageMilliseconds > 0 {
                    Text(String(format: "CPU frame %.2f ms", profiler.frameAverageMilliseconds))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                ForEach(profiler.stageEntries) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(entry.id)
                            .font(.caption)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(String(format: "%.2f ms", entry.averageMilliseconds))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.9))
                        Text(String(format: "%.0f%%", entry.share * 100))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Label("Frame timing", systemImage: "speedometer")
                Spacer()
                Button {
                    copyTiming()
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.plain)
                .help("Copy frame timing to clipboard")
            }
        }
    }

    private func copyTiming() {
        var lines: [String] = []
        if profiler.cadenceFrameMilliseconds > 0 {
            lines.append(String(format: "Cadence %.2f ms (%.1f fps)", profiler.cadenceFrameMilliseconds, profiler.cadenceFPS))
        } else {
            lines.append("Frame timing: collecting samples...")
        }
        if profiler.frameAverageMilliseconds > 0 {
            lines.append(String(format: "CPU frame %.2f ms", profiler.frameAverageMilliseconds))
        }
        if !profiler.stageEntries.isEmpty {
            lines.append("Stages:")
            for entry in profiler.stageEntries {
                lines.append(String(format: "%@: %.2f ms (%.0f%%)", entry.id, entry.averageMilliseconds, entry.share * 100))
            }
        }
        let payload = lines.joined(separator: "\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(payload, forType: .string)
    }
}

struct SceneAudioMeterView: View {
    let levels: [Double]

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(.green.opacity(0.85))
                    .frame(width: 5, height: CGFloat(max(2, 28 * level)))
            }
        }
        .frame(height: 30, alignment: .bottom)
        .help("Audio levels used by SceneScript audio buffer values")
    }
}

struct SceneScriptControlGroupView: View {
    let control: SceneScriptControlGroup
    @ObservedObject var runtime: SceneScriptRuntime

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(control.displayTitle)
                    .font(.subheadline)
                    .lineLimit(2)
                Text(control.kind)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            ForEach(control.properties) { property in
                SceneScriptPropertyControl(
                    groupID: control.id,
                    property: property,
                    runtime: runtime)
            }
        }
        .padding(8)
        .background(.black.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct SceneScriptPropertyControl: View {
    let groupID: String
    let property: SceneScriptProperty
    @ObservedObject var runtime: SceneScriptRuntime
    @State private var isEditing: Bool = false

    var body: some View {
        let currentText = runtime.values[groupID]?[property.name]?.textValue
            ?? property.defaultValue.textValue

        switch property.kind {
        case .slider(let min, let max, let integer):
            SceneDebugSliderRow(
                title: property.label,
                value: numberBinding(integer: integer),
                range: min...max,
                format: integer ? "%.0f" : "%.2f")
        case .checkbox:
            Toggle(property.label, isOn: boolBinding)
        case .color:
            ColorPicker(property.label, selection: colorBinding, supportsOpacity: false)
        case .text:
            if isHTML(currentText) {
                VStack(alignment: .leading, spacing: 6) {
                    HTMLPreviewView(html: currentText)
                        .frame(height: 96)
                        .cornerRadius(6)
                        .background(Color.black.opacity(0.03))

                    HStack(spacing: 8) {
                        Spacer()
                        Button(isEditing ? "Done" : "Edit Raw") {
                            withAnimation { isEditing.toggle() }
                        }
                        .buttonStyle(.bordered)
                    }

                    if isEditing {
                        TextField(property.label, text: textBinding)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            } else {
                TextField(property.label, text: textBinding)
                    .textFieldStyle(.roundedBorder)
            }
        }
    }

    private func isHTML(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 4 else { return false }
        return trimmed.contains("<") && trimmed.contains(">")
    }

    private func numberBinding(integer: Bool) -> Binding<Double> {
        Binding(
            get: {
                runtime.values[groupID]?[property.name]?.numberValue
                    ?? property.defaultValue.numberValue
                    ?? 0
            },
            set: { newValue in
                setValue(.number(integer ? newValue.rounded() : newValue))
            })
    }

    private var boolBinding: Binding<Bool> {
        Binding(
            get: {
                runtime.values[groupID]?[property.name]?.boolValue
                    ?? property.defaultValue.boolValue
                    ?? false
            },
            set: { newValue in
                setValue(.bool(newValue))
            })
    }

    private var textBinding: Binding<String> {
        Binding(
            get: {
                runtime.values[groupID]?[property.name]?.textValue
                    ?? property.defaultValue.textValue
            },
            set: { newValue in
                setValue(.text(newValue))
            })
    }

    private var colorBinding: Binding<Color> {
        Binding(
            get: {
                color(
                    from: runtime.values[groupID]?[property.name]?.textValue
                        ?? property.defaultValue.textValue)
            },
            set: { newValue in
                setValue(.text(colorString(from: newValue)))
            })
    }

    private func setValue(_ value: SceneScriptPropertyValue) {
        var values = runtime.values
        var groupValues = values[groupID] ?? [:]
        groupValues[property.name] = value
        values[groupID] = groupValues
        runtime.values = values
    }

    private func color(from value: String) -> Color {
        let components = value
            .split { $0 == " " || $0 == "\t" || $0 == "," }
            .compactMap { Double($0) }
        guard components.count >= 3 else { return .white }
        return Color(
            red: clamp(components[0], 0, 1),
            green: clamp(components[1], 0, 1),
            blue: clamp(components[2], 0, 1))
    }

    private func colorString(from color: Color) -> String {
        let nsColor = NSColor(color).usingColorSpace(.deviceRGB) ?? .white
        return String(
            format: "%.6f %.6f %.6f",
            Double(nsColor.redComponent),
            Double(nsColor.greenComponent),
            Double(nsColor.blueComponent))
    }
}

struct SceneCanvasView: View {
    let document: SceneRenderDocument
    let muted: Bool
    let debugSettings: SceneRenderDebugSettings
    let frameRate: Double
    @Binding var layerLabTargetID: String
    @Binding var layerLabEffectIndex: Int
    @State private var hoverLocation: CGPoint?

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1.0 / max(1.0, frameRate))) { timeline in
            GeometryReader { proxy in
                sceneContent(proxy: proxy, timelineDate: timeline.date)
            }
        }
    }

    private func sceneContent(proxy: GeometryProxy, timelineDate: Date) -> some View {
        let frameStart = DispatchTime.now().uptimeNanoseconds
        debugSettings.frameTimingProfiler?.recordTick(
            timestampSeconds: timelineDate.timeIntervalSinceReferenceDate)
        let rawElapsed = timelineDate.timeIntervalSince(document.startedAt)
        let elapsed = rawElapsed * max(0, debugSettings.playbackSpeed)
        let cameraScale = CGFloat(document.cameraTransforms?.zoomScale ?? 1)
        let sceneScale =
            CGFloat(
                max(
                    0.1,
                    document.sceneSettings.zoomScale(at: elapsed, settings: debugSettings)
                )) * cameraScale
        let cameraOffset = document.cameraTransforms?.screenOffset ?? .zero
        let cameraRoll = document.cameraTransforms?.rollRadians ?? 0

        let fitScale = min(
            proxy.size.width / max(document.canvasSize.width, 1),
            proxy.size.height / max(document.canvasSize.height, 1))
        let coverScale = max(
            proxy.size.width / max(document.canvasSize.width, 1),
            proxy.size.height / max(document.canvasSize.height, 1))
        let viewportScale: CGFloat
        switch debugSettings.wallpaperProperties.scaleMode {
        case .center:
            viewportScale = 1
        case .cover:
            viewportScale = coverScale
        case .fill, .free, .fit, .stretch:
            viewportScale = fitScale
        }
        let fittedSize = CGSize(
            width: document.canvasSize.width * viewportScale,
            height: document.canvasSize.height * viewportScale)
        let renderedSize = wallpaperRenderedSize(
            viewportSize: proxy.size,
            fittedSize: fittedSize,
            scaleMode: debugSettings.wallpaperProperties.scaleMode)
        let alignmentOffset = wallpaperAlignmentOffset(
            viewportSize: proxy.size,
            contentSize: renderedSize,
            position: debugSettings.wallpaperProperties.position)
        let shouldTrackHover = debugSettings.showHoverInspector
        let visibleLayers = timedStage("layers.resolve") {
            visibleLayerStates(at: elapsed, scale: viewportScale)
        }
        let hoverInfos: [SceneLayerHoverInfo] =
            shouldTrackHover
            ? timedStage("hover.hitTest") {
                hoveredLayers(at: hoverLocation, scale: viewportScale, layers: visibleLayers)
            }
            : []
        let labLayer = selectedLabLayer(
            in: visibleLayers,
            targetID: debugSettings.layerLabTargetID)

        let frameElapsed = DispatchTime.now().uptimeNanoseconds &- frameStart
        debugSettings.frameTimingProfiler?.recordFrame(elapsedNanoseconds: frameElapsed)

        return ZStack {
            Color.black
            ZStack {
                document.backgroundColor
                SceneLightingOverlay(
                    ambientColor: document.sceneSettings.ambientColor,
                    skylightColor: document.sceneSettings.skylightColor,
                    fadeEnabled: document.sceneSettings.cameraFadeEnabled)
                ForEach(visibleLayers) { layer in
                    SceneLayerView(
                        state: layer,
                        canvasSize: document.canvasSize,
                        sceneBackgroundColor: document.backgroundColor,
                        scale: viewportScale,
                        time: elapsed,
                        muted: muted,
                        sceneSettings: document.sceneSettings,
                        debugSettings: debugSettings)
                }
                if debugSettings.showParticles {
                    ForEach(document.particleSystems) { system in
                        SceneParticleSystemView(
                            system: system,
                            canvasSize: document.canvasSize,
                            scale: viewportScale,
                            time: elapsed,
                            frameTimingProfiler: debugSettings.frameTimingProfiler,
                            particleStride: debugSettings.adaptiveParticleStride)
                    }
                }
            }
            .frame(width: fittedSize.width, height: fittedSize.height)
            .scaleEffect(
                x: debugSettings.wallpaperProperties.scaleMode == .stretch
                    ? proxy.size.width / max(fittedSize.width, 1)
                    : 1,
                y: debugSettings.wallpaperProperties.scaleMode == .stretch
                    ? proxy.size.height / max(fittedSize.height, 1)
                    : 1,
                anchor: .center)
            .modifier(
                SceneWallpaperImageFilterModifier(
                    filter: debugSettings.wallpaperProperties.imageFilter))
            .overlay {
                if debugSettings.wallpaperProperties.showColorOptions {
                    debugSettings.wallpaperProperties.schemeColor
                        .opacity(0.16)
                        .blendMode(.overlay)
                        .allowsHitTesting(false)
                }
            }
            .rotationEffect(.radians(cameraRoll), anchor: .center)
            .scaleEffect(
                x: (debugSettings.wallpaperProperties.flipHorizontally ? -sceneScale : sceneScale),
                y: sceneScale,
                anchor: .center)
            .offset(
                x: cameraOffset.width * viewportScale * 0.02,
                y: cameraOffset.height * viewportScale * 0.02
            )
            .position(
                x: proxy.size.width * 0.5 + alignmentOffset.width,
                y: proxy.size.height * 0.5 + alignmentOffset.height)
        }
        .frame(width: proxy.size.width, height: proxy.size.height)
        .clipped()
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            guard shouldTrackHover else { return }
            switch phase {
            case .active(let location):
                hoverLocation = location
            case .ended:
                hoverLocation = nil
            }
        }
        .onTapGesture {
            guard debugSettings.showHoverInspector else { return }
            copyHoverInfoToClipboard(hoverInfos)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            if debugSettings.showHoverInspector {
                SceneHoverInspectorView(infos: hoverInfos)
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if debugSettings.showLayerLab, let labLayer {
                SceneLayerRenderLabView(
                    state: labLayer,
                    canvasSize: document.canvasSize,
                    sceneBackgroundColor: document.backgroundColor,
                    scale: viewportScale,
                    time: elapsed,
                    muted: muted,
                    sceneSettings: document.sceneSettings,
                    debugSettings: debugSettings,
                    layerLabTargetID: $layerLabTargetID,
                    layerLabEffectIndex: $layerLabEffectIndex,
                    labLayerTargets: visibleLayers.map {
                        SceneLayerLabTarget(
                            id: $0.id,
                            title: $0.layer.debugDisplayName,
                            detail: $0.layer.debugAssetPath ?? $0.id)
                    }
                )
                .padding(8)
            }
        }
        .onChange(of: debugSettings.showHoverInspector) { _, enabled in
            if !enabled {
                hoverLocation = nil
            }
        }
    }

    private func wallpaperRenderedSize(
        viewportSize: CGSize,
        fittedSize: CGSize,
        scaleMode: SceneWallpaperScaleMode
    ) -> CGSize {
        guard scaleMode == .stretch else {
            return fittedSize
        }
        return viewportSize
    }

    private func wallpaperAlignmentOffset(
        viewportSize: CGSize,
        contentSize: CGSize,
        position: Double
    ) -> CGSize {
        let normalized = CGFloat(clamp(position, 0, 100) / 100.0)
        let horizontalOffset = (contentSize.width - viewportSize.width) * (0.5 - normalized)
        return CGSize(width: horizontalOffset, height: 0)
    }

    private func selectedLabLayer(
        in layers: [SceneLayerFrameState],
        targetID: String
    ) -> SceneLayerFrameState? {
        if let targetLayer = layers.first(where: { $0.id == targetID }) {
            return targetLayer
        }
        return layers.first
    }

    private func visibleLayerStates(at time: TimeInterval, scale: CGFloat)
        -> [SceneLayerFrameState]
    {
        let canvasRect = CGRect(origin: .zero, size: document.canvasSize).insetBy(
            dx: -320, dy: -320)
        return document.layers.compactMap { layer in
            guard layer.isVisible(settings: debugSettings) else { return nil }
            let geometry = layer.resolvedState(at: time, settings: debugSettings)
            let runtime = layer.runtimeState(at: time, settings: debugSettings)

            // Skip fully faded or degenerate layers.
            if geometry.opacity * runtime.opacity <= 0.001 {
                return nil
            }

            let width = abs(geometry.size.width * runtime.scale.width)
            let height = abs(geometry.size.height * runtime.scale.height)
            if width < 0.5 || height < 0.5 {
                return nil
            }

            let parallaxOffset = document.sceneSettings.parallaxOffset(
                for: layer,
                canvasSize: document.canvasSize,
                at: time,
                settings: debugSettings)

            let center = CGPoint(
                x: geometry.origin.x + runtime.offset.width + parallaxOffset.width,
                y: geometry.origin.y + runtime.offset.height + parallaxOffset.height)
            let halfWidth = width * 0.5 + max(0, runtime.blur) * 8 + 80
            let halfHeight = height * 0.5 + max(0, runtime.blur) * 8 + 80
            let layerRect = CGRect(
                x: center.x - halfWidth,
                y: center.y - halfHeight,
                width: halfWidth * 2,
                height: halfHeight * 2)
            guard layerRect.intersects(canvasRect) else { return nil }

            let layerSize = CGSize(
                width: max(1, abs(geometry.size.width * runtime.scale.width * scale)),
                height: max(1, abs(geometry.size.height * runtime.scale.height * scale)))
            let baseTextSize = CGSize(
                width: max(1, layer.fallbackSize.width * scale),
                height: max(1, layer.fallbackSize.height * scale))
            let rasterizedEffects = layer.rasterizedEffects(
                showEffectOverlays: debugSettings.showEffectOverlays,
                settings: debugSettings)
            let overlayEffects = layer.overlayEffects(
                showEffectOverlays: debugSettings.showEffectOverlays,
                settings: debugSettings)

            return SceneLayerFrameState(
                layer: layer,
                geometry: geometry,
                runtime: runtime,
                layerSize: layerSize,
                textLayerScale: CGSize(
                    width: layerSize.width / baseTextSize.width,
                    height: layerSize.height / baseTextSize.height),
                rasterizedEffects: rasterizedEffects,
                overlayEffects: overlayEffects,
                parallaxOffset: parallaxOffset,
                bloomParameters: document.sceneSettings.bloomParameters(
                    for: layerSize,
                    at: time,
                    settings: debugSettings),
                usesPlatformViewContent: {
                    switch layer.content {
                    case .video:
                        return true
                    case .image:
                        return !rasterizedEffects.isEmpty || layer.baseMaskImage != nil
                            || layer.copyBackground
                    case .puppet, .text:
                        return false
                    }
                }())
        }
    }

    private func hoveredLayers(at point: CGPoint?, scale: CGFloat, layers: [SceneLayerFrameState])
        -> [SceneLayerHoverInfo]
    {
        guard let point else { return [] }

        return
            layers
            .sorted { lhs, rhs in lhs.layer.zIndex > rhs.layer.zIndex }
            .compactMap { state in
                let center = CGPoint(
                    x: (state.geometry.origin.x + state.runtime.offset.width
                        + state.parallaxOffset.width)
                        * scale,
                    y: (state.geometry.origin.y + state.runtime.offset.height
                        + state.parallaxOffset.height)
                        * scale)

                var local = CGPoint(x: point.x - center.x, y: point.y - center.y)
                local.x -= state.layer.cropOffset.width * scale
                local.y -= -state.layer.cropOffset.height * scale

                let angle = -(state.geometry.rotation + state.runtime.rotation)
                let cosA = cos(angle)
                let sinA = sin(angle)
                local = CGPoint(
                    x: local.x * cosA - local.y * sinA,
                    y: local.x * sinA + local.y * cosA)

                if state.geometry.flipX {
                    local.x *= -1
                }
                if state.geometry.flipY {
                    local.y *= -1
                }

                let hit =
                    abs(local.x) <= state.layerSize.width / 2
                    && abs(local.y) <= state.layerSize.height / 2
                return hit ? state.layer.hoverInfo : nil
            }
    }

    private func copyHoverInfoToClipboard(_ infos: [SceneLayerHoverInfo]) {
        guard !infos.isEmpty else { return }
        let lines: [String] = infos.enumerated().flatMap { index, info in
            [
                "Layer \(index + 1): \(info.name)",
                "Image: \(info.image)",
                "Masks: \(info.masks.isEmpty ? "none" : info.masks.joined(separator: ", "))",
                "Effects: \(info.effects.isEmpty ? "none" : info.effects.joined(separator: ", "))",
                "",
            ]
        }
        let payload = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(payload, forType: .string)
    }

    private func timedStage<T>(_ stage: String, operation: () -> T) -> T {
        guard let profiler = debugSettings.frameTimingProfiler else {
            return operation()
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let result = operation()
        let elapsed = DispatchTime.now().uptimeNanoseconds &- start
        profiler.record(stage: stage, elapsedNanoseconds: elapsed)
        return result
    }
}

struct SceneLightingOverlay: View {
    let ambientColor: Color?
    let skylightColor: Color?
    let fadeEnabled: Bool

    var body: some View {
        ZStack {
            if let ambientColor, let skylightColor {
                LinearGradient(
                    colors: [
                        skylightColor.opacity(0.16),
                        ambientColor.opacity(0.10),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .blendMode(.multiply)
            }
            if fadeEnabled {
                RadialGradient(
                    colors: [
                        Color.clear,
                        Color.black.opacity(0.20),
                    ],
                    center: .center,
                    startRadius: 0,
                    endRadius: 1000
                )
                .blendMode(.multiply)
            }
        }
        .allowsHitTesting(false)
    }
}

private struct SceneLayerFrameState: Identifiable {
    let layer: SceneRenderLayer
    let geometry: SceneLayerResolvedState
    let runtime: SceneLayerRuntimeState
    let layerSize: CGSize
    let textLayerScale: CGSize
    let rasterizedEffects: [SceneEffectInstance]
    let overlayEffects: [SceneEffectInstance]
    let parallaxOffset: CGSize
    let bloomParameters: (blurRadius: CGFloat, opacity: Double)
    let usesPlatformViewContent: Bool

    var id: String { layer.id }
}

struct SceneLayerView: View {
    fileprivate let state: SceneLayerFrameState
    let canvasSize: CGSize
    let sceneBackgroundColor: Color
    let scale: CGFloat
    let time: TimeInterval
    let muted: Bool
    let sceneSettings: SceneSceneSettings
    let debugSettings: SceneRenderDebugSettings

    var body: some View {
        let layer = state.layer
        let geometry = state.geometry
        let runtime = state.runtime
        let layerSize = state.layerSize
        let textLayerScale = state.textLayerScale
        let effectiveBlendMode = debugSettings.forceNormalBlend ? BlendMode.normal : layer.blendMode
        let rasterizedEffects = state.rasterizedEffects
        let overlayEffects = state.overlayEffects
        let parallaxOffset = state.parallaxOffset
        let bloomParameters = state.bloomParameters
        let usesPlatformViewContent = state.usesPlatformViewContent
        let effectiveOpacity = geometry.opacity * runtime.opacity
        let shouldRenderBloom =
            sceneSettings.bloomEnabled
            && bloomParameters.opacity > 0.03
            && effectiveOpacity > 0.12
            && (layerSize.width * layerSize.height) > 5_200
        let requiresOffscreenGroup =
            !rasterizedEffects.isEmpty
            || !overlayEffects.isEmpty
            || layer.baseMaskImage != nil
            || layer.copyBackground
            || runtime.blur > 0.01
            || shouldRenderBloom
        let contentStack = ZStack {
            if debugSettings.showBaseContent {
                SceneLayerContentView(
                    content: layer.content,
                    baseMaskImage: layer.baseMaskImage,
                    effects: rasterizedEffects,
                    copyBackground: layer.copyBackground,
                    sceneBackgroundColor: sceneBackgroundColor,
                    muted: muted,
                    animationLayers: layer.animationLayers,
                    layerSize: layerSize,
                    textLayerScale: textLayerScale,
                    renderScale: scale,
                    time: time,
                    debugSettings: debugSettings)
            }
            if !overlayEffects.isEmpty {
                SceneEffectOverlay(effects: overlayEffects, time: time, settings: debugSettings)
            }
        }
        .frame(width: layerSize.width, height: layerSize.height)

        Group {
            if usesPlatformViewContent || !requiresOffscreenGroup {
                contentStack
            } else {
                contentStack
                    .drawingGroup(opaque: false, colorMode: .linear)
            }
        }
        .offset(x: layer.cropOffset.width * scale, y: -layer.cropOffset.height * scale)
        .overlay(alignment: .center) {
            if shouldRenderBloom {
                SceneLayerContentView(
                    content: layer.content,
                    baseMaskImage: layer.baseMaskImage,
                    effects: rasterizedEffects,
                    copyBackground: layer.copyBackground,
                    sceneBackgroundColor: sceneBackgroundColor,
                    muted: muted,
                    animationLayers: layer.animationLayers,
                    layerSize: layerSize,
                    textLayerScale: textLayerScale,
                    renderScale: scale,
                    time: time,
                    debugSettings: debugSettings
                )
                .frame(width: layerSize.width, height: layerSize.height)
                .blur(radius: bloomParameters.blurRadius)
                .opacity(bloomParameters.opacity)
                .brightness(0.08)
                .saturation(1.06)
                .blendMode(.screen)
                .allowsHitTesting(false)
            }
        }
        .scaleEffect(x: geometry.flipX ? -1 : 1, y: geometry.flipY ? -1 : 1)
        .rotationEffect(.radians(geometry.rotation + runtime.rotation))
        .opacity(geometry.opacity * runtime.opacity)
        .blur(radius: runtime.blur)
        .brightness(layer.baseBrightness + runtime.brightness)
        .contrast(runtime.contrast)
        .saturation(runtime.saturation)
        .colorMultiply(runtime.tint ?? layer.baseTint ?? .white)
        .blendMode(effectiveBlendMode)
        .position(
            x: (geometry.origin.x + runtime.offset.width + parallaxOffset.width) * scale,
            y: (geometry.origin.y + runtime.offset.height + parallaxOffset.height) * scale
        )
        .zIndex(layer.zIndex)
    }
}

struct SceneLayerHoverInfo {
    let id: String
    let name: String
    let image: String
    let masks: [String]
    let effects: [String]
}

struct SceneLayerLabTarget: Identifiable {
    let id: String
    let title: String
    let detail: String

    var displayTitle: String {
        if detail.isEmpty || detail == title {
            return title
        }
        return "\(title) · \(detail)"
    }
}

private struct SceneHoverInspectorView: View {
    let infos: [SceneLayerHoverInfo]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if infos.isEmpty {
                Text("Hover inspector")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                Text("Move cursor over a layer")
                    .font(.system(size: 8))
                    .foregroundStyle(.white.opacity(0.65))
            } else {
                Text("Hover inspector (\(infos.count) layers)")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                Text("Click to copy hovered layers")
                    .font(.system(size: 8))
                    .foregroundStyle(.white.opacity(0.65))
                ForEach(infos, id: \.id) { info in
                    SceneHoverInspectorRow(title: "Layer", value: info.name)
                    SceneHoverInspectorRow(title: "Image", value: info.image)
                    SceneHoverInspectorRow(
                        title: "Mask",
                        value: info.masks.isEmpty ? "none" : info.masks.joined(separator: ", "))
                    SceneHoverInspectorRow(
                        title: "Effect",
                        value: info.effects.isEmpty ? "none" : info.effects.joined(separator: ", "))
                    if info.id != infos.last?.id {
                        Divider().overlay(.white.opacity(0.14))
                    }
                }
            }
        }
        .font(.system(size: 9))
        .foregroundStyle(.white.opacity(0.88))
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .frame(maxWidth: 300, alignment: .leading)
        .background(.black.opacity(0.44), in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct SceneHoverInspectorRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("\(title):")
                .fontWeight(.semibold)
                .foregroundStyle(.white.opacity(0.95))
            Text(value)
                .foregroundStyle(.white.opacity(0.84))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

extension SceneRenderLayer {
    fileprivate var hoverInfo: SceneLayerHoverInfo {
        let imageLabel: String
        if let debugAssetPath, !debugAssetPath.isEmpty {
            imageLabel = debugAssetPath
        } else {
            switch content {
            case .video(let url):
                imageLabel = url.lastPathComponent
            case .text:
                imageLabel = "text"
            case .puppet:
                imageLabel = "puppet texture"
            case .image:
                imageLabel = "image"
            }
        }

        var masks: [String] = []
        for entry in debugMaskPaths + effects.flatMap(\.maskPaths) {
            guard !entry.isEmpty else { continue }
            if !masks.contains(entry) {
                masks.append(entry)
            }
        }

        var effectsList: [String] = []
        for effect in effects {
            let source = effect.source.isEmpty ? "<unknown>" : effect.source
            if !effectsList.contains(source) {
                effectsList.append(source)
            }
        }

        return SceneLayerHoverInfo(
            id: id,
            name: debugDisplayName,
            image: imageLabel,
            masks: masks,
            effects: effectsList)
    }
}

private struct SceneLayerRenderLabView: View {
    fileprivate let state: SceneLayerFrameState
    let canvasSize: CGSize
    let sceneBackgroundColor: Color
    let scale: CGFloat
    let time: TimeInterval
    let muted: Bool
    let sceneSettings: SceneSceneSettings
    let debugSettings: SceneRenderDebugSettings
    @Binding var layerLabTargetID: String
    @Binding var layerLabEffectIndex: Int
    let labLayerTargets: [SceneLayerLabTarget]

    private var layer: SceneRenderLayer { state.layer }

    var body: some View {
        let layerSize = state.layerSize
        let rasterizedEffects = state.rasterizedEffects
        let overlayEffects = state.overlayEffects
        let selectedEffect = selectedEffectInstance(in: rasterizedEffects)

        return VStack(alignment: .leading, spacing: 8) {
            headerSection(rasterizedEffects: rasterizedEffects)

            ScrollView(.vertical, showsIndicators: true) {
                labContent(
                    rasterizedEffects: rasterizedEffects,
                    overlayEffects: overlayEffects,
                    selectedEffect: selectedEffect,
                    layerSize: layerSize
                )
                .padding(.vertical, 1)
            }
            .frame(width: 560, height: 700)
        }
        .padding(10)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(.white.opacity(0.12), lineWidth: 1)
        )
    }

    private func selectedEffectInstance(in effects: [SceneEffectInstance]) -> SceneEffectInstance? {
        guard !effects.isEmpty else { return nil }
        guard effects.indices.contains(layerLabEffectIndex) else { return effects.first }
        return effects[layerLabEffectIndex]
    }

    @ViewBuilder
    private func headerSection(rasterizedEffects: [SceneEffectInstance]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(layer.debugDisplayName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
            Text(layer.debugAssetPath ?? layer.id)
                .font(.system(size: 9))
                .foregroundStyle(.white.opacity(0.64))
                .lineLimit(1)

            Picker("Layer", selection: $layerLabTargetID) {
                Text("Auto / first layer").tag("")
                ForEach(labLayerTargets) { target in
                    Text(target.displayTitle).tag(target.id)
                }
            }
            .pickerStyle(.menu)

            if !rasterizedEffects.isEmpty {
                Picker("Effect", selection: $layerLabEffectIndex) {
                    Text("Auto / first effect").tag(0)
                    ForEach(Array(rasterizedEffects.enumerated()), id: \.offset) { index, effect in
                        Text("Effect \(index + 1) · \(effect.source)").tag(index)
                    }
                }
                .pickerStyle(.menu)
            }

            if let selected = labLayerTargets.first(where: { $0.id == layerLabTargetID }) {
                Text(selected.detail)
                    .font(.system(size: 8))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private func labContent(
        rasterizedEffects: [SceneEffectInstance],
        overlayEffects: [SceneEffectInstance],
        selectedEffect: SceneEffectInstance?,
        layerSize: CGSize
    ) -> some View {
        LazyVStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                SceneLayerLabCard(title: "Raw source") {
                    SceneLayerLabRawPreview(layer: layer, muted: muted)
                }

                SceneLayerLabCard(title: "Base mask") {
                    SceneLayerLabTexturePreview(image: layer.baseMaskImage)
                }
            }

            SceneLayerLabCard(title: "Combined final") {
                ZStack {
                    if let sourceImage = layer.labSourceImage {
                        SceneProcessedImageView(
                            image: sourceImage,
                            baseMaskImage: layer.baseMaskImage,
                            effects: rasterizedEffects,
                            targetSize: layerSize,
                            time: time,
                            settings: debugSettings,
                            copyBackground: layer.copyBackground,
                            sceneBackgroundColor: sceneBackgroundColor)
                    }
                    SceneEffectOverlay(
                        effects: overlayEffects,
                        time: time,
                        settings: debugSettings)
                }
            }

            if let selectedEffect {
                let textureSlots = effectTextureSlots(selectedEffect)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Selected effect inputs")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))

                    if textureSlots.isEmpty {
                        SceneLayerLabCard(title: "Textures") {
                            SceneLayerLabTexturePreview(content: nil)
                        }
                    } else {
                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(minimum: 0), spacing: 12),
                                GridItem(.flexible(minimum: 0), spacing: 12),
                                GridItem(.flexible(minimum: 0), spacing: 12),
                            ],
                            alignment: .leading,
                            spacing: 12
                        ) {
                            ForEach(textureSlots, id: \.self) { slot in
                                SceneLayerLabCard(title: "Texture \(slot)") {
                                    SceneLayerLabTexturePreview(
                                        content: selectedEffect.textureContent(at: slot))
                                }
                            }
                        }
                    }

                    if !selectedEffect.masks.isEmpty {
                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(minimum: 0), spacing: 12),
                                GridItem(.flexible(minimum: 0), spacing: 12),
                                GridItem(.flexible(minimum: 0), spacing: 12),
                            ],
                            alignment: .leading,
                            spacing: 12
                        ) {
                            ForEach(Array(selectedEffect.masks.enumerated()), id: \.offset) {
                                index, mask in
                                SceneLayerLabCard(title: "Resolved mask \(index + 1)") {
                                    SceneLayerLabTexturePreview(image: mask)
                                }
                            }
                        }
                    } else if let combinedMask = selectedEffect.primaryMaskImage {
                        SceneLayerLabCard(title: "Resolved mask") {
                            SceneLayerLabTexturePreview(image: combinedMask)
                        }
                    }

                    SceneLayerLabCard(
                        title: "Selected effect result", subtitle: selectedEffect.source
                    ) {
                        if let sourceImage = layer.labSourceImage {
                            SceneProcessedImageView(
                                image: sourceImage,
                                baseMaskImage: layer.baseMaskImage,
                                effects: [selectedEffect],
                                targetSize: layerSize,
                                time: time,
                                settings: debugSettings,
                                copyBackground: layer.copyBackground,
                                sceneBackgroundColor: sceneBackgroundColor)
                        }
                    }
                }
            }

            if !rasterizedEffects.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("All rasterized effects")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))

                    ForEach(Array(rasterizedEffects.enumerated()), id: \.offset) { index, effect in
                        SceneLayerLabCard(
                            title: "Effect \(index + 1)",
                            subtitle: effect.source
                        ) {
                            if let sourceImage = layer.labSourceImage {
                                SceneProcessedImageView(
                                    image: sourceImage,
                                    baseMaskImage: layer.baseMaskImage,
                                    effects: [effect],
                                    targetSize: layerSize,
                                    time: time,
                                    settings: debugSettings,
                                    copyBackground: layer.copyBackground,
                                    sceneBackgroundColor: sceneBackgroundColor)
                            }
                        }
                    }
                }
            }
        }
    }

    private func effectTextureSlots(_ effect: SceneEffectInstance) -> [Int] {
        effect.texturesByIndex.keys
            .filter { $0 > 0 }
            .sorted()
    }
}

private struct SceneLayerLabCard<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    let content: () -> Content

    init(title: String, subtitle: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 8))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
            }

            content()
                .frame(maxWidth: .infinity)
                .frame(height: 118)
                .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(.white.opacity(0.08), lineWidth: 1)
                )
        }
    }
}

private struct SceneLayerLabRawPreview: View {
    let layer: SceneRenderLayer
    let muted: Bool

    var body: some View {
        Group {
            switch layer.content {
            case .image(let image):
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            case .puppet(let puppet):
                Image(nsImage: puppet.textureImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            case .video(let url):
                LoopingVideoView(url: url, muted: muted, videoGravity: .resize)
            case .text(let text):
                Text(
                    text.displayString(
                        at: Date(),
                        settings: SceneRenderDebugSettings(
                            showBaseContent: true,
                            showEffectOverlays: true,
                            showParticles: true,
                            showHoverInspector: false,
                            showLayerLab: true,
                            layerLabTargetID: "",
                            layerLabEffectIndex: 0,
                            forceNormalBlend: false,
                            overlayStrength: 1,
                            rayBlur: 0,
                            cursorParallaxStrength: 0,
                            colorAdjustmentStrength: 0,
                            textScale: 1,
                            playbackSpeed: 1,
                            wallpaperProperties: .default,
                            enableDirectMetalShake: true,
                            directMetalAnimationRate: 1,
                            scriptRuntime: nil,
                            effectTimingProfiler: nil,
                            frameTimingProfiler: nil))
                )
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.2))
    }
}

private struct SceneLayerLabTexturePreview: View {
    let image: NSImage?
    let content: SceneEffectTextureContent?

    init(image: NSImage?) {
        self.image = image
        self.content = nil
    }

    init(content: SceneEffectTextureContent?) {
        self.image = nil
        self.content = content
    }
    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else if let content {
                switch content {
                case .image(let image):
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                case .video(let url):
                    LoopingVideoView(url: url, muted: true, videoGravity: .resize)
                case .renderTarget(let target):
                    Image(nsImage: target.sourceImage)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                }
            } else {
                RoundedRectangle(cornerRadius: 10)
                    .fill(.white.opacity(0.06))
                    .overlay(
                        Text("none")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.5))
                    )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.2))
    }
}

extension SceneRenderLayer {
    fileprivate var labSourceImage: NSImage? {
        switch content {
        case .image(let image):
            return image
        case .puppet(let puppet):
            return puppet.textureImage
        case .video, .text:
            return nil
        }
    }
}

struct SceneLayerContentView: View {
    let content: SceneRenderLayer.Content
    let baseMaskImage: NSImage?
    let effects: [SceneEffectInstance]
    let copyBackground: Bool
    let sceneBackgroundColor: Color
    let muted: Bool
    let animationLayers: [SceneObjectAnimationLayer]
    let layerSize: CGSize
    let textLayerScale: CGSize
    let renderScale: CGFloat
    let time: TimeInterval
    let debugSettings: SceneRenderDebugSettings

    var body: some View {
        let videoBackedXRayEffects = effects.filter {
            $0.kind == .xray && $0.textureVideoURL(at: 1) != nil
        }
        let imageBackedEffects = effects.filter {
            !($0.kind == .xray && $0.textureVideoURL(at: 1) != nil)
        }
        let puppetEffects = imageBackedEffects.map { effect in
            ScenePuppetEffectInput(
                kind: puppetEffectKind(for: effect.kind),
                resolveDouble: { keys, fallback, sampleTime, settings in
                    effect.double(keys, fallback: fallback, at: sampleTime, settings: settings)
                })
        }
        let puppetAnimationLayers = animationLayers.map { layer in
            ScenePuppetAnimationLayerInput(
                name: layer.name,
                blend: layer.blend,
                rate: layer.rate,
                visible: layer.visible)
        }

        switch content {
        case .image(let image):
            ZStack {
                if imageBackedEffects.isEmpty && baseMaskImage == nil && copyBackground == false {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                } else {
                    SceneProcessedImageView(
                        image: image,
                        baseMaskImage: baseMaskImage,
                        effects: imageBackedEffects,
                        targetSize: layerSize,
                        time: time,
                        settings: debugSettings,
                        copyBackground: copyBackground,
                        sceneBackgroundColor: sceneBackgroundColor)
                }

                ForEach(Array(videoBackedXRayEffects.enumerated()), id: \.offset) { _, effect in
                    SceneXRayTextureOverlay(
                        effect: effect,
                        layerSize: layerSize,
                        muted: muted,
                        time: time,
                        settings: debugSettings)
                }
            }
        case .puppet(let puppet):
            ZStack {
                if shouldUseImageFallback(for: puppet) {
                    // Temporary containment: keep fallback puppets on direct texture rendering
                    // until shader-runtime texture binding is stabilized.
                    Image(
                        nsImage: NSImage(
                            cgImage: puppet.textureCGImage,
                            size: NSSize(width: layerSize.width, height: layerSize.height))
                    )
                    .resizable()
                    .interpolation(.high)
                } else {
                    ScenePuppetMeshView(
                        content: puppet,
                        effects: puppetEffects,
                        animationLayers: puppetAnimationLayers,
                        layerSize: layerSize,
                        time: time,
                        debugSettings: debugSettings)
                }

                ForEach(Array(videoBackedXRayEffects.enumerated()), id: \.offset) { _, effect in
                    SceneXRayTextureOverlay(
                        effect: effect,
                        layerSize: layerSize,
                        muted: muted,
                        time: time,
                        settings: debugSettings)
                }
            }
        case .video(let url):
            ZStack {
                LoopingVideoView(url: url, muted: muted, videoGravity: .resize)

                ForEach(Array(effects.enumerated()), id: \.offset) { _, effect in
                    if effect.kind == .xray {
                        SceneXRayTextureOverlay(
                            effect: effect,
                            layerSize: layerSize,
                            muted: muted,
                            time: time,
                            settings: debugSettings)
                    }
                }
            }
        case .text(let text):
            Text(text.displayString(at: Date(), settings: debugSettings))
                .font(
                    text.font(
                        renderScale: renderScale,
                        layerScale: textLayerScale,
                        textScale: debugSettings.textScale)
                )
                .foregroundStyle(text.color)
                .multilineTextAlignment(text.textAlignment)
                .lineLimit(text.lineLimit)
                .fixedSize(horizontal: !text.limitWidth, vertical: !text.limitRows)
                .minimumScaleFactor(text.limitWidth || text.limitRows ? 0.25 : 1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: text.alignment)
        }
    }

    private func puppetEffectKind(for kind: SceneEffectKind) -> ScenePuppetEffectKind {
        switch kind {
        case .water:
            return .water
        case .foliage:
            return .foliage
        case .iris:
            return .iris
        default:
            return .other
        }
    }

    private func shouldUseImageFallback(for puppet: ScenePuppetLayerContent) -> Bool {
        let materialPath = puppet.model.materialPath.lowercased()
        if materialPath.contains("lid") || materialPath.contains("eyelid") {
            return false
        }
        return false
    }
}

private struct SceneXRayTextureOverlay: View {
    let effect: SceneEffectInstance
    let layerSize: CGSize
    let muted: Bool
    let time: TimeInterval
    let settings: SceneRenderDebugSettings

    var body: some View {
        guard let targetContent = effect.textureContent(at: 1) else {
            return AnyView(EmptyView())
        }

        let multiply = clamp(
            effect.double(
                ["multiply", "opacity", "strength"], fallback: 1, at: time, settings: settings),
            0,
            1)

        return AnyView(
            SceneEffectTextureView(content: targetContent, muted: muted)
                .frame(width: layerSize.width, height: layerSize.height)
                .mask {
                    SceneXRayMaskView(
                        effect: effect, layerSize: layerSize, time: time, settings: settings)
                }
                .opacity(multiply)
                .allowsHitTesting(false)
        )
    }
}

private struct SceneEffectTextureView: View {
    let content: SceneEffectTextureContent
    let muted: Bool

    var body: some View {
        switch content {
        case .image(let image):
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
        case .video(let url):
            LoopingVideoView(url: url, muted: muted, videoGravity: .resize)
        case .renderTarget(let target):
            Image(nsImage: target.sourceImage)
                .resizable()
                .interpolation(.high)
        }
    }
}

private struct SceneXRayMaskView: View {
    let effect: SceneEffectInstance
    let layerSize: CGSize
    let time: TimeInterval
    let settings: SceneRenderDebugSettings

    var body: some View {
        let size = clamp(
            effect.double(["size", "pointerscale"], fallback: 0.2, at: time, settings: settings), 0,
            1)
        let radius = max(10, max(layerSize.width, layerSize.height) * size * 0.5)
        let pointer = sceneNormalizedPointerPosition()
        let center = CGPoint(
            x: ((pointer.x + 1) * 0.5 * layerSize.width),
            y: ((1 - pointer.y) * 0.5 * layerSize.height))

        Group {
            if let sprite = effect.textureImage(at: 2) {
                Image(nsImage: sprite)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: radius * 2, height: radius * 2)
                    .position(center)
            } else {
                RadialGradient(
                    colors: [.white, .white, .clear],
                    center: .center,
                    startRadius: radius * 0.28,
                    endRadius: radius
                )
                .frame(width: radius * 2, height: radius * 2)
                .position(center)
            }
        }
        .frame(width: layerSize.width, height: layerSize.height)
        .compositingGroup()
        .mask {
            if let opacityMask = effect.primaryMaskImage {
                Image(nsImage: opacityMask)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: layerSize.width, height: layerSize.height)
            } else {
                Rectangle()
                    .fill(.white)
            }
        }
    }
}

struct SceneEffectOverlay: View {
    let effects: [SceneEffectInstance]
    let time: TimeInterval
    let settings: SceneRenderDebugSettings

    var body: some View {
        Canvas { context, size in
            let overlayStart = DispatchTime.now().uptimeNanoseconds
            defer {
                let elapsed = DispatchTime.now().uptimeNanoseconds &- overlayStart
                settings.frameTimingProfiler?.record(
                    stage: "overlay.canvas", elapsedNanoseconds: elapsed)
            }
            for effect in effects {
                let start = DispatchTime.now().uptimeNanoseconds
                switch effect.kind {
                case .vhs:
                    drawScanlines(context: &context, size: size, effect: effect, time: time)
                case .filmGrain:
                    drawGrain(context: &context, size: size, effect: effect, time: time)
                case .godRays, .lightShafts:
                    drawMaskedRays(context: &context, size: size, effect: effect, time: time)
                case .shine, .nitro:
                    drawSweep(context: &context, size: size, effect: effect, time: time)
                default:
                    continue
                }
                let elapsed = DispatchTime.now().uptimeNanoseconds &- start
                settings.effectTimingProfiler?.record(
                    kind: effect.kind, elapsedNanoseconds: elapsed)
            }
        }
        .allowsHitTesting(false)
    }

    private func drawScanlines(
        context: inout GraphicsContext,
        size: CGSize,
        effect: SceneEffectInstance,
        time: TimeInterval
    ) {
        let spacing = max(
            3, effect.double(["spacing", "size"], fallback: 7, at: time, settings: settings))
        let opacity = clamp(
            effect.double(["opacity", "strength"], fallback: 0.07, at: time, settings: settings)
                * settings.overlayStrength,
            0.01,
            0.14)
        let yOffset = (time * effect.double(["speed"], fallback: 24, at: time, settings: settings))
            .truncatingRemainder(dividingBy: spacing)

        var y = CGFloat(yOffset)
        while y < size.height {
            let rect = CGRect(x: 0, y: y, width: size.width, height: 1)
            context.fill(Path(rect), with: .color(.white.opacity(opacity)))
            y += CGFloat(spacing)
        }
    }

    private func drawGrain(
        context: inout GraphicsContext,
        size: CGSize,
        effect: SceneEffectInstance,
        time: TimeInterval
    ) {
        let strength = clamp(
            effect.double(["strength", "opacity"], fallback: 0.06, at: time, settings: settings)
                * settings.overlayStrength,
            0.01,
            0.12)
        let count = Int(max(24, min(110, size.width * size.height / 18_000)))
        let frame = floor(time * 18)

        for index in 0..<count {
            let seed = Double(index) * 31.337 + frame
            let x = unitRandom(seed) * size.width
            let y = unitRandom(seed + 4.1) * size.height
            let side = CGFloat(1 + unitRandom(seed + 8.2) * 2)
            let rect = CGRect(x: x, y: y, width: side, height: side)
            context.fill(Path(rect), with: .color(.white.opacity(strength)))
        }
    }

    private func drawSweep(
        context: inout GraphicsContext,
        size: CGSize,
        effect: SceneEffectInstance,
        time: TimeInterval
    ) {
        let speed = effect.double(["speed"], fallback: 0.18, at: time, settings: settings)
        let strength = clamp(
            effect.double(["strength", "opacity"], fallback: 0.13, at: time, settings: settings)
                * settings.overlayStrength,
            0.02,
            0.22)
        let width = max(80, size.width * 0.18)
        let travel = size.width + width * 2
        let x =
            CGFloat((time * speed * Double(travel)).truncatingRemainder(dividingBy: Double(travel)))
            - width
        let rect = CGRect(x: x, y: -size.height * 0.1, width: width, height: size.height * 1.2)
        let gradient = Gradient(colors: [
            .white.opacity(0),
            .white.opacity(strength),
            .white.opacity(0),
        ])
        context.fill(
            Path(rect),
            with: .linearGradient(
                gradient,
                startPoint: CGPoint(x: rect.minX, y: rect.midY),
                endPoint: CGPoint(x: rect.maxX, y: rect.midY)))
    }

    private func drawMaskedRays(
        context: inout GraphicsContext,
        size: CGSize,
        effect: SceneEffectInstance,
        time: TimeInterval
    ) {
        let intensity = clamp(
            effect.double(
                ["rayintensity", "intensity", "strength", "opacity"],
                fallback: 0.22,
                at: time,
                settings: settings)
                * settings.overlayStrength,
            0,
            1.2)
        guard intensity > 0.001 else { return }

        let rayLength = clamp(
            effect.double(["raylength", "length"], fallback: 0.28, at: time, settings: settings),
            0.02,
            1.0)
        let direction = effect.double(
            ["direction", "angle"], fallback: -.pi / 2, at: time, settings: settings)
        let unit = CGPoint(x: cos(direction), y: -sin(direction))
        let travel = max(size.width, size.height) * CGFloat(rayLength)
        let rect = CGRect(origin: .zero, size: size)

        if !effect.masks.isEmpty {
            for mask in effect.masks {
                let baseSamples = max(3, Int(3 + round(settings.rayBlur * 2)))
                let samples = max(
                    2,
                    Int(
                        (Double(baseSamples) * settings.adaptiveRaySampleScale).rounded(
                            .toNearestOrAwayFromZero)))
                for sample in 0..<samples {
                    let t = samples == 1 ? 0 : Double(sample) / Double(samples - 1)
                    var localContext = context
                    localContext.blendMode = .screen
                    localContext.opacity = intensity * pow(1 - t, 1.55) * 0.06
                    localContext.addFilter(
                        .blur(radius: CGFloat((0.8 + t * 6) * max(0.1, settings.rayBlur))))
                    let offset = travel * CGFloat(t)
                    let target = rect.offsetBy(dx: unit.x * offset, dy: unit.y * offset)
                    localContext.draw(Image(nsImage: mask), in: target)
                }
            }
            return
        }

        let centerVector = effect.vector(
            ["center", "origin"], fallback: [0.5, 0.5], at: time, settings: settings)
        let center = CGPoint(
            x: size.width * CGFloat(centerVector.value(at: 0, fallback: 0.5)),
            y: size.height * CGFloat(1 - centerVector.value(at: 1, fallback: 0.5)))
        let glowRect = CGRect(
            x: center.x - travel,
            y: center.y - travel,
            width: travel * 2,
            height: travel * 2)
        context.fill(
            Path(ellipseIn: glowRect),
            with: .radialGradient(
                Gradient(colors: [
                    .white.opacity(intensity * 0.12),
                    .white.opacity(0),
                ]),
                center: center,
                startRadius: 0,
                endRadius: travel))
    }
}

private func sceneNormalizedPointerPosition() -> CGPoint {
    let location = NSEvent.mouseLocation
    let screen = NSScreen.screens.first { $0.frame.contains(location) } ?? NSScreen.main
    let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1, height: 1)
    let normalizedX = ((location.x - frame.minX) / max(frame.width, 1)) * 2 - 1
    let normalizedY = ((location.y - frame.minY) / max(frame.height, 1)) * 2 - 1
    return CGPoint(x: normalizedX, y: normalizedY)
}

struct SceneParticleSystemView: View {
    let system: SceneParticleSystem
    let canvasSize: CGSize
    let scale: CGFloat
    let time: TimeInterval
    let frameTimingProfiler: SceneFrameTimingProfiler?
    let particleStride: Int

    var body: some View {
        Canvas { context, _ in
            let particlesStart = DispatchTime.now().uptimeNanoseconds
            defer {
                let elapsed = DispatchTime.now().uptimeNanoseconds &- particlesStart
                frameTimingProfiler?.record(stage: "particles.canvas", elapsedNanoseconds: elapsed)
            }
            var index = 0
            let stride = max(1, particleStride)
            while index < system.maxCount {
                let particle = system.snapshot(index: index, time: time, canvasSize: canvasSize)
                guard particle.opacity > 0 else {
                    index += stride
                    continue
                }

                switch system.style {
                case .lightShaft:
                    drawLightShaft(context: &context, particle: particle)
                case .rain:
                    drawRain(context: &context, particle: particle)
                case .splash:
                    drawSplash(context: &context, particle: particle)
                case .droplet:
                    drawDroplet(context: &context, particle: particle)
                case .snow:
                    drawSnow(context: &context, particle: particle)
                case .fog, .smoke:
                    drawFog(context: &context, particle: particle)
                default:
                    if system.renderMode == .trail {
                        drawTrailParticle(context: &context, particle: particle)
                    } else {
                        drawParticle(context: &context, particle: particle)
                    }
                }
                index += stride
            }
        }
        .frame(width: canvasSize.width * scale, height: canvasSize.height * scale)
        .zIndex(system.zIndex)
        .allowsHitTesting(false)
    }

    private func drawParticle(context: inout GraphicsContext, particle: SceneParticleSnapshot) {
        let rect = CGRect(
            x: particle.position.x * scale - particle.size.width * scale / 2,
            y: particle.position.y * scale - particle.size.height * scale / 2,
            width: max(1, particle.size.width * scale),
            height: max(1, particle.size.height * scale))

        if let sprite = system.sprite(for: particle.spriteFrameIndex) {
            var localContext = context
            localContext.opacity = particle.opacity
            localContext.addFilter(.colorMultiply(particle.color))
            if system.additiveBlending {
                localContext.blendMode = .plusLighter
            }
            localContext.translateBy(x: rect.midX, y: rect.midY)
            localContext.rotate(by: particle.rotation)
            localContext.draw(
                Image(nsImage: sprite),
                in: CGRect(x: -rect.width / 2, y: -rect.height / 2, width: rect.width, height: rect.height))
        } else {
            context.fill(
                Path(ellipseIn: rect),
                with: .color(particle.color.opacity(particle.opacity)))
        }
    }

    private func drawTrailParticle(context: inout GraphicsContext, particle: SceneParticleSnapshot) {
        let center = CGPoint(x: particle.position.x * scale, y: particle.position.y * scale)
        let velocityMagnitude = max(1, hypot(particle.velocity.dx, particle.velocity.dy))
        let lengthBoost = clamp(velocityMagnitude * scale * 0.018, 1.4, 5.5)
        let width = max(1.4, particle.size.width * scale * 0.22)
        let height = max(width * 3.5, particle.size.height * scale * lengthBoost)
        let angle = Angle(radians: atan2(particle.velocity.dx, -particle.velocity.dy))
        let rect = CGRect(x: -width / 2, y: -height / 2, width: width, height: height)

        if let sprite = system.sprite(for: particle.spriteFrameIndex) {
            var localContext = context
            localContext.opacity = particle.opacity
            localContext.addFilter(.colorMultiply(particle.color))
            if system.additiveBlending {
                localContext.blendMode = .plusLighter
                localContext.addFilter(.blur(radius: max(0.6, width * 0.18)))
            }
            localContext.translateBy(x: center.x, y: center.y)
            localContext.rotate(by: angle)
            localContext.draw(Image(nsImage: sprite), in: rect)
            return
        }

        if system.additiveBlending {
            let invMagnitude = 1 / max(0.001, velocityMagnitude)
            let direction = CGPoint(
                x: particle.velocity.dx * invMagnitude,
                y: particle.velocity.dy * invMagnitude)
            let head = CGPoint(
                x: center.x + direction.x * height * 0.12,
                y: center.y + direction.y * height * 0.12)
            let tail = CGPoint(
                x: center.x - direction.x * height,
                y: center.y - direction.y * height)
            var streak = Path()
            streak.move(to: tail)
            streak.addLine(to: head)

            var glowContext = context
            glowContext.blendMode = .plusLighter
            glowContext.opacity = particle.opacity * 0.55
            glowContext.addFilter(.blur(radius: max(1.5, width * 0.7)))
            glowContext.stroke(
                streak,
                with: .color(particle.color.opacity(0.85)),
                lineWidth: max(width * 2.8, 3))

            var coreContext = context
            coreContext.blendMode = .plusLighter
            coreContext.opacity = particle.opacity
            coreContext.stroke(
                streak,
                with: .color(.white.opacity(0.9)),
                lineWidth: max(width * 0.65, 1.1))
            return
        }

        var localContext = context
        localContext.opacity = particle.opacity
        localContext.addFilter(.colorMultiply(particle.color))
        if system.additiveBlending {
            localContext.blendMode = .plusLighter
        }
        localContext.translateBy(x: center.x, y: center.y)
        localContext.rotate(by: angle)
        if let sprite = system.sprite(for: particle.spriteFrameIndex) {
            localContext.draw(Image(nsImage: sprite), in: rect)
        } else {
            localContext.fill(
                Path(roundedRect: rect, cornerRadius: width * 0.5),
                with: .color(particle.color.opacity(particle.opacity)))
        }
    }

    private func drawSnow(context: inout GraphicsContext, particle: SceneParticleSnapshot) {
        if let sprite = system.sprite(for: particle.spriteFrameIndex) {
            var localContext = context
            localContext.opacity = particle.opacity
            localContext.addFilter(.colorMultiply(particle.color))
            let rect = CGRect(
                x: particle.position.x * scale - particle.size.width * scale / 2,
                y: particle.position.y * scale - particle.size.height * scale / 2,
                width: max(1, particle.size.width * scale),
                height: max(1, particle.size.height * scale))
            localContext.draw(Image(nsImage: sprite), in: rect)
            return
        }

        let center = CGPoint(x: particle.position.x * scale, y: particle.position.y * scale)
        let velocityMagnitude = hypot(particle.velocity.dx, particle.velocity.dy)
        let flakeRadius = clamp(particle.size.width * scale * 0.22, 0.7, 2.8)
        let tailLength = clamp(velocityMagnitude * scale * 0.008, 1.2, 5.5)
        let tail = CGPoint(x: center.x - tailLength * 0.45, y: center.y - tailLength)

        var streak = Path()
        streak.move(to: center)
        streak.addLine(to: tail)
        context.stroke(
            streak,
            with: .color(particle.color.opacity(particle.opacity * 0.32)),
            lineWidth: max(0.7, flakeRadius * 0.65))

        let rect = CGRect(
            x: center.x - flakeRadius,
            y: center.y - flakeRadius,
            width: flakeRadius * 2,
            height: flakeRadius * 2)
        context.fill(
            Path(ellipseIn: rect),
            with: .color(particle.color.opacity(min(1, particle.opacity * 1.08))))
    }

    private func drawFog(context: inout GraphicsContext, particle: SceneParticleSnapshot) {
        if let sprite = system.sprite(for: particle.spriteFrameIndex) {
            let width = max(16, particle.size.width * scale)
            let height = max(10, particle.size.height * scale * 0.62)
            let rect = CGRect(
                x: particle.position.x * scale - width / 2,
                y: particle.position.y * scale - height / 2,
                width: width,
                height: height)
            var localContext = context
            localContext.opacity = particle.opacity
            localContext.addFilter(.colorMultiply(particle.color))
            localContext.addFilter(.blur(radius: max(1, width * 0.025)))
            localContext.draw(Image(nsImage: sprite), in: rect)
            return
        }

        let width = max(8, particle.size.width * scale * 0.7)
        let height = max(4, particle.size.height * scale * 0.35)
        let rect = CGRect(
            x: particle.position.x * scale - width / 2,
            y: particle.position.y * scale - height / 2,
            width: width,
            height: height)
        var localContext = context
        localContext.addFilter(.blur(radius: max(1, width * 0.08)))
        localContext.fill(
            Path(ellipseIn: rect),
            with: .color(particle.color.opacity(particle.opacity * 0.1)))
    }

    private func drawRain(context: inout GraphicsContext, particle: SceneParticleSnapshot) {
        if let sprite = system.sprite(for: particle.spriteFrameIndex) {
            let center = CGPoint(x: particle.position.x * scale, y: particle.position.y * scale)
            let velocityMagnitude = hypot(particle.velocity.dx, particle.velocity.dy)
            let width = clamp(particle.size.width * scale * 0.05, 0.75, 4.2)
            let height = clamp(
                max(width * 2.2, velocityMagnitude * scale * 0.02),
                8 * scale,
                64 * scale)
            let angle = atan2(particle.velocity.dx, -particle.velocity.dy)

            var localContext = context
            localContext.opacity = particle.opacity
            localContext.translateBy(x: center.x, y: center.y)
            localContext.rotate(by: .radians(angle))
            localContext.draw(
                Image(nsImage: sprite),
                in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
            return
        }

        var path = Path()
        let start = CGPoint(x: particle.position.x * scale, y: particle.position.y * scale)
        let unscaledLength = clamp(
            max(
                particle.size.height * 0.7,
                hypot(particle.velocity.dx, particle.velocity.dy) * 0.035),
            10,
            82)
        let fallbackSlant = -unscaledLength * 0.16
        let unscaledSlant = clamp(
            abs(particle.velocity.dx) > 0.001
                ? -particle.velocity.dx * 0.025
                : fallbackSlant,
            -22,
            22)
        let end = CGPoint(
            x: start.x + unscaledSlant * scale,
            y: start.y + unscaledLength * scale)
        let lineWidth = clamp(particle.size.width * 0.025 * scale, 0.65, 2.8)
        path.move(to: start)
        path.addLine(to: end)
        context.stroke(
            path,
            with: .color(particle.color.opacity(particle.opacity * 0.78)),
            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
    }

    private func drawSplash(context: inout GraphicsContext, particle: SceneParticleSnapshot) {
        if let sprite = system.sprite(for: particle.spriteFrameIndex) {
            let width = clamp(particle.size.width * scale * 0.22, 2.5, 22)
            let height = clamp(particle.size.height * scale * 0.38, 1.5, 12)
            let rect = CGRect(
                x: particle.position.x * scale - width / 2,
                y: particle.position.y * scale - height / 2,
                width: width,
                height: height)
            var localContext = context
            localContext.opacity = particle.opacity
            localContext.draw(Image(nsImage: sprite), in: rect)
            return
        }

        let width = max(4, particle.size.width * scale)
        let height = max(2, particle.size.height * scale)
        let rect = CGRect(
            x: particle.position.x * scale - width / 2,
            y: particle.position.y * scale - height / 2,
            width: width,
            height: height)
        let path = Path(ellipseIn: rect)
        context.fill(path, with: .color(particle.color.opacity(particle.opacity * 0.08)))
        context.stroke(
            path,
            with: .color(particle.color.opacity(particle.opacity * 0.82)),
            lineWidth: max(1, 1.2 * scale))
    }

    private func drawDroplet(context: inout GraphicsContext, particle: SceneParticleSnapshot) {
        var path = Path()
        let start = CGPoint(x: particle.position.x * scale, y: particle.position.y * scale)
        let end = CGPoint(
            x: (particle.position.x - particle.velocity.dx * 0.035) * scale,
            y: (particle.position.y - particle.velocity.dy * 0.035) * scale)
        path.move(to: start)
        path.addLine(to: end)
        context.stroke(
            path,
            with: .color(particle.color.opacity(particle.opacity)),
            lineWidth: max(1, particle.size.width * 0.45 * scale))
    }

    private func drawLightShaft(context: inout GraphicsContext, particle: SceneParticleSnapshot) {
        let center = CGPoint(x: particle.position.x * scale, y: particle.position.y * scale)
        let rawSize = max(particle.size.width, particle.size.height) * scale
        let maxLength = max(220 * scale, max(canvasSize.width, canvasSize.height) * scale * 1.35)
        let length = clamp(rawSize * 1.15, 180 * scale, maxLength)
        let width = clamp(rawSize * 0.11, 28 * scale, 115 * scale)
        let velocityAngle: Double? = {
            let dx = Double(particle.velocity.dx)
            let dy = Double(particle.velocity.dy)
            guard abs(dx) > 0.001 || abs(dy) > 0.001 else { return nil }
            return atan2(dx, dy)
        }()
        let angle = velocityAngle ?? -0.35
        let axis = CGPoint(x: CGFloat(sin(angle)), y: CGFloat(cos(angle)))
        let halfLength = length / 2
        let start = CGPoint(
            x: center.x - axis.x * halfLength,
            y: center.y - axis.y * halfLength)
        let end = CGPoint(
            x: center.x + axis.x * halfLength,
            y: center.y + axis.y * halfLength)
        var path = Path()
        path.move(to: start)
        path.addLine(to: end)

        let baseOpacity = clamp(particle.opacity, 0.025, 0.22)
        let gradient = Gradient(colors: [
            particle.color.opacity(0),
            particle.color.opacity(baseOpacity * 0.48),
            particle.color.opacity(0),
        ])

        var glowContext = context
        glowContext.blendMode = .plusLighter
        glowContext.addFilter(.blur(radius: max(8, width * 0.38)))
        glowContext.stroke(
            path,
            with: .linearGradient(gradient, startPoint: start, endPoint: end),
            style: StrokeStyle(lineWidth: width, lineCap: .round))

        var coreContext = context
        coreContext.blendMode = .plusLighter
        coreContext.addFilter(.blur(radius: max(2, width * 0.12)))
        coreContext.stroke(
            path,
            with: .linearGradient(
                Gradient(colors: [
                    particle.color.opacity(0),
                    particle.color.opacity(baseOpacity * 0.26),
                    particle.color.opacity(0),
                ]),
                startPoint: start,
                endPoint: end),
            style: StrokeStyle(lineWidth: max(2, width * 0.28), lineCap: .round))
    }
}
