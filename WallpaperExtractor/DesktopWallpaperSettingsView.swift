import AppKit
import SwiftUI

struct DesktopWallpaperSettingsView: View {
    @Binding var isPresented: Bool

    var body: some View {
        DesktopWallpaperControlPanel(placement: .sheet) {
            isPresented = false
        }
        .padding(16)
        .frame(minWidth: 430, idealWidth: 460)
    }
}

struct DesktopWallpaperMenuBarView: View {
    var body: some View {
        DesktopWallpaperControlPanel(placement: .menuBar) {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        }
        .padding(8)
        .frame(width: 360)
    }
}

private struct DesktopWallpaperControlPanel: View {
    enum Placement {
        case sheet
        case menuBar
    }

    let placement: Placement
    let primaryAction: () -> Void

    @AppStorage("sceneRenderShowBaseContent") private var showBaseContent = true
    @AppStorage("sceneRenderShowEffectOverlays") private var showEffectOverlays = true
    @AppStorage("sceneRenderShowParticles") private var showParticles = true
    @AppStorage("sceneRenderForceNormalBlend") private var forceNormalBlend = false
    @AppStorage("sceneRenderOverlayStrength") private var overlayStrength = 0.4
    @AppStorage("sceneRenderRayBlur") private var rayBlur = 0.5
    @AppStorage("sceneRenderCursorParallaxStrength") private var cursorParallaxStrength = 1.0
    @AppStorage("sceneRenderColorAdjustmentStrength") private var colorAdjustmentStrength = 0.35
    @AppStorage("sceneRenderTextScale") private var textScale = 1.0
    @AppStorage("sceneRenderPlaybackSpeed") private var playbackSpeed = 1.0
    @AppStorage("sceneRenderWallpaperFPS") private var wallpaperFPS = 20.0
    @AppStorage("sceneRenderWallpaperScaleMode") private var wallpaperScaleModeRaw =
        SceneWallpaperScaleMode.fit.rawValue
    @AppStorage("sceneRenderTextureSelectionMode") private var textureSelectionModeRaw =
        SceneTextureSelectionMode.automatic.rawValue
    @AppStorage("sceneRenderWallpaperOffsetX") private var wallpaperOffsetX = 0.0
    @AppStorage("sceneRenderWallpaperOffsetY") private var wallpaperOffsetY = 0.0

    @ObservedObject private var desktopPlayer = WallpaperDesktopPlayer.shared
    @ObservedObject private var sceneScriptRuntime: SceneScriptRuntime

    init(placement: Placement, primaryAction: @escaping () -> Void) {
        self.placement = placement
        self.primaryAction = primaryAction
        _sceneScriptRuntime = ObservedObject(
            wrappedValue: WallpaperDesktopPlayer.shared.sceneScriptRuntime)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            TabView {
                ScrollView {
                    generalSettings
                        .padding(.top, 8)
                        .padding(.horizontal, 2)
                }
                .tabItem {
                    Label("Display", systemImage: "display")
                }

                ScrollView {
                    sceneSettings
                        .padding(.top, 8)
                        .padding(.horizontal, 2)
                }
                .tabItem {
                    Label("Scene", systemImage: "slider.horizontal.3")
                }
            }
            .frame(minHeight: placement == .menuBar ? 520 : 560)
        }
    }

    

    private var generalSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            if placement == .sheet {
                Text("These controls apply to Set Wallpaper mode. Scene sidebar, Layer Lab, and Hover Inspector are always hidden on the desktop wallpaper.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                qualityPresetButton(
                    "Performance",
                    systemImage: "speedometer",
                    overlayStrength: 0.25,
                    rayBlur: 0.25,
                    particles: false,
                    fps: 20)
                qualityPresetButton(
                    "Balanced",
                    systemImage: "dial.medium",
                    overlayStrength: 0.4,
                    rayBlur: 0.5,
                    particles: true,
                    fps: 30)
                qualityPresetButton(
                    "Quality",
                    systemImage: "sparkles",
                    overlayStrength: 0.65,
                    rayBlur: 0.75,
                    particles: true,
                    fps: 45)
            }

            Divider()

            compactToggleGrid

            Picker("Scene scale", selection: wallpaperScaleModeBinding) {
                ForEach(SceneWallpaperScaleMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Text(wallpaperScaleMode.detail)
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Texture", selection: textureSelectionModeBinding) {
                ForEach(SceneTextureSelectionMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.menu)

            VStack(alignment: .leading, spacing: 12) {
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

                // Recenter offsets for Fill/Stretch modes
                VStack(alignment: .leading, spacing: 8) {
                    Text("Recenter (Fill & Stretch)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    HStack {
                        Text("X")
                            .frame(width: 18, alignment: .leading)
                        Slider(value: $wallpaperOffsetX, in: -1...1)
                        Text(String(format: "%+.2f", wallpaperOffsetX))
                            .frame(width: 56, alignment: .trailing)
                    }

                    HStack {
                        Text("Y")
                            .frame(width: 18, alignment: .leading)
                        Slider(value: $wallpaperOffsetY, in: -1...1)
                        Text(String(format: "%+.2f", wallpaperOffsetY))
                            .frame(width: 56, alignment: .trailing)
                    }
                }

                SceneDebugSliderRow(
                    title: "Playback speed",
                    value: $playbackSpeed,
                    range: 0...3,
                    format: "%.2f")

                SceneDebugSliderRow(
                    title: "FPS cap",
                    value: $wallpaperFPS,
                    range: 12...60,
                    format: "%.0f")
            }

            Divider()

            HStack {
                Button {
                    resetSettings()
                } label: {
                    Label("Reset", systemImage: "arrow.counterclockwise")
                }
                Spacer()
                if placement == .menuBar {
                    Button {
                        primaryAction()
                    } label: {
                        Label("Open App", systemImage: "macwindow")
                    }
                }
                Button(role: .destructive) {
                    desktopPlayer.stop()
                } label: {
                    Label("Stop", systemImage: "stop.circle")
                }
                .disabled(!desktopPlayer.isActive)
            }
        }
    }

    @ViewBuilder
    private var sceneSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            if sceneScriptRuntime.controls.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Label("No SceneScript controls", systemImage: "slider.horizontal.below.rectangle")
                        .font(.headline)
                    Text("Scene controls appear here after a scene wallpaper with editable script properties is active.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack {
                    Label(
                        "Scene Scripts (\(sceneScriptRuntime.controls.count))",
                        systemImage: "curlybraces")
                    Spacer()
                    Button("Reset") {
                        sceneScriptRuntime.resetControlValues()
                    }
                    .controlSize(.small)
                }

                Toggle("Enable SceneScript values", isOn: $sceneScriptRuntime.enabled)

                SceneAudioMeterView(levels: sceneScriptRuntime.audioBands)

                ForEach(sceneScriptRuntime.controls) { control in
                    SceneScriptControlGroupView(
                        control: control,
                        runtime: sceneScriptRuntime)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: desktopPlayer.isActive ? "display" : "display.trianglebadge.exclamationmark")
                .font(.system(size: 20, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(desktopPlayer.isActive ? .green : .secondary)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(placement == .sheet ? "Wallpaper Settings" : "Desktop Wallpaper")
                    .font(.headline)
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if placement == .sheet {
                Button("Done", action: primaryAction)
            }
        }
    }

    private var statusText: String {
        guard desktopPlayer.isActive else {
            return "No wallpaper is currently active"
        }
        guard let project = desktopPlayer.activeProject else {
            return "Wallpaper is active"
        }
        return "\(project.title) · \(project.kind.displayName)"
    }

    private var compactToggleGrid: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                Toggle("Base", isOn: $showBaseContent)
                Toggle("Effects", isOn: $showEffectOverlays)
            }
            GridRow {
                Toggle("Particles", isOn: $showParticles)
                Toggle("Normal blend", isOn: $forceNormalBlend)
            }
        }
    }

    private var textureSelectionModeBinding: Binding<SceneTextureSelectionMode> {
        Binding(
            get: {
                SceneTextureSelectionMode(rawValue: textureSelectionModeRaw) ?? .automatic
            },
            set: { textureSelectionModeRaw = $0.rawValue })
    }

    private var wallpaperScaleMode: SceneWallpaperScaleMode {
        SceneWallpaperScaleMode(rawValue: wallpaperScaleModeRaw) ?? .fit
    }

    private var wallpaperScaleModeBinding: Binding<SceneWallpaperScaleMode> {
        Binding(
            get: { wallpaperScaleMode },
            set: { wallpaperScaleModeRaw = $0.rawValue })
    }

    private func qualityPresetButton(
        _ title: String,
        systemImage: String,
        overlayStrength: Double,
        rayBlur: Double,
        particles: Bool,
        fps: Double
    ) -> some View {
        Button {
            self.overlayStrength = overlayStrength
            self.rayBlur = rayBlur
            showParticles = particles
            wallpaperFPS = fps
        } label: {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity)
        }
        .controlSize(.small)
    }

    private func resetSettings() {
        showBaseContent = true
        showEffectOverlays = true
        showParticles = true
        forceNormalBlend = false
        overlayStrength = 0.4
        rayBlur = 0.5
        cursorParallaxStrength = 1.0
        colorAdjustmentStrength = 0.35
        textScale = 1.0
        playbackSpeed = 1.0
        wallpaperFPS = 20.0
        wallpaperScaleModeRaw = SceneWallpaperScaleMode.fit.rawValue
        textureSelectionModeRaw = SceneTextureSelectionMode.automatic.rawValue
    }
}
