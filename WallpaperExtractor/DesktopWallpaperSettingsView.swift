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
    @AppStorage("sceneRenderWallpaperSchemeColor") private var wallpaperSchemeColorRaw = "0.12 0.08 1.0"
    @AppStorage("sceneRenderWallpaperScaleMode") private var wallpaperScaleModeRaw =
        SceneWallpaperScaleMode.cover.rawValue
    @AppStorage("sceneRenderWallpaperPosition") private var wallpaperPosition = 50.0
    @AppStorage("sceneRenderWallpaperFlipHorizontally") private var wallpaperFlipHorizontally = false
    @AppStorage("sceneRenderWallpaperImageFilter") private var wallpaperImageFilterRaw =
        SceneWallpaperImageFilter.none.rawValue
    @AppStorage("sceneRenderWallpaperShowColorOptions") private var wallpaperShowColorOptions = false
    @AppStorage("sceneRenderTextureSelectionMode") private var textureSelectionModeRaw =
        SceneTextureSelectionMode.automatic.rawValue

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

            ScrollView {
                generalSettings
                    .padding(.top, 8)
                    .padding(.horizontal, 2)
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

            SceneWallpaperPropertiesSection(
                schemeColor: wallpaperSchemeColorBinding,
                playbackSpeed: $playbackSpeed,
                scaleMode: wallpaperScaleModeBinding,
                position: $wallpaperPosition,
                flipHorizontally: $wallpaperFlipHorizontally,
                imageFilter: wallpaperImageFilterBinding,
                showColorOptions: $wallpaperShowColorOptions,
                runtime: sceneScriptRuntime)

            Divider()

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
                    title: "Text size",
                    value: $textScale,
                    range: 0.5...3,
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

    private var textureSelectionModeBinding: Binding<SceneTextureSelectionMode> {
        Binding(
            get: {
                SceneTextureSelectionMode(rawValue: textureSelectionModeRaw) ?? .automatic
            },
            set: { textureSelectionModeRaw = $0.rawValue })
    }

    private var wallpaperScaleMode: SceneWallpaperScaleMode {
        (SceneWallpaperScaleMode(rawValue: wallpaperScaleModeRaw) ?? .cover).normalizedForDisplay
    }

    private var wallpaperScaleModeBinding: Binding<SceneWallpaperScaleMode> {
        Binding(
            get: { wallpaperScaleMode },
            set: { wallpaperScaleModeRaw = $0.rawValue })
    }

    private var wallpaperImageFilter: SceneWallpaperImageFilter {
        SceneWallpaperImageFilter(rawValue: wallpaperImageFilterRaw) ?? .none
    }

    private var wallpaperImageFilterBinding: Binding<SceneWallpaperImageFilter> {
        Binding(
            get: { wallpaperImageFilter },
            set: { wallpaperImageFilterRaw = $0.rawValue })
    }

    private var wallpaperSchemeColorBinding: Binding<Color> {
        Binding(
            get: { desktopSceneColor(from: wallpaperSchemeColorRaw) },
            set: { wallpaperSchemeColorRaw = desktopSceneColorString(from: $0) })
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
        wallpaperSchemeColorRaw = "0.12 0.08 1.0"
        wallpaperScaleModeRaw = SceneWallpaperScaleMode.cover.rawValue
        wallpaperPosition = 50
        wallpaperFlipHorizontally = false
        wallpaperImageFilterRaw = SceneWallpaperImageFilter.none.rawValue
        wallpaperShowColorOptions = false
        textureSelectionModeRaw = SceneTextureSelectionMode.automatic.rawValue
    }
}

private func desktopSceneColor(from value: String) -> Color {
    let components = value
        .split { $0 == " " || $0 == "\t" || $0 == "," }
        .compactMap { Double($0) }
    guard components.count >= 3 else {
        return Color(red: 0.12, green: 0.08, blue: 1.0)
    }
    return Color(
        red: clamp(components[0], 0, 1),
        green: clamp(components[1], 0, 1),
        blue: clamp(components[2], 0, 1))
}

private func desktopSceneColorString(from color: Color) -> String {
    let nsColor = NSColor(color).usingColorSpace(.deviceRGB) ?? NSColor(
        red: 0.12,
        green: 0.08,
        blue: 1.0,
        alpha: 1)
    return String(
        format: "%.6f %.6f %.6f",
        Double(nsColor.redComponent),
        Double(nsColor.greenComponent),
        Double(nsColor.blueComponent))
}
