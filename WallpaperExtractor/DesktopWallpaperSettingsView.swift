import AppKit
import SwiftUI
import UniformTypeIdentifiers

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
    @ObservedObject private var desktopPlayer = WallpaperDesktopPlayer.shared
    @ObservedObject private var playlistPlayback = PlaylistPlaybackCoordinator.shared
    @AppStorage("wallpaperPlayerMuted") private var muted = false

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Wallpaper Silicon")
                        .font(.headline)
                    Text(desktopPlayer.activeProject?.title ?? "No wallpaper is active")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Circle()
                    .fill(desktopPlayer.isActive ? Color.green : Color.secondary)
                    .frame(width: 9, height: 9)
            }

            HStack(spacing: 8) {
                Button { playlistPlayback.previous() } label: {
                    Image(systemName: "backward.fill")
                }
                .disabled(playlistPlayback.activePlaylistID == nil)
                Button { playlistPlayback.next() } label: {
                    Image(systemName: "forward.fill")
                }
                .disabled(playlistPlayback.activePlaylistID == nil)
                Button { muted.toggle() } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                Spacer()
                Button(desktopPlayer.isActive ? "Stop" : "Open Library") {
                    if desktopPlayer.isActive {
                        desktopPlayer.stop()
                    } else {
                        openMainWindow()
                    }
                }
                if desktopPlayer.isActive {
                    Button("Open Library") { openMainWindow() }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Divider()

            DesktopWallpaperControlPanel(placement: .menuBar) {
                openMainWindow()
            }
        }
        .padding(8)
        .frame(width: 360)
    }

    private func openMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
    }
}

private struct DesktopWallpaperControlPanel: View {
    enum Placement {
        case sheet
        case menuBar
    }

    let placement: Placement
    let primaryAction: () -> Void

    @State private var selectedScreenIndex: Int? = nil // nil == Both/Mirrored

    private var selectedDisplayID: String? {
        guard let idx = selectedScreenIndex, idx >= 0, idx < NSScreen.screens.count else { return nil }
        return WallpaperDisplayAssignments.shared.id(for: NSScreen.screens[idx])
    }

    private func colorBindingFromStringBinding(_ b: Binding<String>) -> Binding<Color> {
        Binding(
            get: { desktopSceneColor(from: b.wrappedValue) },
            set: { new in b.wrappedValue = desktopSceneColorString(from: new) }
        )
    }

    private func boolBindingForSelected(_ key: String, global: Binding<Bool>) -> Binding<Bool> {
        Binding(
            get: { selectedDisplayID.flatMap { WallpaperDisplaySettings.shared.bool(forKey: key, displayID: $0) } ?? global.wrappedValue },
            set: { new in
                if let id = selectedDisplayID {
                    WallpaperDisplaySettings.shared.setBool(new, forKey: key, displayID: id)
                } else {
                    global.wrappedValue = new
                }
            })
    }

    private func doubleBindingForSelected(_ key: String, global: Binding<Double>) -> Binding<Double> {
        Binding(
            get: { selectedDisplayID.flatMap { WallpaperDisplaySettings.shared.double(forKey: key, displayID: $0) } ?? global.wrappedValue },
            set: { new in
                if let id = selectedDisplayID {
                    WallpaperDisplaySettings.shared.setDouble(new, forKey: key, displayID: id)
                } else {
                    global.wrappedValue = new
                }
            })
    }

    private func stringBindingForSelected(_ key: String, global: Binding<String>) -> Binding<String> {
        Binding(
            get: { selectedDisplayID.flatMap { WallpaperDisplaySettings.shared.string(forKey: key, displayID: $0) } ?? global.wrappedValue },
            set: { new in
                if let id = selectedDisplayID {
                    WallpaperDisplaySettings.shared.setString(new, forKey: key, displayID: id)
                } else {
                    global.wrappedValue = new
                }
            })
    }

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
    @AppStorage("sceneRenderWallpaperFPS") private var wallpaperFPS = 60.0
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
    @ObservedObject private var playbackPolicy = WallpaperPlaybackPolicyController.shared
    @StateObject private var steamManager = SteamCMDManager()
    @State private var showAssignPopover = false
    @EnvironmentObject private var extractor: PackageExtractor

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
        // Assign popover presented from the Assign button in the header.
    }

    private var generalSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            if placement == .sheet {
                Text("These controls apply to Set Wallpaper mode. Scene sidebar, Layer Lab, and Hover Inspector are always hidden on the desktop wallpaper.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Picker("Performance", selection: $playbackPolicy.policy) {
                    ForEach(WallpaperPerformancePolicy.allCases) { policy in
                        Text(policy.title).tag(policy)
                    }
                }
                .pickerStyle(.segmented)
                Text(playbackPolicy.policy.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(playbackPolicy.budget.isSuspended
                    ? "Playback is paused while the display is unavailable."
                    : "Current target: \(playbackPolicy.budget.framesPerSecond) fps at \(Int(playbackPolicy.budget.resolutionScale * 100))% effect resolution")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Divider()

            SceneWallpaperPropertiesSection(
                schemeColor: colorBindingFromStringBinding(stringBindingForSelected("sceneRenderWallpaperSchemeColor", global: $wallpaperSchemeColorRaw)),
                playbackSpeed: doubleBindingForSelected("sceneRenderPlaybackSpeed", global: $playbackSpeed),
                scaleMode: Binding(
                    get: {
                        let raw = selectedDisplayID.flatMap { WallpaperDisplaySettings.shared.string(forKey: "sceneRenderWallpaperScaleMode", displayID: $0) } ?? wallpaperScaleModeRaw
                        return (SceneWallpaperScaleMode(rawValue: raw) ?? .cover).normalizedForDisplay
                    },
                    set: { (new: SceneWallpaperScaleMode) in
                        if let id = selectedDisplayID {
                            WallpaperDisplaySettings.shared.setString(new.rawValue, forKey: "sceneRenderWallpaperScaleMode", displayID: id)
                        } else {
                                wallpaperScaleModeRaw = new.rawValue
                        }
                    }),
                position: doubleBindingForSelected("sceneRenderWallpaperPosition", global: $wallpaperPosition),
                flipHorizontally: boolBindingForSelected("sceneRenderWallpaperFlipHorizontally", global: $wallpaperFlipHorizontally),
                imageFilter: Binding(
                    get: {
                        let raw = selectedDisplayID.flatMap { WallpaperDisplaySettings.shared.string(forKey: "sceneRenderWallpaperImageFilter", displayID: $0) } ?? wallpaperImageFilterRaw
                        return SceneWallpaperImageFilter(rawValue: raw) ?? .none
                    },
                    set: { (new: SceneWallpaperImageFilter) in
                        if let id = selectedDisplayID {
                            WallpaperDisplaySettings.shared.setString(new.rawValue, forKey: "sceneRenderWallpaperImageFilter", displayID: id)
                        } else {
                            wallpaperImageFilterRaw = new.rawValue
                        }
                    }),
                showColorOptions: boolBindingForSelected("sceneRenderWallpaperShowColorOptions", global: $wallpaperShowColorOptions),
                runtime: sceneScriptRuntime)

            Divider()

            DisclosureGroup("Advanced Renderer Controls") {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Texture", selection: Binding(
                        get: {
                            let raw = selectedDisplayID.flatMap { WallpaperDisplaySettings.shared.string(forKey: "sceneRenderTextureSelectionMode", displayID: $0) } ?? textureSelectionModeRaw
                            return SceneTextureSelectionMode(rawValue: raw) ?? .automatic
                        },
                        set: { (new: SceneTextureSelectionMode) in
                            if let id = selectedDisplayID {
                                WallpaperDisplaySettings.shared.setString(new.rawValue, forKey: "sceneRenderTextureSelectionMode", displayID: id)
                            } else {
                                textureSelectionModeRaw = new.rawValue
                            }
                        })) {
                        ForEach(SceneTextureSelectionMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.menu)

                SceneDebugSliderRow(
                    title: "Overlay strength",
                    value: doubleBindingForSelected("sceneRenderOverlayStrength", global: $overlayStrength),
                    range: 0...1,
                    format: "%.2f")

                SceneDebugSliderRow(
                    title: "Ray blur",
                    value: doubleBindingForSelected("sceneRenderRayBlur", global: $rayBlur),
                    range: 0...1,
                    format: "%.2f")

                SceneDebugSliderRow(
                    title: "Cursor parallax",
                    value: doubleBindingForSelected("sceneRenderCursorParallaxStrength", global: $cursorParallaxStrength),
                    range: 0...2,
                    format: "%.2f")

                SceneDebugSliderRow(
                    title: "Color adjustments",
                    value: doubleBindingForSelected("sceneRenderColorAdjustmentStrength", global: $colorAdjustmentStrength),
                    range: 0...1,
                    format: "%.2f")

                SceneDebugSliderRow(
                    title: "Text size",
                    value: doubleBindingForSelected("sceneRenderTextScale", global: $textScale),
                    range: 0.5...3,
                    format: "%.2f")

                SceneDebugSliderRow(
                    title: "FPS cap",
                    value: doubleBindingForSelected("sceneRenderWallpaperFPS", global: $wallpaperFPS),
                    range: 12...60,
                    format: "%.0f")
                }
                .padding(.top, 8)
            }

            Divider()

            HStack {
                Button {
                    self.resetSettings()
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

            VStack(alignment: .leading, spacing: 6) {
                // Monitor selector: "Both" (nil) + one button per physical screen
                HStack(spacing: 8) {
                    Button(action: {
                        print("[DesktopWallpaperSettings] selectedScreenIndex -> nil (Both)")
                        selectedScreenIndex = nil
                    }) {
                        Text("Both")
                            .font(.subheadline)
                            .padding(6)
                            .background(selectedScreenIndex == nil ? Color.accentColor.opacity(0.14) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(BorderlessButtonStyle())
                    .contentShape(Rectangle())

                    ForEach(Array(NSScreen.screens.enumerated()), id: \.0) { idx, screen in
                        let title = "Display \(idx + 1)"
                        Button(action: {
                            print("[DesktopWallpaperSettings] selectedScreenIndex -> \(idx) for screen id=\(WallpaperDisplayAssignments.shared.id(for: screen))")
                            selectedScreenIndex = idx
                        }) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title)
                                    .font(.subheadline)
                                Text("\(Int(screen.frame.width))×\(Int(screen.frame.height))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(6)
                            .background(selectedScreenIndex == idx ? Color.accentColor.opacity(0.14) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(BorderlessButtonStyle())
                        .contentShape(Rectangle())
                    }
                }

                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            // Debug: show current assignments for quick verification
            HStack(spacing: 8) {
                Text("Assignments:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                let assigns = WallpaperDisplayAssignments.shared.allAssignments()
                if assigns.isEmpty {
                    Text("(none)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(assigns.keys), id: \.self) { key in
                                Text("\(key)")
                                    .font(.caption2)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 4)
                                    .background(Color.brandSurface(ColorScheme.light).opacity(0.6))
                                    .cornerRadius(6)
                            }
                        }
                    }
                    .frame(maxWidth: 420)
                }

                // Assign button should be visible in both sheet and menu-bar placements.
                if placement == .menuBar {
                    Button(action: {
                        print("[DesktopWallpaperSettings] Assign (menu) tapped; selectedScreenIndex=\(String(describing: selectedScreenIndex))")
                        showAssignPopover.toggle()
                    }) {
                        Image(systemName: "tray.and.arrow.down")
                            .font(.subheadline)
                            .padding(6)
                            .background(selectedDisplayID == nil ? Color.clear : Color.accentColor.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(BorderlessButtonStyle())
                    .disabled(selectedDisplayID == nil)
                    .contentShape(Rectangle())
                    .popover(isPresented: $showAssignPopover, arrowEdge: .bottom) {
                        let screenToAssign: NSScreen? = {
                            guard let idx = selectedScreenIndex, idx >= 0, idx < NSScreen.screens.count else { return nil }
                            return NSScreen.screens[idx]
                        }()
                        let popoverSize = placement == .menuBar ? CGSize(width: 520, height: 420) : CGSize(width: 760, height: 520)
                        WorkshopManagerView(
                            steamManager: steamManager,
                            compact: true,
                            onClose: { showAssignPopover = false },
                            assignScreen: screenToAssign
                        )
                        .environmentObject(extractor)
                        .frame(width: popoverSize.width, height: popoverSize.height)
                    }
                }
            }
            Spacer()

            if placement == .sheet {
                HStack(spacing: 8) {
                    Button(action: {
                        print("[DesktopWallpaperSettings] Assign button tapped; selectedScreenIndex=\(String(describing: selectedScreenIndex))")
                        showAssignPopover.toggle()
                    }) {
                        Label("Assign", systemImage: "tray.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                    .disabled(selectedDisplayID == nil)
                    .popover(isPresented: $showAssignPopover, arrowEdge: .bottom) {
                        // Compute the actual NSScreen to assign (nil shouldn't happen because button is disabled)
                        let screenToAssign: NSScreen? = {
                            guard let idx = selectedScreenIndex, idx >= 0, idx < NSScreen.screens.count else { return nil }
                            return NSScreen.screens[idx]
                        }()
                        let popoverSize = placement == .menuBar ? CGSize(width: 520, height: 420) : CGSize(width: 760, height: 520)
                        WorkshopManagerView(
                            steamManager: steamManager,
                            compact: true,
                            onClose: { showAssignPopover = false },
                            assignScreen: screenToAssign
                        )
                        .environmentObject(extractor)
                        .frame(width: popoverSize.width, height: popoverSize.height)
                    }

                    Button("Done", action: primaryAction)
                }
                .controlSize(.small)
            }
        }
    }

    // Note: assignment UI shown via popover from the Assign button in header.

    private var statusText: String {
        guard desktopPlayer.isActive else {
            return "No wallpaper is currently active"
        }
        guard let project = desktopPlayer.activeProject else {
            return "Wallpaper is active"
        }
        return "\(project.title) · \(project.kind.displayName)"
    }

    private func resetSettings() {
        if let id = selectedDisplayID {
            WallpaperDisplaySettings.shared.removeAll(for: id)
        } else {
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
            wallpaperFPS = 60.0
            wallpaperSchemeColorRaw = "0.12 0.08 1.0"
            wallpaperScaleModeRaw = SceneWallpaperScaleMode.cover.rawValue
            wallpaperPosition = 50
            wallpaperFlipHorizontally = false
            wallpaperImageFilterRaw = SceneWallpaperImageFilter.none.rawValue
            wallpaperShowColorOptions = false
            textureSelectionModeRaw = SceneTextureSelectionMode.automatic.rawValue
        }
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
