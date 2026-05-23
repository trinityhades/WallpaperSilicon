import SwiftUI

struct DesktopWallpaperSettingsView: View {
    @Binding var isPresented: Bool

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
    @AppStorage("sceneRenderTextureSelectionMode") private var textureSelectionModeRaw =
        SceneTextureSelectionMode.automatic.rawValue

    @ObservedObject private var desktopPlayer = WallpaperDesktopPlayer.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Wallpaper Settings")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Done") { isPresented = false }
            }

            Text("These controls apply to Set Wallpaper mode. Scene sidebar, Layer Lab, and Hover Inspector are always hidden on the desktop wallpaper.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            Toggle("Show base content", isOn: $showBaseContent)
            Toggle("Show effect overlays", isOn: $showEffectOverlays)
            Toggle("Show particles", isOn: $showParticles)
            Toggle("Force normal blend", isOn: $forceNormalBlend)

            Picker("Texture selection", selection: textureSelectionModeBinding) {
                ForEach(SceneTextureSelectionMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.menu)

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

            SceneDebugSliderRow(
                title: "Playback speed",
                value: $playbackSpeed,
                range: 0...3,
                format: "%.2f")

            SceneDebugSliderRow(
                title: "Wallpaper FPS cap",
                value: $wallpaperFPS,
                range: 12...60,
                format: "%.0f")

            Divider()

            HStack {
                if desktopPlayer.isActive {
                    Text("Wallpaper is active")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Wallpaper is not active")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Stop Wallpaper") {
                    desktopPlayer.stop()
                }
                .disabled(!desktopPlayer.isActive)
            }
        }
        .padding(16)
        .frame(minWidth: 430, idealWidth: 460)
    }

    private var textureSelectionModeBinding: Binding<SceneTextureSelectionMode> {
        Binding(
            get: {
                SceneTextureSelectionMode(rawValue: textureSelectionModeRaw) ?? .automatic
            },
            set: { textureSelectionModeRaw = $0.rawValue })
    }
}
