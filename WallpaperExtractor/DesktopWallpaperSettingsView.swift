import AppKit
import SwiftUI

/// Everything about how the current wallpaper is shown, for all displays or for one.
/// The main window shows it as a sheet, the menu-bar panel as a page of its own.
struct DisplaySettingsView: View {
    enum Style { case sheet, panel }

    let style: Style
    let close: () -> Void
    @ObservedObject private var library = WallpaperLibraryModel.shared
    private let router = AppRouter.shared
    @ObservedObject private var desktopPlayer = WallpaperDesktopPlayer.shared
    @ObservedObject private var runtime = WallpaperDesktopPlayer.shared.sceneScriptRuntime

    /// Nil edits the settings every display shares.
    @State private var selectedDisplayID: String?
    /// Per-display values live in UserDefaults, so views are told when one changes.
    @State private var revision = 0
    @State private var showsWallpaperPicker = false
    @State private var pickerSearch = ""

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
    @AppStorage("sceneRenderWallpaperVerticalPosition") private var wallpaperVerticalPosition = 50.0
    @AppStorage("sceneRenderWallpaperFlipHorizontally") private var wallpaperFlipHorizontally = false
    @AppStorage("sceneRenderWallpaperImageFilter") private var wallpaperImageFilterRaw =
        SceneWallpaperImageFilter.none.rawValue
    @AppStorage("sceneRenderWallpaperShowColorOptions") private var wallpaperShowColorOptions = false
    @AppStorage(HDRHighlights.enabledKey) private var hdrHighlights = false
    @AppStorage(HDRHighlights.pausesOnBatteryKey) private var hdrPausesOnBattery = true
    @AppStorage(HDRHighlights.strengthKey) private var hdrStrength = HDRHighlights.defaultStrength
    @AppStorage("sceneRenderTextureSelectionMode") private var textureSelectionModeRaw =
        SceneTextureSelectionMode.automatic.rawValue

    init(style: Style, close: @escaping () -> Void) {
        self.style = style
        self.close = close
    }

    private var selectedScreen: NSScreen? {
        NSScreen.screens.first { WallpaperDisplayAssignments.shared.id(for: $0) == selectedDisplayID }
    }

    var body: some View {
        VStack(spacing: 0) {
            if style == .panel { panelHeader }
            if NSScreen.screens.count > 1 {
                Picker("Display", selection: $selectedDisplayID) {
                    Text("All Displays").tag(String?.none)
                    ForEach(NSScreen.screens, id: \.self) { screen in
                        Text(screen.localizedName)
                            .tag(Optional(WallpaperDisplayAssignments.shared.id(for: screen)))
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding([.horizontal, .top], 16)
            }
            Form {
                // The panel already shows the wallpaper and performance on its first page.
                if style == .sheet { wallpaperSection }
                propertiesSection
                layoutSection
                appearanceSection
                if style == .sheet { Section("Performance") { PerformancePicker() } }
                if isScene { advancedSection }
            }
            .formStyle(.grouped)
            .environment(\.editsColorsInline, style == .panel)
            .id(revision)
            Divider()
            HStack {
                Button(selectedDisplayID == nil ? "Reset to Defaults" : "Use Shared Settings", action: reset)
                    .help("Resets layout, appearance and rendering")
                Spacer()
                if style == .sheet {
                    Button("Done", action: close)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
        }
        .frame(width: style == .sheet ? 520 : nil, height: style == .sheet ? 640 : 520)
        .sheet(isPresented: $showsWallpaperPicker) { wallpaperPicker }
    }

    private var supportsHDR: Bool {
        (selectedScreen.map { [$0] } ?? NSScreen.screens).contains { HDRHighlights.isSupported(on: $0) }
    }

    private var isScene: Bool {
        guard let kind = currentWallpaper?.kind else { return true }
        return kind == .scene || kind == .preset
    }

    private var panelHeader: some View {
        HStack(spacing: 10) {
            Button(action: close) { Image(systemName: "chevron.left").frame(width: 18) }
                .help("Back")
                .accessibilityLabel("Back")
                .keyboardShortcut(.cancelAction)
            VStack(alignment: .leading, spacing: 1) {
                Text("Adjust").font(.headline)
                Text(currentWallpaper?.title ?? "No wallpaper playing")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding([.horizontal, .top], 14)
        .padding(.bottom, 4)
    }

    // MARK: Sections

    @ViewBuilder private var wallpaperSection: some View {
        Section {
            HStack(spacing: 12) {
                WallpaperThumbnailView(url: currentWallpaper?.previewURL)
                    .frame(width: 80, height: 50)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(currentWallpaper?.title ?? "No wallpaper").fontWeight(.medium).lineLimit(1)
                    if let selectedScreen {
                        Text(hasOwnWallpaper ? "Only on \(selectedScreen.localizedName)" : "Same as other displays")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text(currentWallpaper?.kind.displayName ?? "Choose one from your library.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if hasOwnWallpaper {
                    Button("Match Others", action: clearAssignment)
                }
                Button("Choose…") { showsWallpaperPicker = true }
                    .disabled(selectedScreen != nil && !desktopPlayer.isActive)
            }
        }
    }

    private var layoutSection: some View {
        Section("Layout") {
            Picker(selection: scaleMode) {
                ForEach(SceneWallpaperScaleMode.allCases) { Text($0.title).tag($0) }
            } label: {
                Text("Fit")
                Text(scaleMode.wrappedValue.detail)
            }
            slider("Horizontal position", double("sceneRenderWallpaperPosition", $wallpaperPosition), 0...100) {
                "\(Int($0))%"
            }
            slider("Vertical position", double("sceneRenderWallpaperVerticalPosition", $wallpaperVerticalPosition), 0...100) {
                "\(Int($0))%"
            }
            Toggle("Flip horizontally", isOn: bool("sceneRenderWallpaperFlipHorizontally", $wallpaperFlipHorizontally))
        }
    }

    private var appearanceSection: some View {
        Section("Appearance") {
            Picker("Filter", selection: Binding(
                get: {
                    SceneWallpaperImageFilter(rawValue: string(
                        "sceneRenderWallpaperImageFilter", $wallpaperImageFilterRaw).wrappedValue) ?? .none
                },
                set: { string("sceneRenderWallpaperImageFilter", $wallpaperImageFilterRaw).wrappedValue = $0.rawValue }
            )) {
                ForEach(SceneWallpaperImageFilter.allCases) { Text($0.title).tag($0) }
            }
            let hdr = bool(HDRHighlights.enabledKey, $hdrHighlights)
            Toggle(isOn: hdr) {
                Text("HDR highlights")
                Text(supportsHDR
                    ? "Makes bright parts brighter than normal white. Works best below full screen brightness."
                    : "This display does not support HDR.")
            }
            .disabled(!supportsHDR)
            if hdr.wrappedValue, supportsHDR {
                slider("HDR strength", double(HDRHighlights.strengthKey, $hdrStrength), 0...1, percent)
                Toggle(isOn: bool(HDRHighlights.pausesOnBatteryKey, $hdrPausesOnBattery)) {
                    Text("Pause HDR on battery")
                    Text("HDR uses more power.")
                }
            }
            slider("Speed", double("sceneRenderPlaybackSpeed", $playbackSpeed), 0...3) {
                $0.formatted(.number.precision(.fractionLength(0...2))) + "×"
            }
            SettingColorRow(title: "Scheme color", color: Binding(
                get: {
                    desktopSceneColor(from: string(
                        "sceneRenderWallpaperSchemeColor", $wallpaperSchemeColorRaw).wrappedValue)
                },
                set: {
                    string("sceneRenderWallpaperSchemeColor", $wallpaperSchemeColorRaw).wrappedValue =
                        desktopSceneColorString(from: $0)
                }))
            Toggle("Tint with this color", isOn: bool("sceneRenderWallpaperShowColorOptions", $wallpaperShowColorOptions))
        }
    }

    @ViewBuilder private var propertiesSection: some View {
        let controls = runtime.controls.filter { $0.id == "project-user-properties" }
        if !controls.isEmpty {
            Section {
                ForEach(controls) { control in
                    ForEach(control.properties.filter { $0.isVisible(runtime: runtime) }) { property in
                        SceneScriptPropertyControl(groupID: control.id, property: property, runtime: runtime)
                    }
                }
            } header: {
                HStack {
                    Text("This wallpaper’s own options")
                    Spacer()
                    Button("Reset") { runtime.resetControlValues() }
                        .buttonStyle(.link)
                        .font(.callout)
                        .help("Put these back to what the wallpaper’s author chose")
                }
            }
        }
    }

    private var advancedSection: some View {
        Section {
            DisclosureGroup("Scene rendering") {
                Picker("Textures", selection: Binding(
                    get: {
                        SceneTextureSelectionMode(rawValue: string(
                            "sceneRenderTextureSelectionMode", $textureSelectionModeRaw).wrappedValue) ?? .automatic
                    },
                    set: { string("sceneRenderTextureSelectionMode", $textureSelectionModeRaw).wrappedValue = $0.rawValue }
                )) {
                    ForEach(SceneTextureSelectionMode.allCases) { Text($0.title).tag($0) }
                }
                slider("Frame rate limit", double("sceneRenderWallpaperFPS", $wallpaperFPS), 12...60) {
                    "\(Int($0)) fps"
                }
                slider("Effect strength", double("sceneRenderOverlayStrength", $overlayStrength), 0...1, percent)
                slider("Light ray blur", double("sceneRenderRayBlur", $rayBlur), 0...1, percent)
                slider("Cursor movement",
                    double("sceneRenderCursorParallaxStrength", $cursorParallaxStrength), 0...2, percent)
                slider("Color adjustment",
                    double("sceneRenderColorAdjustmentStrength", $colorAdjustmentStrength), 0...1, percent)
                slider("Text size", double("sceneRenderTextScale", $textScale), 0.5...3, percent)
            }
        }
    }

    private var wallpaperPicker: some View {
        VStack(spacing: 0) {
            HStack {
                Text(selectedScreen.map { "Choose for \($0.localizedName)" } ?? "Choose a wallpaper")
                    .font(.title3.bold())
                Spacer()
                TextField("Search", text: $pickerSearch).textFieldStyle(.roundedBorder).frame(width: 200)
            }
            .padding(16)
            Divider()
            WallpaperPickerGrid(search: pickerSearch, isSelected: { $0.id == currentRecord?.id }) { record in
                router.apply(record, to: selectedScreen)
                showsWallpaperPicker = false
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { showsWallpaperPicker = false }.keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
        .frame(width: 640, height: 540)
        .environmentObject(library)
    }

    // MARK: Wallpaper on the selected display

    private var assignedPath: String? {
        selectedScreen.flatMap { WallpaperDisplayAssignments.shared.projectPath(for: $0) }
    }

    private var hasOwnWallpaper: Bool { desktopPlayer.isActive && assignedPath != nil }

    private var currentRecord: WallpaperRecord? {
        guard let project = desktopPlayer.activeProject else { return nil }
        let path = assignedPath ?? project.rootURL.path
        return library.wallpapers.first { $0.rootPath == path }
            ?? (assignedPath == nil ? library.wallpapers.first { $0.title == project.title } : nil)
    }

    private var currentWallpaper: (title: String, previewURL: URL?, kind: WallpaperProjectKind)? {
        if let record = currentRecord { return (record.title, record.previewURL, record.kind) }
        return desktopPlayer.activeProject.map { ($0.title, $0.previewURL, $0.kind) }
    }

    private func clearAssignment() {
        guard let selectedScreen, let active = desktopPlayer.activeProject else { return }
        WallpaperDisplayAssignments.shared.setProjectPath(nil, for: selectedScreen)
        desktopPlayer.start(project: active)
    }

    // MARK: Bindings

    private var scaleMode: Binding<SceneWallpaperScaleMode> {
        let raw = string("sceneRenderWallpaperScaleMode", $wallpaperScaleModeRaw)
        return Binding(
            get: { (SceneWallpaperScaleMode(rawValue: raw.wrappedValue) ?? .cover).normalizedForDisplay },
            set: { raw.wrappedValue = $0.rawValue })
    }

    private func percent(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }

    private func slider(
        _ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>,
        _ text: @escaping (Double) -> String
    ) -> some View {
        DisplaySettingSlider(title: title, value: value, range: range, isStacked: style == .panel, text: text)
    }

    private func bool(_ key: String, _ shared: Binding<Bool>) -> Binding<Bool> {
        let settings = WallpaperDisplaySettings.shared
        guard let id = selectedDisplayID else { return shared }
        return Binding(
            get: { settings.bool(forKey: key, displayID: id) ?? shared.wrappedValue },
            set: { settings.setBool($0, forKey: key, displayID: id); revision += 1 })
    }

    private func double(_ key: String, _ shared: Binding<Double>) -> Binding<Double> {
        let settings = WallpaperDisplaySettings.shared
        guard let id = selectedDisplayID else { return shared }
        // The slider tracks its own value, so dragging does not need a refresh here.
        return Binding(
            get: { settings.double(forKey: key, displayID: id) ?? shared.wrappedValue },
            set: { settings.setDouble($0, forKey: key, displayID: id) })
    }

    private func string(_ key: String, _ shared: Binding<String>) -> Binding<String> {
        let settings = WallpaperDisplaySettings.shared
        guard let id = selectedDisplayID else { return shared }
        return Binding(
            get: { settings.string(forKey: key, displayID: id) ?? shared.wrappedValue },
            set: { settings.setString($0, forKey: key, displayID: id); revision += 1 })
    }

    private func reset() {
        if let id = selectedDisplayID {
            WallpaperDisplaySettings.shared.removeAll(for: id)
        } else {
            showBaseContent = true
            hdrHighlights = false
            hdrPausesOnBattery = true
            hdrStrength = HDRHighlights.defaultStrength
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
            wallpaperVerticalPosition = 50
            wallpaperFlipHorizontally = false
            wallpaperImageFilterRaw = SceneWallpaperImageFilter.none.rawValue
            wallpaperShowColorOptions = false
            textureSelectionModeRaw = SceneTextureSelectionMode.automatic.rawValue
        }
        revision += 1
    }
}

private struct DisplaySettingSlider: View {
    let title: String
    let value: Binding<Double>
    let range: ClosedRange<Double>
    /// Puts the slider under its title, for narrow places.
    let isStacked: Bool
    let text: (Double) -> String
    @State private var current: Double

    init(
        title: String, value: Binding<Double>, range: ClosedRange<Double>, isStacked: Bool,
        text: @escaping (Double) -> String
    ) {
        self.title = title
        self.value = value
        self.range = range
        self.isStacked = isStacked
        self.text = text
        _current = State(initialValue: value.wrappedValue)
    }

    var body: some View {
        Group {
            if isStacked {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent(title) { Text(text(current)).monospacedDigit() }
                    Slider(value: $current, in: range).labelsHidden().accessibilityLabel(title)
                }
            } else {
                LabeledContent(title) {
                    HStack(spacing: 10) {
                        Slider(value: $current, in: range).frame(width: 170).accessibilityLabel(title)
                        Text(text(current))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .trailing)
                    }
                }
            }
        }
        .onChange(of: current) { _, new in if new != value.wrappedValue { value.wrappedValue = new } }
        .onChange(of: value.wrappedValue) { _, new in if new != current { current = new } }
    }
}

extension EnvironmentValues {
    /// Edits colors in place instead of in the system color window. The menu-bar panel closes
    /// when another window takes over, so it needs this.
    @Entry var editsColorsInline = false
}

/// A color setting: the system picker, or sliders under the row where that cannot be used.
struct SettingColorRow: View {
    let title: String
    @Binding var color: Color
    @Environment(\.editsColorsInline) private var editsInline
    @State private var isExpanded = false
    /// Kept while editing: a gray or black color has no hue of its own to read back.
    @State private var hue = 0.0
    @State private var saturation = 0.0
    @State private var brightness = 0.0

    var body: some View {
        if editsInline {
            VStack(alignment: .leading, spacing: 8) {
                Button(action: toggle) {
                    HStack {
                        Text(title)
                        Spacer()
                        RoundedRectangle(cornerRadius: 5)
                            .fill(color)
                            .strokeBorder(.separator)
                            .frame(width: 38, height: 20)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityHint(isExpanded ? "Hides the color sliders" : "Shows the color sliders")
                if isExpanded {
                    slider("Hue", $hue)
                    slider("Saturation", $saturation)
                    slider("Brightness", $brightness)
                }
            }
        } else {
            ColorPicker(title, selection: $color, supportsOpacity: false)
        }
    }

    private func slider(_ name: String, _ value: Binding<Double>) -> some View {
        HStack {
            Text(name).font(.callout).foregroundStyle(.secondary).frame(width: 72, alignment: .leading)
            Slider(value: Binding(get: { value.wrappedValue }, set: {
                value.wrappedValue = $0
                color = Color(hue: hue, saturation: saturation, brightness: brightness)
            }), in: 0...1)
                .labelsHidden()
                .accessibilityLabel("\(title) \(name.lowercased())")
        }
    }

    private func toggle() {
        if let current = NSColor(color).usingColorSpace(.deviceRGB) {
            hue = Double(current.hueComponent)
            saturation = Double(current.saturationComponent)
            brightness = Double(current.brightnessComponent)
        }
        isExpanded.toggle()
    }
}

/// The menu-bar panel: what is playing, quick switches, and a way back to the app.
struct MenuBarPanel: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var desktopPlayer = WallpaperDesktopPlayer.shared
    @ObservedObject private var playlistPlayback = PlaylistPlaybackCoordinator.shared
    @ObservedObject private var library = WallpaperLibraryModel.shared
    @AppStorage("wallpaperPlayerMuted") private var muted = false
    /// Stays on the adjustments while the panel is closed, to look at the desktop and come back.
    @State private var isAdjusting = false

    /// Favorites first, then whatever played last.
    private var quickPicks: [WallpaperRecord] {
        let recent = library.wallpapers.filter { $0.lastPlayedAt != nil }
            .sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }
        var seen = Set<String>()
        return Array((library.wallpapers.filter(\.isFavorite) + recent + library.wallpapers)
            .filter { seen.insert($0.id).inserted }.prefix(6))
    }

    var body: some View {
        Group {
            if isAdjusting, desktopPlayer.isActive {
                DisplaySettingsView(style: .panel) { isAdjusting = false }
            } else {
                overview
            }
        }
        .frame(width: 320)
        .onChange(of: desktopPlayer.isActive) { _, isActive in if !isActive { isAdjusting = false } }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 14) {
            nowPlaying
            if !quickPicks.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Favorites and recents").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                        ForEach(quickPicks) { quickPick($0) }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Performance").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                PerformancePicker()
            }
            Divider()
            HStack {
                Button("Open Library") { openMainWindow { AppRouter.shared.show(.library) } }
                Spacer()
                icon("Adjust this wallpaper", "slider.horizontal.3") { isAdjusting = true }
                    .disabled(!desktopPlayer.isActive)
                icon("Settings", "gearshape") {
                    dismiss()
                    NSApp.activate(ignoringOtherApps: true)
                    openSettings()
                }
                icon("Quit Wallpaper Silicon", "power") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
    }

    private var nowPlaying: some View {
        VStack(alignment: .leading, spacing: 10) {
            if desktopPlayer.isActive {
                WallpaperThumbnailView(url: desktopPlayer.activeProject?.previewURL)
                    .frame(height: 130)
                    .overlay(alignment: .bottomLeading) {
                        Text(desktopPlayer.activeProject?.title ?? "Wallpaper")
                            .fontWeight(.semibold)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(LinearGradient(
                                colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                HStack {
                    if playlistPlayback.activePlaylistID != nil {
                        icon("Previous wallpaper", "backward.fill") { playlistPlayback.previous() }
                        icon("Next wallpaper", "forward.fill") { playlistPlayback.next() }
                    }
                    icon(muted ? "Unmute" : "Mute", muted ? "speaker.slash.fill" : "speaker.wave.2.fill") {
                        muted.toggle()
                    }
                    Spacer()
                    Button("Stop Wallpaper") {
                        playlistPlayback.stop()
                        desktopPlayer.stop()
                    }
                }
            } else {
                Text("No wallpaper playing").font(.headline)
                Text(quickPicks.isEmpty
                    ? "Open the library to add your first wallpaper." : "Choose one to put it on your desktop.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func quickPick(_ record: WallpaperRecord) -> some View {
        Button { AppRouter.shared.apply(record) } label: {
            WallpaperThumbnailView(url: record.previewURL)
                .aspectRatio(16 / 10, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(
                        desktopPlayer.isShowing(record) ? Color.brandPrimary : .clear, lineWidth: 2.5)
                }
        }
        .buttonStyle(.plain)
        .help(record.title)
        .accessibilityLabel("Set \(record.title) as wallpaper")
    }

    private func icon(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 18) }
            .help(title)
            .accessibilityLabel(title)
    }

    private func openMainWindow(_ action: () -> Void) {
        dismiss()
        openWindow(id: "library")
        NSApp.activate(ignoringOtherApps: true)
        action()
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
