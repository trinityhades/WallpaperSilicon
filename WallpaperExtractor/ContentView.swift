import AVKit
import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum AppTab: Int, CaseIterable, Identifiable, Hashable {
    case library = 0
    case discover = 1
    case playlists = 2
    case advanced = 3
    var id: Int { rawValue }
}

private enum AdvancedTool: String, CaseIterable, Identifiable {
    case download = "Steam Download"
    case extractor = "Package Inspector"
    var id: String { rawValue }
}

struct ContentView: View {
    @EnvironmentObject private var extractor: PackageExtractor
    @StateObject private var steamManager = SteamCMDManager()
    @StateObject private var desktopPlayer = WallpaperDesktopPlayer.shared
    @StateObject private var libraryModel = WallpaperLibraryModel.shared
    @State private var showingAlert = false
    @State private var alertMessage = ""
    @State private var showingExportPanel = false
    @State private var showingAbout = false
    @State private var showingWallpaperSettings = false

    @State private var selectedTab: AppTab = .library
    @State private var advancedTool: AdvancedTool = .extractor
    @State private var showingOnboarding = false
    @AppStorage("WallpaperSilicon.onboardingCompleted") private var onboardingCompleted = false

    @State private var selectedNode: FileNode?
    @State private var showCommandPalette: Bool = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @Environment(\.colorScheme) private var colorScheme
    @State private var nsWindow: NSWindow? = nil

    // Command palette items for quick keyboard-driven access
    private var commandItems: [CommandBar.CommandItem] {
        [
            .init(
                title: "Open PKG…", subtitle: "Open a package (.pkg) to inspect", accelerator: "⌘O"
            ) {
                openPKGPicker()
            },
            .init(
                title: "Play Wallpaper", subtitle: "Open current package in the player",
                accelerator: "Space"
            ) {
                playLoadedWallpaper()
            },
            .init(
                title: "Set as Wallpaper", subtitle: "Apply the loaded wallpaper to the desktop",
                accelerator: "⌘S"
            ) {
                setLoadedWallpaper()
            },
            .init(
                title: "Export Package…", subtitle: "Export the loaded package contents",
                accelerator: "⌘E"
            ) {
                showingExportPanel = true
            },
            .init(
                title: "Wallpaper Settings…", subtitle: "Open desktop wallpaper controls",
                accelerator: "⌥⌘W"
            ) {
                showingWallpaperSettings = true
            },
            .init(title: "About", subtitle: "Open About window", accelerator: "⌘,") {
                showingAbout = true
            },
        ]
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            AppSidebar(selectedTab: $selectedTab) {
                showCommandPalette = true
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 280)
        } detail: {
            selectedTabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(
            ZStack {
                WindowAccessor { win in
                    if let win {
                        WindowChrome.configure(win)
                    }
                    if nsWindow !== win {
                        nsWindow = win
                    }
                }
                .frame(width: 0, height: 0)

                Color.brandSurface(colorScheme)
                RadialGradient(
                    gradient: Gradient(colors: [Color.brandAccent.opacity(0.05), Color.clear]),
                    center: .topLeading, startRadius: 20, endRadius: 420)
                RadialGradient(
                    gradient: Gradient(colors: [Color.brandPrimary.opacity(0.03), Color.clear]),
                    center: .bottomTrailing, startRadius: 30, endRadius: 700)
            }
        )
        .overlay {
            if showCommandPalette {
                ZStack {
                    Color.black.opacity(colorScheme == .dark ? 0.28 : 0.12)
                        .ignoresSafeArea()
                        .onTapGesture {
                            showCommandPalette = false
                        }

                    CommandBar(isPresented: $showCommandPalette, items: commandItems)
                        .frame(maxWidth: 700)
                        .padding(.horizontal, 24)
                        .transition(.scale(scale: 0.98).combined(with: .opacity))
                }
            }
        }
        .animation(.snappy(duration: 0.16), value: showCommandPalette)
        .sheet(isPresented: $showingExportPanel) {
            ExportOptionsSheet { destination, options in
                do {
                    try extractor.export(to: destination, options: options)
                    NSWorkspace.shared.open(destination)
                } catch {
                    alertMessage = error.localizedDescription
                    showingAlert = true
                }
            }
            .environmentObject(extractor)
        }
        .sheet(isPresented: $showingAbout) {
            AboutView()
        }
        .sheet(isPresented: $showingWallpaperSettings) {
            DesktopWallpaperSettingsView(isPresented: $showingWallpaperSettings)
        }
        .sheet(isPresented: $showingOnboarding) {
            WallpaperOnboardingView(
                steamManager: steamManager,
                isPresented: $showingOnboarding,
                completed: $onboardingCompleted)
                .environmentObject(extractor)
                .environmentObject(libraryModel)
        }
        .alert("Error", isPresented: $showingAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
        .onReceive(NotificationCenter.default.publisher(for: .showCommandPalette)) { _ in
            showCommandPalette = true
        }
        .task {
            libraryModel.load()
            if !onboardingCompleted {
                showingOnboarding = true
            }
        }
    }

    @ViewBuilder
    private var selectedTabContent: some View {
        switch selectedTab {
        case .library:
            WallpaperLibraryView()
                .environmentObject(libraryModel)

        case .discover:
            WorkshopManagerView(
                steamManager: steamManager,
                onClose: { selectedTab = .library }
            )
            .environmentObject(extractor)

        case .playlists:
            WallpaperPlaylistsView()
                .environmentObject(libraryModel)

        case .advanced:
            VStack(spacing: 0) {
                Picker("Tool", selection: $advancedTool) {
                    ForEach(AdvancedTool.allCases) { tool in
                        Text(tool.rawValue).tag(tool)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 420)
                .padding()
                Divider()

                switch advancedTool {
                case .download:
                    WorkshopDownloadView(steamManager: steamManager) { error in
                        if let error {
                            alertMessage = error.localizedDescription
                            showingAlert = true
                        }
                    }
                    .environmentObject(extractor)
                case .extractor:
                    extractorView
                }
            }
        }
    }

    private var extractorView: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                extractorToolbar
                Divider()
                extractorWorkspace(width: proxy.size.width)
            }
        }
    }

    private var extractorToolbar: some View {
        HStack(spacing: 8) {
            Button(action: { openPKGPicker() }) {
                Label("Open PKG…", systemImage: "folder")
            }
            .keyboardShortcut("o")

            Button(action: { playLoadedWallpaper() }) {
                Label("Play", systemImage: "play.rectangle")
            }
            .disabled(!extractor.canPlayLoadedWallpaper)
            .keyboardShortcut("p", modifiers: [.command])

            Button(action: { setLoadedWallpaper() }) {
                Label("Set Wallpaper", systemImage: "display")
            }
            .disabled(!extractor.canPlayLoadedWallpaper)
            .keyboardShortcut("S", modifiers: [.command, .shift])

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func extractorWorkspace(width: CGFloat) -> some View {
        if width < 760 {
            VStack(spacing: 0) {
                fileTreePane
                    .frame(height: max(160, min(260, width * 0.34)))
                Divider()
                previewPane
            }
        } else {
            HSplitView {
                fileTreePane
                    .frame(minWidth: 180, idealWidth: 240, maxWidth: 320)
                    .layoutPriority(1)

                previewPane
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)

                if width >= 980 {
                    inspectorPane
                        .frame(minWidth: 220, idealWidth: 260, maxWidth: 320)
                        .padding(.horizontal)
                }
            }
        }
    }

    private var fileTreePane: some View {
        ScrollView {
            if extractor.fileTree.isEmpty {
                Text("No package loaded")
                    .foregroundColor(.secondary)
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(extractor.fileTree) { root in
                        FileTreeView(
                            node: root,
                            selectedPath: $selectedNode,
                            depth: 0
                        )
                    }
                }
                .padding(8)
            }
        }
    }

    private var previewPane: some View {
        VStack(alignment: .leading) {
            if extractor.isExtracting {
                HStack(spacing: 12) {
                    ProgressView(value: extractor.extractionProgress)
                        .frame(maxWidth: 200)
                    Text(extractor.extractionMessage)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding([.top, .horizontal])
            }

            if let node = selectedNode {
                HStack {
                    Text(node.path)
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundColor(.secondary)
                }
                .padding([.top, .horizontal])
                Divider()
                if !node.isDirectory {
                    PackageFilePreview(path: node.path)
                        .environmentObject(extractor)
                } else {
                    Text("Folder contains \(node.children.count) item(s)")
                        .foregroundColor(.secondary)
                        .padding()
                }
                Spacer()
            } else {
                VStack(spacing: 12) {
                    Text("Select a file or folder on the left")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var inspectorPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let node = selectedNode {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(node.name)
                            .font(.headline)
                        Text(node.isDirectory ? "Folder" : "File")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }

                Divider()

                GroupBox(label: Text("Metadata")) {
                    VStack(alignment: .leading, spacing: 8) {
                        if !node.isDirectory {
                            Text("Size: \(byteCount(node.size))")
                                .font(.subheadline)
                        }
                        Text("Path")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(node.path)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(3)
                            .truncationMode(.middle)
                    }
                    .padding(.vertical, 4)
                }

                HStack(spacing: 8) {
                    Button {
                        if let url = try? extractor.temporaryRawFileURL(for: node.path) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    } label: {
                        Label("Reveal", systemImage: "finder")
                    }
                    .controlSize(.small)

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(node.path, forType: .string)
                    } label: {
                        Label("Copy Path", systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)

                    Spacer()
                }

                Spacer()
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Inspector")
                        .font(.headline)
                    Text("Select an item to see metadata and quick actions.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding()
                Spacer()
            }
        }
    }

    private func openPKGPicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "pkg") ?? .data]
        panel.prompt = "Open"

        // Default directory: Steam Workshop downloads for Wallpaper Engine (431960)
        let home = FileManager.default.homeDirectoryForCurrentUser
        let base =
            home
            .appendingPathComponent("Library")
            .appendingPathComponent("Application Support")
            .appendingPathComponent("Steam")
            .appendingPathComponent("steamapps")
            .appendingPathComponent("workshop")
            .appendingPathComponent("content")
            .appendingPathComponent("431960")
        if FileManager.default.fileExists(atPath: base.path) {
            panel.directoryURL = base
        }

        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do {
                    try await extractor.extractPackage(from: url)
                } catch {
                    alertMessage = error.localizedDescription
                    showingAlert = true
                }
            }
        }
    }

    private func openProjectPicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"

        let base = defaultWorkshopDirectory()
        if FileManager.default.fileExists(atPath: base.path) {
            panel.directoryURL = base
        }

        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let project = try WallpaperProjectLoader.loadProject(at: url)
                WallpaperPlayerWindow.open(project: project)
            } catch {
                alertMessage = error.localizedDescription
                showingAlert = true
            }
        }
    }

    private func playLoadedWallpaper() {
        do {
            let project = try extractor.wallpaperProjectForCurrentPackage()
            WallpaperPlayerWindow.open(project: project)
        } catch {
            alertMessage = error.localizedDescription
            showingAlert = true
        }
    }

    private func setLoadedWallpaper() {
        do {
            let project = try extractor.wallpaperProjectForCurrentPackage()
            desktopPlayer.start(project: project)
        } catch {
            alertMessage = error.localizedDescription
            showingAlert = true
        }
    }

    private func defaultWorkshopDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library")
            .appendingPathComponent("Application Support")
            .appendingPathComponent("Steam")
            .appendingPathComponent("steamapps")
            .appendingPathComponent("workshop")
            .appendingPathComponent("content")
            .appendingPathComponent("431960")
    }

    private func exportAll() {}
}

private struct AppSidebar: View {
    @Binding var selectedTab: AppTab
    let showCommandPalette: () -> Void

    private struct SidebarItem: Identifiable {
        let tab: AppTab
        let title: String
        let systemImage: String

        var id: AppTab { tab }
    }

    private let items: [SidebarItem] = [
        SidebarItem(tab: .library, title: "Library", systemImage: "rectangle.grid.2x2.fill"),
        SidebarItem(tab: .discover, title: "Discover", systemImage: "safari.fill"),
        SidebarItem(tab: .playlists, title: "Playlists", systemImage: "music.note.list"),
        SidebarItem(tab: .advanced, title: "Advanced Tools", systemImage: "wrench.and.screwdriver"),
    ]

    var body: some View {
        List(selection: $selectedTab) {
            Section {
                ForEach(items) { item in
                    Label(item.title, systemImage: item.systemImage)
                        .tag(item.tab)
                }
            }

            Section {
                Button(action: showCommandPalette) {
                    Label("Quick Actions", systemImage: "command")
                }
                .buttonStyle(.plain)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                Text("Wallpaper Silicon")
                    .font(.headline)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .padding(.top, 8)
            .background(.clear)
        }
    }
}

// Compact command palette used for keyboard-first global actions.
private struct CommandBar: View {
    @Binding var isPresented: Bool
    @State private var query: String = ""
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var colorScheme

    struct CommandItem: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String?
        let accelerator: String?
        let action: () -> Void

        init(
            title: String, subtitle: String? = nil, accelerator: String? = nil,
            action: @escaping () -> Void
        ) {
            self.title = title
            self.subtitle = subtitle
            self.accelerator = accelerator
            self.action = action
        }
    }

    let items: [CommandItem]

    private var filtered: [CommandItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.title.localizedCaseInsensitiveContains(q)
                || ($0.subtitle?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("Type a command or action", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($focused)
                Spacer()
                Button("Esc") { isPresented = false }
                    .keyboardShortcut(.escape, modifiers: [])
                    .controlSize(.small)
            }
            .padding(12)
            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(filtered) { item in
                        Button(action: {
                            isPresented = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { item.action() }
                        }) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title).font(.body)
                                    if let s = item.subtitle {
                                        Text(s).font(.caption).foregroundColor(.secondary)
                                    }
                                }
                                Spacer()
                                if let acc = item.accelerator {
                                    Text(acc).font(.caption).foregroundColor(.secondary)
                                }
                            }
                            .padding(10)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
                .padding(.vertical, 6)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 320)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.brandSurface(colorScheme).opacity(0.98))
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.5 : 0.06), radius: 12, x: 0,
                    y: 6)
        )
        .onAppear { focused = true }
    }
}

// Basic JSON syntax highlighter returning an AttributedString.
private func highlightJSON(_ json: String) throws -> AttributedString {
    let ns = json as NSString
    let fullRange = NSRange(location: 0, length: ns.length)

    let base = NSMutableAttributedString(string: json)
    let baseFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    base.addAttribute(.font, value: baseFont, range: fullRange)
    base.addAttribute(.foregroundColor, value: NSColor.textColor, range: fullRange)

    // Patterns: strings, numbers, booleans/null, punctuation
    let patterns: [(String, NSColor)] = [
        ("\\\"(\\\\\\.|[^\\\\\\\"])*\\\"(?=\\s*:)", NSColor.systemBlue),  // keys
        ("\\\"(\\\\\\.|[^\\\\\\\"])*\\\"", NSColor.systemRed),  // strings
        ("\\b(true|false|null)\\b", NSColor.systemPurple),
        ("-?\\b\\d+(?:\\.\\d+)?(?:[eE][+-]?\\d+)?\\b", NSColor.systemOrange),
        ("[\\{\\}\\[\\],:]", NSColor.secondaryLabelColor),
    ]

    for (pat, color) in patterns {
        let regex = try NSRegularExpression(pattern: pat, options: [])
        regex.enumerateMatches(in: json, options: [], range: fullRange) { match, _, _ in
            guard let r = match?.range else { return }
            base.addAttribute(.foregroundColor, value: color, range: r)
        }
    }

    return AttributedString(base)
}

private struct PackageFilePreview: View {
    let path: String
    @EnvironmentObject private var extractor: PackageExtractor
    @State private var previewContent: PackageExtractor.PreviewContent = .unsupported

    var body: some View {
        Group {
            switch previewContent {
            case .image(let image):
                ScrollView {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .padding()
                }
            case .video(let url):
                VideoPreview(url: url)
                    .padding()
            case .text(let text):
                ScrollView {
                    if let attr = try? highlightJSON(text) {
                        Text(attr)
                            .textSelection(.enabled)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .padding()
                    } else {
                        Text(text)
                            .textSelection(.enabled)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .padding()
                    }
                }
            case .unsupported:
                Text("No preview available")
                    .foregroundColor(.secondary)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .task(id: path) {
            previewContent = extractor.previewContent(for: path)
        }
    }
}

private struct VideoPreview: View {
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VideoPlayer(player: player)
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.9))
                .clipShape(RoundedRectangle(cornerRadius: 10))

            Text(url.lastPathComponent)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: url) {
            let newPlayer = AVPlayer(url: url)
            newPlayer.pause()
            player = newPlayer
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}

private func byteCount(_ bytes: Int) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter.string(fromByteCount: Int64(bytes))
}

extension FileNode {
    fileprivate var childrenOptional: [FileNode]? {
        children.isEmpty ? nil : children
    }
}

// Sheet view for selecting export destination and options
private struct ExportOptionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var extractor: PackageExtractor
    @State private var destinationURL: URL? = BookmarkStore.resolve(
        forKey: "exportDestinationBookmark")
    @AppStorage("exportIncludeImages") private var includeImages: Bool = true
    @AppStorage("exportIncludeVideos") private var includeVideos: Bool = true
    @AppStorage("exportIncludeOther") private var includeOther: Bool = true
    @AppStorage("exportFlattenFolders") private var flattenFolders: Bool = false
    @AppStorage("exportTrinityPreferred") private var trinityPreferred: Bool = false
    @AppStorage("exportMipmaps") private var exportMipmaps: Bool = false
    @AppStorage("exportNonPremultiplied") private var nonPremultipliedAlpha: Bool = false
    @AppStorage("exportLinearColorSpace") private var useLinearColorSpace: Bool = false
    @State private var showingFolderPicker: Bool = false
    let onExport: (URL, PackageExtractor.ExportOptions) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 34))
                    .foregroundColor(.brandAccent)
                Text("Export Options")
                    .font(.title2).bold()
            }

            Text(
                "Choose what to export from the loaded package (\(extractor.entriesCount) entries)."
            )
            .foregroundColor(.secondary)

            // Scrollable content to avoid clipping in small sheets
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    GroupBox(label: Text("Destination")) {
                        VStack(alignment: .leading, spacing: 8) {
                            if let dest = destinationURL {
                                Text(dest.path)
                                    .font(.caption)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                            } else {
                                Text("No folder selected")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            HStack {
                                Button("Choose Folder…") { pickFolder() }
                                if let dest = destinationURL {
                                    Button("Reveal") {
                                        NSWorkspace.shared.activateFileViewerSelecting([dest])
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    GroupBox(label: Text("Content Types")) {
                        VStack(alignment: .leading, spacing: 8) {
                            Toggle("Images (PNG/JPG/TEX->PNG)", isOn: $includeImages)
                            Toggle("Videos (MP4)", isOn: $includeVideos)
                            Toggle("Other Files (raw)", isOn: $includeOther)
                        }
                    }

                    GroupBox(label: Text("Structure")) {
                        Toggle("Flatten folder structure (no subfolders)", isOn: $flattenFolders)
                    }

                    GroupBox(label: Text("Presets")) {
                        Toggle("Trinity's Preferred", isOn: $trinityPreferred)
                            .help(
                                "Images under 'materials' -> Main Images; consolidate effects/masks/models/xray into top-level folders while preserving deeper subpaths."
                            )
                    }

                    GroupBox(label: Text("Advanced")) {
                        VStack(alignment: .leading, spacing: 8) {
                            Toggle("Export mipmaps (all levels)", isOn: $exportMipmaps)
                            Toggle("Non-premultiplied alpha", isOn: $nonPremultipliedAlpha)
                            Toggle("Linear sRGB color space", isOn: $useLinearColorSpace)
                        }
                    }
                }
                .padding(.top, 2)
            }

            // Button row pinned after scrollable content
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Reset Defaults") {
                    destinationURL = nil
                    BookmarkStore.remove(forKey: "exportDestinationBookmark")
                    includeImages = true
                    includeVideos = true
                    includeOther = true
                    flattenFolders = false
                    trinityPreferred = false
                }
                .help("Clear saved destination and restore initial toggle values")
                Button("Export") {
                    guard let dest = destinationURL else { return }
                    let opts = PackageExtractor.ExportOptions(
                        includeImages: includeImages,
                        includeVideos: includeVideos,
                        includeOther: includeOther,
                        flattenFolders: flattenFolders,
                        trinityPreferred: trinityPreferred,
                        exportMipmaps: exportMipmaps,
                        nonPremultipliedAlpha: nonPremultipliedAlpha,
                        useLinearColorSpace: useLinearColorSpace
                    )
                    onExport(dest, opts)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    destinationURL == nil || (!includeImages && !includeVideos && !includeOther))
            }
        }
        .padding()
        .frame(width: 480)
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.begin { response in
            if response == .OK { destinationURL = panel.url }
            if let url = destinationURL {
                BookmarkStore.save(url: url, forKey: "exportDestinationBookmark")
            }
        }
    }
}

private struct FileTreeView: View {
    let node: FileNode
    @Binding var selectedPath: FileNode?
    let depth: Int
    @State private var isExpanded: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FileRow(node: node, selectedPath: $selectedPath, depth: depth, isExpanded: $isExpanded)
                .onTapGesture {
                    if node.isDirectory {
                        isExpanded.toggle()
                    }
                    selectedPath = node
                }

            if isExpanded && !node.children.isEmpty {
                ForEach(node.children) { child in
                    FileTreeView(node: child, selectedPath: $selectedPath, depth: depth + 1)
                }
            }
        }
    }
}

private struct FileRow: View {
    let node: FileNode
    @Binding var selectedPath: FileNode?
    let depth: Int
    @Binding var isExpanded: Bool
    @EnvironmentObject private var extractor: PackageExtractor

    var body: some View {
        HStack(spacing: 8) {
            if node.isDirectory {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
                    .frame(width: 12)
            } else {
                Spacer()
                    .frame(width: 12)
            }

            Image(systemName: node.isDirectory ? "folder.fill" : "doc")
                .foregroundColor(node.isDirectory ? .accentColor : .secondary)
            Text(node.name)
            Spacer()
            if !node.isDirectory {
                Text(byteCount(node.size))
                    .foregroundColor(.secondary)
                    .font(.caption)
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .padding(.leading, CGFloat(depth * 16))
        .background((selectedPath?.id == node.id) ? Color.brandPrimary.opacity(0.12) : Color.clear)
        .cornerRadius(6)
        .onDrag {
            guard !node.isDirectory else { return NSItemProvider() }
            if let url = try? extractor.temporaryRawFileURL(for: node.path) {
                if let provider = NSItemProvider(contentsOf: url) { return provider }
                return NSItemProvider(object: url as NSURL)
            }
            return NSItemProvider()
        }
    }
}

struct ImageCard: View {
    let image: NSImage
    let name: String

    var body: some View {
        VStack {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(height: 150)
                .cornerRadius(8)

            Text(name)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .contextMenu {
            Button("Copy Image") {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.writeObjects([image])
            }
            Button("Save Image...") {
                saveImage(image, name: name)
            }
        }
    }

    private func saveImage(_ image: NSImage, name: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name.replacingOccurrences(of: ".tex", with: ".png")
        panel.allowedContentTypes = [.png]
        panel.begin { response in
            if response == .OK, let url = panel.url {
                if let tiffData = image.tiffRepresentation,
                    let bitmap = NSBitmapImageRep(data: tiffData),
                    let pngData = bitmap.representation(using: .png, properties: [:])
                {
                    try? pngData.write(to: url)
                }
            }
        }
    }
}

struct ExtractedImage: Identifiable {
    let id = UUID()
    let image: NSImage
    let name: String
}

struct WorkshopDownloadView: View {
    @ObservedObject var steamManager: SteamCMDManager
    let onError: (Error?) -> Void

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var extractor: PackageExtractor
    @State private var workshopURL: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var steamGuardCode: String = ""
    @State private var isProcessing: Bool = false
    @State private var isDownloadingApp: Bool = false
    @State private var appDownloadError: String?
    @State private var confirmOwnsWallpaperEngine: Bool = false
    @State private var rememberMe: Bool = true
    @State private var foundPKGFiles: [URL] = []
    @State private var showingPKGPicker: Bool = false
    @State private var showingSteamCMDPicker: Bool = false
    @State private var loginError: String?
    @State private var attemptedCachedLogin: Bool = false
    @State private var showWallpaperEngineTools: Bool = false

    private var hasWallpaperEngineAssets: Bool {
        steamManager.defaultWallpaperAssetRoot != nil
            || !steamManager.findAssetRoots(
                in: steamManager.effectiveAppInstallBase.appendingPathComponent(
                    steamManager.workshopAppID)
            ).isEmpty
    }

    var body: some View {
        VStack(spacing: 20) {
            // Header
            HStack {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 40))
                    .foregroundColor(.brandAccent)
                Text("Steam Workshop Downloader")
                    .font(.title)
            }
            .padding(.top)

            // SteamCMD quick settings row (always available)
            HStack(spacing: 12) {
                Image(systemName: "wrench.and.screwdriver")
                    .foregroundColor(.secondary)
                Text("SteamCMD:")
                    .foregroundColor(.secondary)
                Text(steamManager.effectiveSteamCMDURL?.path ?? "Not found")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if let eff = steamManager.effectiveSteamCMDURL {
                    Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([eff]) }
                }
                Button("Change…") { showingSteamCMDPicker = true }
                Button("Reset") {
                    steamManager.resetSteamCMDPath()
                }
            }
            .padding(.horizontal)

            if !steamManager.isSteamCMDInstalled {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 50))
                        .foregroundColor(.brandHighlight)
                    Text("SteamCMD Not Found")
                        .font(.headline)
                    Text("Install SteamCMD or choose an existing steamcmd executable")
                        .foregroundColor(.secondary)
                    Text(
                        "Expected at: \(FileManager.default.homeDirectoryForCurrentUser.path)/Steam/steamcmd or steamcmd.sh"
                    )
                    .font(.caption)
                    .foregroundColor(.secondary)
                    HStack(spacing: 12) {
                        Button("Install SteamCMD") {
                            Task {
                                do {
                                    _ = try await steamManager.installSteamCMD()
                                } catch {
                                    onError(error)
                                }
                            }
                        }
                        Button("Choose steamcmd…") { showingSteamCMDPicker = true }
                    }
                    Button("Install Instructions") {
                        NSWorkspace.shared.open(
                            URL(string: "https://developer.valvesoftware.com/wiki/SteamCMD")!)
                    }
                }
                .padding()
            } else if !steamManager.isLoggedIn {
                // Login form
                VStack(alignment: .leading, spacing: 16) {
                    Text("Login to Steam")
                        .font(.headline)

                    Text(
                        "If this Mac already has a remembered SteamCMD login, only your username is needed. Password and Steam Guard are only required when Steam asks for them again."
                    )
                    .font(.caption)
                    .foregroundColor(.secondary)

                    if let error = loginError {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.red)
                            Text(error)
                                .font(.caption)
                                .foregroundColor(.red)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(8)
                        .background(Color.red.opacity(0.1))
                        .cornerRadius(8)
                    }

                    if !isProcessing {
                        TextField("Steam Username", text: $username)
                            .textFieldStyle(.roundedBorder)
                            .textContentType(.username)
                            .autocorrectionDisabled(true)
                            .privacySensitive()

                        if attemptedCachedLogin || loginError != nil {
                            SecureField("Password", text: $password)
                                .textFieldStyle(.roundedBorder)
                                .textContentType(.password)
                                .privacySensitive()

                            TextField("Steam Guard Code (optional)", text: $steamGuardCode)
                                .textFieldStyle(.roundedBorder)
                                .textContentType(.oneTimeCode)
                                .autocorrectionDisabled(true)
                                .privacySensitive()
                                .onSubmit { submitLogin() }
                        }

                        // Action row
                        HStack {
                            Button("Cancel") { dismiss() }
                            Spacer()
                            if attemptedCachedLogin || loginError != nil {
                                Toggle("Remember Me", isOn: $rememberMe)
                                    .toggleStyle(.checkbox)
                                    .help(
                                        "Stores credentials securely in Keychain on successful login"
                                    )
                            }
                            Button(attemptedCachedLogin || loginError != nil ? "Login" : "Continue")
                            {
                                if attemptedCachedLogin || loginError != nil {
                                    submitLogin()
                                } else {
                                    submitCachedLogin()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(
                                username.isEmpty
                                    || ((attemptedCachedLogin || loginError != nil)
                                        && password.isEmpty)
                            )
                        }
                    } else {
                        VStack(spacing: 12) {
                            ProgressView()
                                .scaleEffect(1.5)
                                .padding()

                            Text(steamManager.downloadProgress)
                                .font(.body)
                                .multilineTextAlignment(.center)
                                .foregroundColor(.primary)
                                .padding(.horizontal)

                            if steamManager.downloadProgress.contains("Steam Guard") {
                                Text(
                                    "Check your Steam Mobile app or enter the email / one‑time code above."
                                )
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .padding(.horizontal)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                    }
                }
                .onAppear {
                    prefillCredentials()
                    submitCachedLoginIfPossible()
                }
                .padding()
                .frame(maxWidth: 520)
            } else if showingPKGPicker {
                // PKG file picker (multiple PKG files found in workshop item)
                VStack(alignment: .leading, spacing: 16) {
                    Text("Found \(foundPKGFiles.count) PKG file(s)")
                        .font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(foundPKGFiles, id: \.self) { pkgURL in
                                HStack {
                                    Image(systemName: "doc.zipper")
                                        .foregroundColor(.brandAccent)
                                    Text(pkgURL.lastPathComponent)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Button("Extract") {
                                        Task {
                                            do {
                                                try await extractor.extractPackage(from: pkgURL)
                                                dismiss()
                                            } catch {
                                                onError(error)
                                            }
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                                .padding(8)
                                .background(Color.secondary.opacity(0.1))
                                .cornerRadius(8)
                            }
                        }
                    }
                    .frame(maxHeight: 300)
                    HStack {
                        Button("Close") { showingPKGPicker = false }
                        Spacer()
                    }
                }
                .padding()
                .frame(maxWidth: 560)
            } else {
                // Workshop URL input
                VStack(alignment: .leading, spacing: 16) {
                    Text("Logged in as: \(steamManager.username)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)

                    Text("Enter Workshop URL")
                        .font(.headline)

                    TextField(
                        "https://steamcommunity.com/sharedfiles/filedetails/?id=...",
                        text: $workshopURL
                    )
                    .textFieldStyle(.roundedBorder)

                    if isProcessing {
                        ProgressView()
                        Text(steamManager.downloadProgress)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    HStack {
                        Button("Cancel") {
                            dismiss()
                        }

                        Spacer()

                        Button("Download & Extract") {
                            Task {
                                isProcessing = true
                                do {
                                    let workshopID = try steamManager.parseWorkshopURL(workshopURL)
                                    let downloadPath = try await steamManager.downloadWorkshopItem(
                                        workshopID: workshopID)

                                    // Find PKG files in the downloaded directory
                                    foundPKGFiles = try steamManager.findPKGFiles(in: downloadPath)

                                    if foundPKGFiles.isEmpty {
                                        throw SteamCMDError.downloadFailed(
                                            "No .pkg files found in the downloaded workshop item")
                                    } else if foundPKGFiles.count == 1 {
                                        // Auto-extract if only one PKG file
                                        try await extractor.extractPackage(from: foundPKGFiles[0])
                                        dismiss()
                                    } else {
                                        // Show picker if multiple PKG files
                                        showingPKGPicker = true
                                    }
                                } catch {
                                    onError(error)
                                    dismiss()
                                }
                                isProcessing = false
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(workshopURL.isEmpty || isProcessing)
                    }

                    if !hasWallpaperEngineAssets {
                        DisclosureGroup(
                            "Wallpaper Engine app files",
                            isExpanded: $showWallpaperEngineTools
                        ) {
                            VStack(alignment: .leading, spacing: 10) {
                                if let error = appDownloadError {
                                    Text(error)
                                        .font(.caption)
                                        .foregroundColor(.red)
                                        .textSelection(.enabled)
                                }

                                Toggle(
                                    "I own a licensed copy of Wallpaper Engine",
                                    isOn: $confirmOwnsWallpaperEngine
                                )
                                .toggleStyle(.checkbox)
                                .help("You must own Wallpaper Engine to download the app files.")

                                HStack {
                                    Button(
                                        isDownloadingApp
                                            ? "Downloading..." : "Download & Extract App Assets"
                                    ) {
                                        downloadWallpaperEngineAssets()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(isDownloadingApp || !confirmOwnsWallpaperEngine)

                                    if isDownloadingApp {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                }
                            }
                            .padding(.top, 8)
                        }
                    }
                }
                .padding()
                .frame(maxWidth: 560)
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .fileImporter(
            isPresented: $showingSteamCMDPicker, allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                print("[WorkshopDownloadView] Picked steamcmd path -> \(url.path)")
                steamManager.setSteamCMDPath(url)
            case .failure(let error):
                onError(error)
            }
        }
    }
}

// MARK: - WorkshopDownloadView Helpers
extension WorkshopDownloadView {
    fileprivate func submitLogin() {
        guard !username.isEmpty, !password.isEmpty, !isProcessing else { return }
        loginError = nil
        isProcessing = true
        let code = steamGuardCode.isEmpty ? nil : steamGuardCode
        Task {
            do {
                try await steamManager.login(
                    username: username, password: password, steamGuardCode: code)
                if rememberMe {
                    try? Keychain.saveString(
                        service: "WallpaperSilicon", account: "steam.username", value: username)
                    try? Keychain.saveString(
                        service: "WallpaperSilicon", account: "steam.password", value: password)
                }
            } catch {
                await MainActor.run { loginError = error.localizedDescription }
            }
            await MainActor.run { isProcessing = false }
        }
    }

    fileprivate func submitCachedLoginIfPossible() {
        guard !attemptedCachedLogin, !steamManager.isLoggedIn else { return }
        prefillCredentials()
        guard !username.isEmpty else { return }
        submitCachedLogin()
    }

    fileprivate func submitCachedLogin() {
        guard !username.isEmpty, !isProcessing else { return }
        loginError = nil
        isProcessing = true
        Task {
            do {
                try await steamManager.loginWithCachedCredentials(username: username)
                try? Keychain.saveString(
                    service: "WallpaperSilicon", account: "steam.username", value: username)
            } catch {
                await MainActor.run {
                    attemptedCachedLogin = true
                    loginError = error.localizedDescription
                }
            }
            await MainActor.run { isProcessing = false }
        }
    }

    fileprivate func prefillCredentials() {
        if let savedUser = Keychain.loadString(
            service: "WallpaperSilicon", account: "steam.username")
        {
            username = savedUser
        }
        if let savedPass = Keychain.loadString(
            service: "WallpaperSilicon", account: "steam.password")
        {
            password = savedPass
        }
    }

    fileprivate func downloadWallpaperEngineAssets() {
        // Don't prompt for a destination: steamcmd downloads to the configured
        // app install base. Use a sane default destination for extracted assets
        // if extraction is later enabled.
        guard confirmOwnsWallpaperEngine else {
            appDownloadError = "Please confirm you own Wallpaper Engine before downloading."
            return
        }

        isDownloadingApp = true
        appDownloadError = nil
        Task {
            do {
                let support = try WallpaperLibraryStore.applicationSupportRoot()
                let dest = support.appendingPathComponent("Assets", isDirectory: true)
                _ = try await steamManager.downloadAppAndExtractAssets(
                    appID: steamManager.workshopAppID, destination: dest)
                NotificationCenter.default.post(name: .workshopItemsChanged, object: nil)
            } catch {
                appDownloadError = error.localizedDescription
            }
            await MainActor.run { isDownloadingApp = false }
        }
    }
}

#Preview {
    ContentView()
        .environmentObject(PackageExtractor())
}
