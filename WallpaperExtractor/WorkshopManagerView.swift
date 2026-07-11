import AppKit
import SwiftUI
import WebKit

struct WorkshopManagerView: View {
    @ObservedObject var steamManager: SteamCMDManager
    var compact: Bool = false
    @EnvironmentObject private var extractor: PackageExtractor
    @Environment(\.dismiss) private var dismiss
    @State private var items: [WorkshopItem] = []
    var onClose: (() -> Void)? = nil
    var assignScreen: NSScreen? = nil
    @State private var search: String = ""
    @State private var sortMode: SortMode = .downloadNewest
    @State private var typeFilter: TypeFilter = .all
    @State private var panelMode: PanelMode = .local
    @State private var browserSelectedURL: URL?
    @State private var browserDownloading: Bool = false
    @State private var browserErrorMessage: String?
    @State private var browserShowingError: Bool = false
    @State private var isUpdatingSubscriptions: Bool = false
    @State private var showFolderSettings: Bool = false
    @State private var loadTask: Task<Void, Never>?
    @Environment(\.colorScheme) private var colorScheme

    enum SortMode: String, CaseIterable, Identifiable {
        case downloadNewest = "Download Date (Newest)"
        case downloadOldest = "Download Date (Oldest)"
        case titleAZ = "Title A–Z"
        case titleZA = "Title Z–A"
        var id: String { rawValue }
    }

    enum PanelMode: String, CaseIterable, Identifiable {
        case local = "Local"
        case discover = "Discover"
        var id: String { rawValue }
    }

    enum TypeFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case web = "Web"
        case scene = "Scene"
        case video = "Video"
        case project = "Project"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header

            panelContent()
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { loadItems() }
        .onReceive(NotificationCenter.default.publisher(for: .workshopItemsChanged)) { _ in
            loadItems()
        }
        .alert("Workshop Error", isPresented: $browserShowingError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(browserErrorMessage ?? "Unknown error")
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                title
                panelModePicker
                Spacer()
                closeButton
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    title
                    Spacer()
                    closeButton
                }
                panelModePicker
            }
        }
        .padding(.bottom, 4)
    }

    private var title: some View {
        Label("Workshop Items", systemImage: "rectangle.grid.2x2.fill")
            .font(.title2.weight(.semibold))
            .foregroundStyle(.primary)
    }

    private var panelModePicker: some View {
        Picker("", selection: $panelMode) {
            ForEach(PanelMode.allCases) { mode in
                Text(mode.rawValue).tag(mode)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .frame(maxWidth: 280)
    }

    private var closeButton: some View {
        Button("Close") { requestClose() }
            .buttonStyle(.bordered)
            .tint(Color.brandPrimary.opacity(0.18))
    }

    private var workshopBaseURL: URL {
        // If the user selected an explicit workshop folder, prefer that. Otherwise fall back to Steam's workshop cache.
        if let selected = steamManager.selectedAssetRoot {
            return selected
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return
            home
            .appendingPathComponent("Library")
            .appendingPathComponent("Application Support")
            .appendingPathComponent("Steam")
            .appendingPathComponent("steamapps")
            .appendingPathComponent("workshop")
            .appendingPathComponent("content")
            .appendingPathComponent(steamManager.workshopAppID)
    }

    private var discoverURL: URL {
        URL(string: "https://steamcommunity.com/app/\(steamManager.workshopAppID)/workshop/")!
    }

    private func requestClose() {
        if let onClose = onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    @ViewBuilder
    private func panelContent() -> some View {
        switch panelMode {
        case .local:
            localPanel()
        case .discover:
            discoverPanel()
        }
    }

    @ViewBuilder
    private func localPanel() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup("Folders", isExpanded: $showFolderSettings) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("Install Base:")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(steamManager.effectiveAppInstallBase.path)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("Choose...") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.allowsMultipleSelection = false
                            if panel.runModal() == .OK, let url = panel.url {
                                steamManager.setAppInstallBase(url)
                                loadItems()
                            }
                        }
                        Button("Reset") {
                            steamManager.resetAppInstallBase()
                            loadItems()
                        }
                        Button("Reveal") {
                            NSWorkspace.shared.activateFileViewerSelecting([
                                steamManager.effectiveAppInstallBase
                            ])
                        }
                    }

                    HStack(spacing: 8) {
                        Text("Workshop Folder:")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if let selected = steamManager.selectedAssetRoot {
                            Text(selected.path)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text("Using Steam workshop path")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("Select Folder") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.allowsMultipleSelection = false
                            if panel.runModal() == .OK, let url = panel.url {
                                steamManager.setSelectedAssetRoot(url)
                                loadItems()
                            }
                        }
                        Button("Clear") {
                            steamManager.setSelectedAssetRoot(nil)
                            loadItems()
                        }
                        if steamManager.selectedAssetRoot != nil {
                            Button("Reveal") {
                                if let sel = steamManager.selectedAssetRoot {
                                    NSWorkspace.shared.activateFileViewerSelecting([sel])
                                }
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        Text("Default Assets:")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if let selected = steamManager.defaultWallpaperAssetRoot {
                            Text(selected.path)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text("Auto-detecting bundled or nearby Wallpaper Engine assets")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("Select Folder") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.allowsMultipleSelection = false
                            if panel.runModal() == .OK, let url = panel.url {
                                steamManager.setDefaultWallpaperAssetRoot(url)
                            }
                        }
                        Button("Clear") {
                            steamManager.setDefaultWallpaperAssetRoot(nil)
                        }
                        if steamManager.defaultWallpaperAssetRoot != nil {
                            Button("Reveal") {
                                if let sel = steamManager.defaultWallpaperAssetRoot {
                                    NSWorkspace.shared.activateFileViewerSelecting([sel])
                                }
                            }
                        }
                    }
                }
                .padding(.top, 4)
            }

            localFilterBar

            // Show SteamCMD progress while updating subscriptions
            if steamManager.isDownloading || isUpdatingSubscriptions {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(steamManager.downloadProgress)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.top, 4)
            }

            if items.isEmpty {
                VStack(spacing: 8) {
                    Text("No workshop items found")
                        .foregroundColor(.secondary)
                    Text("Expected in: \(workshopBaseURL.path)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    let filtered = applyFiltersAndSorting()
                    let columns = [
                        GridItem(.adaptive(minimum: compact ? 220 : 250, maximum: 380), spacing: 16)
                    ]
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(filtered) { item in
                            WorkshopItemCard(item: item, steamManager: steamManager, assignScreen: assignScreen, onClose: onClose)
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var localFilterBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                filterControls
            }

            VStack(alignment: .leading, spacing: 8) {
                TextField("Search title or tag", text: $search)
                    .textFieldStyle(.roundedBorder)
                HStack(spacing: 8) {
                    typePicker
                    sortPicker
                    refreshButton
                    subscriptionsButton
                }
            }
        }
    }

    @ViewBuilder
    private var filterControls: some View {
        TextField("Search title or tag", text: $search)
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 180)
        typePicker
        sortPicker
        refreshButton
        subscriptionsButton
    }

    private var typePicker: some View {
        Picker("Type", selection: $typeFilter) {
            ForEach(TypeFilter.allCases) { t in
                Text(t.rawValue).tag(t)
            }
        }
        .pickerStyle(.menu)
    }

    private var sortPicker: some View {
        Picker("Sort", selection: $sortMode) {
            ForEach(SortMode.allCases) { mode in
                Text(mode.rawValue).tag(mode)
            }
        }
        .pickerStyle(.menu)
    }

    private var refreshButton: some View {
        Button("Refresh") { loadItems() }
    }

    private var subscriptionsButton: some View {
        Button(isUpdatingSubscriptions ? "Downloading..." : "Download Subscriptions") {
            syncSubscriptions()
        }
        .disabled(isUpdatingSubscriptions)
    }

    @ViewBuilder
    private func discoverPanel() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            WorkshopBrowserView(initialURL: discoverURL) { selected in
                browserSelectedURL = selected
            }
            .frame(maxWidth: .infinity, minHeight: 470, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.brandSurface(colorScheme).opacity(0.98))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.brandPrimary.opacity(0.04))
            )

            HStack {
                if let selected = browserSelectedURL {
                    Text(selected.absoluteString)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text("Click a workshop item in the browser to select it")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button(browserDownloading ? "Downloading..." : "Sync Subscriptions") {
                    guard !browserDownloading else { return }
                    browserDownloading = true
                    browserErrorMessage = nil
                    Task {
                        do {
                            try await steamManager.updateWallpaperEngineSubscriptions()
                            items = steamManager.scanDownloadedWorkshopItems()
                        } catch {
                            browserErrorMessage = error.localizedDescription
                            browserShowingError = true
                        }
                        browserDownloading = false
                    }
                }
                .disabled(browserDownloading)
                Button("Open in Browser") {
                    if let selected = browserSelectedURL {
                        NSWorkspace.shared.open(selected)
                    } else {
                        NSWorkspace.shared.open(discoverURL)
                    }
                }
                Button("Copy URL") {
                    if let selected = browserSelectedURL {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(selected.absoluteString, forType: .string)
                    }
                }
            }
            .padding(.top, 6)
            // Show progress when syncing from the discover panel as well
            if steamManager.isDownloading || browserDownloading {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(steamManager.downloadProgress)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.top, 4)
            }
        }
    }

    private func loadItems() {
        loadTask?.cancel()
        let roots = steamManager.workshopContentRoots
        loadTask = Task {
            let scanned = await Task.detached(priority: .userInitiated) {
                SteamCMDManager.scanDownloadedWorkshopItems(at: roots)
            }.value
            guard !Task.isCancelled else { return }
            items = scanned
            await WallpaperLibraryModel.shared.synchronize(roots: roots)
        }
    }

    private func syncSubscriptions() {
        guard !isUpdatingSubscriptions else { return }
        isUpdatingSubscriptions = true
        browserErrorMessage = nil
        Task {
            do {
                try await steamManager.updateWallpaperEngineSubscriptions()
                items = steamManager.scanDownloadedWorkshopItems()
            } catch {
                browserErrorMessage = error.localizedDescription
                browserShowingError = true
            }
            isUpdatingSubscriptions = false
        }
    }

    private func applyFiltersAndSorting() -> [WorkshopItem] {
        var result = items
        if !search.isEmpty {
            result = result.filter { item in
                let title = item.metadata.title ?? ""
                let tags = (item.metadata.tags ?? []).joined(separator: ", ")
                return title.localizedCaseInsensitiveContains(search)
                    || tags.localizedCaseInsensitiveContains(search)
            }
        }
        // Filter by selected type
        if typeFilter != .all {
            result = result.filter { $0.typeTag == typeFilter.rawValue }
        }
        switch sortMode {
        case .downloadNewest:
            result.sort { ($0.downloadDate ?? .distantPast) > ($1.downloadDate ?? .distantPast) }
        case .downloadOldest:
            result.sort { ($0.downloadDate ?? .distantPast) < ($1.downloadDate ?? .distantPast) }
        case .titleAZ:
            result.sort {
                ($0.metadata.title ?? $0.folderURL.lastPathComponent)
                    .localizedCaseInsensitiveCompare(
                        $1.metadata.title ?? $1.folderURL.lastPathComponent) == .orderedAscending
            }
        case .titleZA:
            result.sort {
                ($0.metadata.title ?? $0.folderURL.lastPathComponent)
                    .localizedCaseInsensitiveCompare(
                        $1.metadata.title ?? $1.folderURL.lastPathComponent) == .orderedDescending
            }
        }
        return result
    }
}

private struct WorkshopItemCard: View {
    let item: WorkshopItem
    @ObservedObject var steamManager: SteamCMDManager
    /// If non-nil, the card is shown in "assign" mode and will assign the
    /// selected workshop item to this screen when the user taps Set/Assign.
    var assignScreen: NSScreen? = nil
    @EnvironmentObject private var extractor: PackageExtractor
    @Environment(\.dismiss) private var dismiss
    /// Optional closure to call to request closing the parent manager when embedded
    var onClose: (() -> Void)? = nil
    @State private var confirmingDelete: Bool = false
    @State private var opening: Bool = false
    @State private var errorMessage: String?
    @State private var showingError: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    private func requestCloseLocal() {
        if let onClose = onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            previewView

            Text(item.metadata.title ?? item.folderURL.lastPathComponent)
                .font(.headline)
                .lineLimit(2)
                .truncationMode(.tail)

            let extraTags = item.metadata.tags ?? []
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Text(item.typeTag)
                        .font(.caption)
                        .tagStyle(.brandPrimary)
                    ForEach(extraTags, id: \.self) { tag in
                        Text(tag)
                            .font(.caption)
                            .tagStyle(.brandAccent)
                    }
                }
            }
            .frame(height: 24)
            .allowsHitTesting(false)

            actionRow
            .contentShape(Rectangle())
            .zIndex(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
        .alert("Wallpaper Error", isPresented: $showingError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "Unknown error")
        }
    }

    private var actionRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                actionButtons
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    primaryButtons
                }
                HStack(spacing: 8) {
                    secondaryButtons
                }
            }
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        primaryButtons
        secondaryButtons
    }

    @ViewBuilder
    private var primaryButtons: some View {
        Button("Play") {
            do {
                let project = try WallpaperProjectLoader.loadProject(at: item.folderURL)
                WallpaperPlayerWindow.open(project: project)
            } catch {
                errorMessage = error.localizedDescription
                showingError = true
            }
        }
        .buttonStyle(.bordered)

        Button(assignScreen != nil ? "Assign" : "Set") {
            if let screen = assignScreen {
                let id = WallpaperDisplayAssignments.shared.id(for: screen)
                print("[WorkshopManager] Assigning workshop item to screen id=\(id) -> \(item.folderURL.path)")
                WallpaperDisplayAssignments.shared.setProjectPath(item.folderURL.path, for: screen)
                print("[WorkshopManager] Current assignments: \(WallpaperDisplayAssignments.shared.allAssignments())")
                if WallpaperDesktopPlayer.shared.isActive, let active = WallpaperDesktopPlayer.shared.activeProject {
                    print("[WorkshopManager] Restarting desktop player to apply assignments")
                    WallpaperDesktopPlayer.shared.start(project: active)
                }
                requestCloseLocal()
            } else {
                do {
                    let project = try WallpaperProjectLoader.loadProject(at: item.folderURL)
                    WallpaperDesktopPlayer.shared.start(project: project)
                } catch {
                    errorMessage = error.localizedDescription
                    showingError = true
                }
            }
        }
        .buttonStyle(.borderedProminent)

        if let firstPKG = item.pkgFiles.first {
            Button(opening ? "Opening…" : "Open") {
                print("[WorkshopManager] Button clicked! opening=\(opening)")
                guard !opening else {
                    print("[WorkshopManager] Already opening, ignoring click")
                    return
                }
                opening = true
                print("[WorkshopManager] Set opening=true, PKG path: \(firstPKG.path)")
                print(
                    "[WorkshopManager] PKG exists: \(FileManager.default.fileExists(atPath: firstPKG.path))"
                )
                Task {
                    print("[WorkshopManager] Task started")
                    do {
                        print("[WorkshopManager] Calling extractPackage...")
                        try await extractor.extractPackage(from: firstPKG)
                        print("[WorkshopManager] Successfully extracted package")
                        await MainActor.run {
                            print("[WorkshopManager] Dismissing view")
                            requestCloseLocal()
                        }
                    } catch {
                        print(
                            "[WorkshopManager] Extraction failed: \(error.localizedDescription)"
                        )
                        await MainActor.run {
                            opening = false
                            errorMessage = error.localizedDescription
                            showingError = true
                        }
                    }
                }
            }
            .buttonStyle(.bordered)
            .disabled(opening)
        }
    }

    @ViewBuilder
    private var secondaryButtons: some View {
        Button {
            print("[WorkshopManager] Reveal button clicked for: \(item.folderURL.path)")
            NSWorkspace.shared.activateFileViewerSelecting([item.folderURL])
        } label: {
            Image(systemName: "folder")
        }

        Button(role: .destructive) {
            print(
                "[WorkshopManager] Delete button clicked for: \(item.folderURL.lastPathComponent)"
            )
            confirmingDelete = true
        } label: {
            Image(systemName: "trash")
        }
        .help("Delete this workshop item (moves to Trash if possible)")
        .alert("Delete Workshop Item?", isPresented: $confirmingDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                do {
                    print("[WorkshopManager] Deleting item: \(item.folderURL.path)")
                    try steamManager.deleteWorkshopItem(at: item.folderURL)
                    NotificationCenter.default.post(
                        name: .workshopItemsChanged, object: nil)
                    print("[WorkshopManager] Successfully deleted item")
                } catch {
                    print("[WorkshopManager] Delete failed: \(error.localizedDescription)")
                    NSSound.beep()
                }
            }
        } message: {
            Text(
                "This will remove the folder \(item.folderURL.lastPathComponent) and its contents."
            )
        }
    }

    @ViewBuilder
    private var previewView: some View {
        GeometryReader { proxy in
            ZStack {
                if item.isAnimatedPreview, let url = item.previewURL {
                    AnimatedImageView(url: url)
                        .frame(width: proxy.size.width, height: 140)
                } else if let url = item.previewURL {
                    WorkshopStaticThumbnail(url: url)
                        .frame(width: proxy.size.width, height: 140)
                } else {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.brandSurface(colorScheme).opacity(0.35))
                    Image(systemName: "photo")
                        .font(.system(size: 40))
                        .foregroundColor(.brandPrimary)
                }
            }
            .frame(width: proxy.size.width, height: 140)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .frame(height: 140)
        .allowsHitTesting(false)
    }
}

private struct WorkshopStaticThumbnail: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .clipped()
        .task(id: url) {
            image = await WorkshopThumbnailCache.shared.image(for: url)
        }
    }
}

private actor WorkshopThumbnailCache {
    static let shared = WorkshopThumbnailCache()
    private let cache = NSCache<NSURL, NSImage>()

    func image(for url: URL) -> NSImage? {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        guard let image = NSImage(contentsOf: url) else { return nil }
        cache.totalCostLimit = 96 * 1_024 * 1_024
        cache.setObject(image, forKey: url as NSURL)
        return image
    }
}

extension Notification.Name {
    static let workshopItemsChanged = Notification.Name("WorkshopItemsChanged")
}

// MARK: - AnimatedImageView for GIF playback
// MARK: - WorkshopBrowserView (embedded Steam Workshop browser)
private struct WorkshopBrowserView: NSViewRepresentable {
    let initialURL: URL
    let onURLSelected: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onURLSelected: onURLSelected) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        webView.load(URLRequest(url: initialURL))
        context.coordinator.webView = webView
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if webView.url == nil {
            webView.load(URLRequest(url: initialURL))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var onURLSelected: (URL) -> Void
        weak var webView: WKWebView?

        init(onURLSelected: @escaping (URL) -> Void) {
            self.onURLSelected = onURLSelected
        }

        func webView(
            _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            if navigationAction.navigationType == .linkActivated,
                let url = navigationAction.request.url
            {
                if url.path.contains("filedetails") || (url.query?.contains("id=") ?? false) {
                    onURLSelected(url)
                }
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if let url = webView.url {
                if url.path.contains("filedetails") || (url.query?.contains("id=") ?? false) {
                    onURLSelected(url)
                }
            }
        }
    }
}

private struct AnimatedImageView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> NSImageView {
        let imageView = NSImageView()
        imageView.imageScaling = .scaleAxesIndependently
        imageView.animates = true
        imageView.wantsLayer = true
        imageView.layer?.masksToBounds = true
        return imageView
    }

    func updateNSView(_ nsView: NSImageView, context: Context) {
        if let image = NSImage(contentsOf: url) {
            nsView.image = image
        }
    }
}
