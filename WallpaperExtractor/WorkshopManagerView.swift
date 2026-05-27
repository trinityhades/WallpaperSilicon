import AppKit
import SwiftUI
import WebKit

struct WorkshopManagerView: View {
    @ObservedObject var steamManager: SteamCMDManager
    @EnvironmentObject private var extractor: PackageExtractor
    @Environment(\.dismiss) private var dismiss
    @State private var items: [WorkshopItem] = []
    @State private var search: String = ""
    @State private var sortMode: SortMode = .downloadNewest
    @State private var typeFilter: TypeFilter = .all
    @State private var panelMode: PanelMode = .local
    @State private var browserSelectedURL: URL?
    @State private var browserSelectedWorkshopID: String?
    @State private var browserURLField: String = ""
    @State private var browserDownloading: Bool = false
    @State private var browserErrorMessage: String?
    @State private var browserShowingError: Bool = false
    @State private var subscribedIDs: [String] = []
    @State private var scanningSubscriptions: Bool = false
    @State private var subscriptionRemoteCache: [String: (title: String, image: NSImage?)] = [:]

    enum SortMode: String, CaseIterable, Identifiable {
        case downloadNewest = "Download Date (Newest)"
        case downloadOldest = "Download Date (Oldest)"
        case titleAZ = "Title A–Z"
        case titleZA = "Title Z–A"
        var id: String { rawValue }
    }

    enum PanelMode: String, CaseIterable, Identifiable {
        case local = "Local"
        case subscriptions = "Subscriptions"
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
            HStack {
                Image(systemName: "rectangle.grid.2x2.fill")
                    .font(.system(size: 28))
                    .foregroundColor(.accentColor)
                Text("Workshop Items")
                    .font(.title2).bold()
                Spacer()
                Button("Close") { dismiss() }
            }

            HStack {
                Picker("View", selection: $panelMode) {
                    ForEach(PanelMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                Spacer()
            }

            panelContent()
        }
        .padding()
        .frame(width: 900, height: .infinity)
        .onAppear { loadItems() }
        .onReceive(NotificationCenter.default.publisher(for: .workshopItemsChanged)) { _ in
            loadItems()
        }
    }

    private var workshopBaseURL: URL {
        // If the user selected an explicit workshop folder, prefer that. Otherwise fall back to Steam's workshop cache.
        if let selected = steamManager.selectedAssetRoot {
            return selected
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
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

    @ViewBuilder
    private func panelContent() -> some View {
        switch panelMode {
        case .local:
            localPanel()
        case .subscriptions:
            subscriptionsPanel()
        case .discover:
            discoverPanel()
        }
    }

    @ViewBuilder
    private func localPanel() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Install base / assets selection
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
                    Button("Choose…") {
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
                        NSWorkspace.shared.activateFileViewerSelecting([steamManager.effectiveAppInstallBase])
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

            HStack(spacing: 12) {
                TextField("Search title or tag", text: $search)
                    .textFieldStyle(.roundedBorder)
                Picker("Type", selection: $typeFilter) {
                    ForEach(TypeFilter.allCases) { t in
                        Text(t.rawValue).tag(t)
                    }
                }
                .pickerStyle(.menu)
                Picker("Sort", selection: $sortMode) {
                    ForEach(SortMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                Button("Refresh") { loadItems() }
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
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 240), spacing: 16)], spacing: 16
                    ) {
                        ForEach(filtered) { item in
                            WorkshopItemCard(item: item, steamManager: steamManager)
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func subscriptionsPanel() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Refresh Subscriptions") {
                    scanningSubscriptions = true
                    Task {
                        subscribedIDs = steamManager.scanSubscribedWorkshopIDs()
                        scanningSubscriptions = false
                    }
                }
                Spacer()
                Button("Open in Browser") {
                    if let url = URL(string: "https://steamcommunity.com/profiles/76561198122474412/myworkshopfiles/?appid=431960&browsefilter=mysubscriptions") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }

            if scanningSubscriptions {
                ProgressView("Scanning subscriptions…")
                    .frame(maxWidth: .infinity, alignment: .center)
            } else if subscribedIDs.isEmpty {
                Text("No subscriptions found. Try refreshing or use Discover.")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(subscribedIDs, id: \.self) { id in
                            subscriptionRow(id: id)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func subscriptionRowDetails(
        id: String
    ) -> (localDir: URL, titleText: String, previewImage: NSImage?, projectJSON: URL) {
        let localDir = workshopBaseURL.appendingPathComponent(id)
        let projectJSON = localDir.appendingPathComponent("project.json")
        var titleText = id
        var previewImage: NSImage? = nil

        if FileManager.default.fileExists(atPath: projectJSON.path) {
            if let data = try? Data(contentsOf: projectJSON),
               let meta = try? JSONDecoder().decode(ProjectMetadata.self, from: data) {
                titleText = meta.title ?? id
                if let previewName = meta.preview {
                    let previewURL = localDir.appendingPathComponent(previewName)
                    if let imgData = try? Data(contentsOf: previewURL), let img = NSImage(data: imgData) {
                        previewImage = img
                    }
                }
            }
        } else if let cached = subscriptionRemoteCache[id] {
            titleText = cached.title
            previewImage = cached.image
        }

        return (localDir, titleText, previewImage, projectJSON)
    }

    @ViewBuilder
    private func subscriptionRow(id: String) -> some View {
        let row = subscriptionRowDetails(id: id)

        HStack(spacing: 12) {
            if let img = row.previewImage {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 120, height: 68)
                    .clipped()
                    .cornerRadius(6)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.secondary.opacity(0.1))
                        .frame(width: 120, height: 68)
                    Image(systemName: "photo")
                        .font(.system(size: 24))
                        .foregroundColor(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(row.titleText)
                    .font(.headline)
                    .lineLimit(2)
                    .truncationMode(.tail)
                Text("ID: \(id)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            if FileManager.default.fileExists(atPath: row.localDir.path) {
                Button("Reveal") {
                    NSWorkspace.shared.activateFileViewerSelecting([row.localDir])
                }
            } else {
                Button("Download") {
                    Task {
                        do {
                            _ = try await steamManager.downloadWorkshopItem(workshopID: id)
                            items = steamManager.scanDownloadedWorkshopItems()
                        } catch {
                            browserErrorMessage = error.localizedDescription
                            browserShowingError = true
                        }
                    }
                }
            }

            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(id, forType: .string)
            }
        }
        .onAppear {
            if !FileManager.default.fileExists(atPath: row.projectJSON.path) && subscriptionRemoteCache[id] == nil {
                Task {
                    let meta = await steamManager.fetchRemoteWorkshopMetadata(workshopID: id)
                    var img: NSImage? = nil
                    if let imgURL = meta.imageURL {
                        do {
                            let (data, _) = try await URLSession.shared.data(from: imgURL)
                            img = NSImage(data: data)
                        } catch {
                            img = nil
                        }
                    }
                    await MainActor.run {
                        subscriptionRemoteCache[id] = (meta.title ?? id, img)
                    }
                }
            }
        }
        .padding(.vertical, 6)
        Divider()
    }

    @ViewBuilder
    private func discoverPanel() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            WorkshopBrowserView(initialURL: discoverURL) { selected in
                browserSelectedURL = selected
                if let id = try? steamManager.parseWorkshopURL(selected.absoluteString) {
                    browserSelectedWorkshopID = id
                } else {
                    browserSelectedWorkshopID = nil
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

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
                if let id = browserSelectedWorkshopID {
                    Button(browserDownloading ? "Downloading…" : "Download Selected") {
                        guard !browserDownloading else { return }
                        browserDownloading = true
                        browserErrorMessage = nil
                        Task {
                            do {
                                _ = try await steamManager.downloadWorkshopItem(workshopID: id)
                                items = steamManager.scanDownloadedWorkshopItems()
                            } catch {
                                browserErrorMessage = error.localizedDescription
                                browserShowingError = true
                            }
                            browserDownloading = false
                        }
                    }
                    .disabled(browserDownloading)
                }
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
        }
    }

    private func loadItems() {
        items = steamManager.scanDownloadedWorkshopItems()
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
    @EnvironmentObject private var extractor: PackageExtractor
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDelete: Bool = false
    @State private var opening: Bool = false
    @State private var errorMessage: String?
    @State private var showingError: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if item.isAnimatedPreview, let url = item.previewURL {
                AnimatedImageView(url: url)
                    .frame(height: 140)
                    .clipped()
                    .cornerRadius(8)
                    .allowsHitTesting(false)
            } else if let img = item.previewImage {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(height: 140)
                    .clipped()
                    .cornerRadius(8)
                    .allowsHitTesting(false)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.secondary.opacity(0.1))
                        .frame(height: 140)
                    Image(systemName: "photo")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                }
                .allowsHitTesting(false)
            }

            Text(item.metadata.title ?? item.folderURL.lastPathComponent)
                .font(.headline)
                .lineLimit(2)
                .truncationMode(.tail)

            let extraTags = item.metadata.tags ?? []
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Text(item.typeTag)
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.20))
                        .cornerRadius(6)
                    ForEach(extraTags, id: \.self) { tag in
                        Text(tag)
                            .font(.caption)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.15))
                            .cornerRadius(6)
                    }
                }
            }
            .frame(height: 24)
            .allowsHitTesting(false)

            HStack {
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

                Button("Set") {
                    do {
                        let project = try WallpaperProjectLoader.loadProject(at: item.folderURL)
                        WallpaperDesktopPlayer.shared.start(project: project)
                    } catch {
                        errorMessage = error.localizedDescription
                        showingError = true
                    }
                }
                .buttonStyle(.bordered)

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
                                    dismiss()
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
                    .buttonStyle(.borderedProminent)
                    .disabled(opening)
                } else {
                    Text("No .pkg found")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("Reveal") {
                    print("[WorkshopManager] Reveal button clicked for: \(item.folderURL.path)")
                    NSWorkspace.shared.activateFileViewerSelecting([item.folderURL])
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
            .contentShape(Rectangle())
            .zIndex(1)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2)))
        .alert("Wallpaper Error", isPresented: $showingError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "Unknown error")
        }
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
        guard webView.url != initialURL else { return }
        webView.load(URLRequest(url: initialURL))
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var onURLSelected: (URL) -> Void
        weak var webView: WKWebView?

        init(onURLSelected: @escaping (URL) -> Void) {
            self.onURLSelected = onURLSelected
        }

        func webView(
            _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if navigationAction.navigationType == .linkActivated,
               let url = navigationAction.request.url {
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
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.animates = true
        return imageView
    }

    func updateNSView(_ nsView: NSImageView, context: Context) {
        if let image = NSImage(contentsOf: url) {
            nsView.image = image
        }
    }
}
