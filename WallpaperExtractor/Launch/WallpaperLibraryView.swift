import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct WallpaperLibraryView: View {
    @EnvironmentObject private var library: WallpaperLibraryModel
    @EnvironmentObject private var router: AppRouter
    @ObservedObject private var steam = SteamCMDManager.shared
    @ObservedObject private var player = WallpaperDesktopPlayer.shared
    @State private var search = ""
    @State private var filter: Filter = .all
    @State private var ageRatings = AgeRatingFilter.standard
    @State private var showsAgeRatings = false
    @AppStorage("WallpaperSilicon.librarySort") private var sort: LibrarySort = .title
    @AppStorage("WallpaperSilicon.libraryShowsDetails") private var showsDetails = true
    @State private var previewProject: WallpaperProject?
    @State private var pendingDeletion: WallpaperRecord?

    private enum Filter: Hashable {
        case all, favorites
        case kind(WallpaperProjectKind)
    }

    enum LibrarySort: String, CaseIterable, Identifiable {
        case title = "Title", newest = "Recently Added", recent = "Recently Played"
        var id: String { rawValue }
    }

    private func matches(_ record: WallpaperRecord, _ filter: Filter) -> Bool {
        switch filter {
        case .all: return true
        case .favorites: return record.isFavorite
        case .kind(let kind): return record.kind == kind
        }
    }

    private func matchesAgeRating(_ record: WallpaperRecord) -> Bool {
        ageRatings.matches(record.ageRating)
    }

    private var isFiltered: Bool { filter != .all || ageRatings.isActive }

    private func clearFilters() {
        filter = .all
        ageRatings = AgeRatingFilter()
    }

    private var subtitle: String {
        let total = library.wallpapers.count, shown = library.wallpapers.count(where: matchesAgeRating)
        if total == 0 { return "" }
        return shown == total ? "\(total) wallpapers" : "\(shown) of \(total) wallpapers"
    }

    private var visibleWallpapers: [WallpaperRecord] {
        library.wallpapers.filter { record in
            matches(record, filter) && matchesAgeRating(record)
                && (search.isEmpty || record.title.localizedCaseInsensitiveContains(search)
                    || (record.author?.localizedCaseInsensitiveContains(search) ?? false))
        }.sorted { lhs, rhs in
            switch sort {
            case .title: return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            case .newest: return lhs.dateAdded > rhs.dateAdded
            case .recent: return (lhs.lastPlayedAt ?? .distantPast) > (rhs.lastPlayedAt ?? .distantPast)
            }
        }
    }

    private var selection: WallpaperRecord? {
        library.wallpapers.first { $0.id == router.selectedWallpaperID }
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Library")
            .navigationSubtitle(subtitle)
            .searchable(text: $search, placement: .toolbar, prompt: "Title or author")
            .toolbar { toolbar }
            .onChange(of: library.wallpapers.isEmpty, initial: true) { selectDefault() }
            .inspector(isPresented: Binding(
                get: { showsDetails && !library.wallpapers.isEmpty },
                set: { showsDetails = $0 })) {
                WallpaperInspector(
                    record: selection,
                    preview: preview,
                    delete: { pendingDeletion = $0 })
                    .inspectorColumnWidth(min: 260, ideal: 290, max: 360)
            }
            .sheet(item: $previewProject) { project in
                VStack(spacing: 0) {
                    WallpaperProjectPlayerView(project: project)
                    Divider()
                    HStack {
                        Text("Preview").foregroundStyle(.secondary)
                        Spacer()
                        Button("Done") { previewProject = nil }.keyboardShortcut(.cancelAction)
                        Button("Set as Wallpaper") {
                            previewProject = nil
                            if let selection { router.apply(selection) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(12)
                }
                .frame(minWidth: 860, idealWidth: 1000, minHeight: 580, idealHeight: 660)
            }
            .confirmationDialog(
                "Move “\(pendingDeletion?.title ?? "")” to the Trash?",
                isPresented: Binding(
                    get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
                presenting: pendingDeletion
            ) { record in
                Button("Move to Trash", role: .destructive) { delete(record) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("If you’re still subscribed on Steam, the next sync downloads it again.")
            }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Picker("Sort By", selection: $sort) {
                    ForEach(LibrarySort.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.inline)
                Divider()
                Button("Refresh Library") { refresh() }
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down")
            }
            .help("Sort and refresh")

            Menu {
                Button("Import Folder or Package…", systemImage: "folder") { router.importWallpaper() }
                Button("Add from Workshop Link…", systemImage: "link") { router.sheet = .addByLink }
                Divider()
                Button("Sync Subscriptions", systemImage: "arrow.triangle.2.circlepath") {
                    router.syncSubscriptions()
                }
                .disabled(steam.isDownloading)
            } label: {
                Label("Add Wallpapers", systemImage: "plus")
            }
            .help("Add wallpapers")

            Button { showsDetails.toggle() } label: {
                Label("Details", systemImage: "sidebar.trailing")
            }
            .help(showsDetails ? "Hide details" : "Show details")
            .disabled(library.wallpapers.isEmpty)
        }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if library.isLoading && library.wallpapers.isEmpty {
            ProgressView("Loading your wallpapers…")
        } else if let error = library.errorMessage, library.wallpapers.isEmpty {
            ContentUnavailableView {
                Label("Your library couldn’t be opened", systemImage: "exclamationmark.triangle")
            } description: { Text(error) } actions: { Button("Try Again") { refresh() } }
        } else if library.wallpapers.isEmpty {
            emptyLibrary
        } else {
            VStack(spacing: 0) {
                filters
                if visibleWallpapers.isEmpty { noMatches } else { grid }
            }
        }
    }

    private var emptyLibrary: some View {
        ContentUnavailableView {
            Label("Your library is empty", systemImage: "photo.on.rectangle.angled")
        } description: {
            Text("Bring in the wallpapers you’re subscribed to on Steam, or add ones already on this Mac.")
        } actions: {
            Button("Sync Steam Subscriptions") { router.syncSubscriptions() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(steam.isDownloading)
            HStack {
                Button("Browse the Workshop") { router.show(.discover) }
                Button("Import from This Mac…") { router.importWallpaper() }
            }
        }
    }

    @ViewBuilder private var noMatches: some View {
        if !search.isEmpty {
            ContentUnavailableView {
                Label("No results for “\(search)”", systemImage: "magnifyingglass")
            } description: {
                Text(isFiltered ? "Only the chosen filters were searched." : "Check the spelling or try another word.")
            } actions: {
                if isFiltered { Button("Search All Wallpapers", action: clearFilters) }
            }
        } else if ageRatings.isActive, library.wallpapers.contains(where: { matches($0, filter) }) {
            ContentUnavailableView {
                Label("No matching wallpapers", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("Nothing here matches: \(ageRatings.names.formatted(.list(type: .or))).")
            } actions: {
                Button("Show Any Age Rating") { ageRatings = AgeRatingFilter() }
            }
        } else {
            ContentUnavailableView {
                Label("No favorites yet", systemImage: "heart")
            } description: {
                Text("Click the heart on a wallpaper to keep it here.")
            } actions: {
                Button("Show All Wallpapers") { filter = .all }
            }
        }
    }

    private var filters: some View {
        HStack(spacing: 0) {
            kindFilters
            Button { showsAgeRatings.toggle() } label: {
                HStack(spacing: 5) {
                    Text(ageRatings.isActive ? ageRatings.names.joined(separator: ", ") : "Any Age Rating")
                    Image(systemName: "chevron.down").imageScale(.small)
                }
            }
            .fixedSize()
            .help("Choose which age ratings to show")
            .accessibilityLabel("Age Rating")
            .accessibilityValue(ageRatings.isActive ? ageRatings.names.formatted() : "Any")
            // A menu would close after every click.
            .popover(isPresented: $showsAgeRatings, arrowEdge: .bottom) { ageRatingChoices }
            .padding(.trailing, 20)
        }
    }

    private var ageRatingChoices: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Show only").font(.callout).foregroundStyle(.secondary)
            ForEach(WallpaperAgeRating.allCases.map(Optional.some) + [nil], id: \.self) { rating in
                Toggle(isOn: Binding(
                    get: { ageRatings.chosen.contains(rating) },
                    set: { isOn in
                        if isOn { ageRatings.chosen.insert(rating) } else { ageRatings.chosen.remove(rating) }
                    }
                )) {
                    HStack {
                        Text(AgeRatingFilter.name(of: rating))
                        Spacer(minLength: 24)
                        Text("\(library.wallpapers.count { matches($0, filter) && $0.ageRating == rating })")
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            Divider()
            Button("Show Any Age Rating") { ageRatings = AgeRatingFilter() }
                .buttonStyle(.link)
                .disabled(!ageRatings.isActive)
        }
        .toggleStyle(.checkbox)
        .padding(14)
        .frame(width: 210)
    }

    private var kindFilters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("All", .all)
                chip("Favorites", .favorites, systemImage: "heart.fill")
                ForEach([WallpaperProjectKind.scene, .video, .web, .image, .preset], id: \.self) { kind in
                    if library.wallpapers.contains(where: { $0.kind == kind }) {
                        chip(kind.pluralName, .kind(kind), systemImage: kind.systemImage)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
    }

    private func chip(_ title: String, _ value: Filter, systemImage: String? = nil) -> some View {
        FilterChip(
            title: title, systemImage: systemImage,
            count: library.wallpapers.count { matches($0, value) && matchesAgeRating($0) },
            isSelected: filter == value
        ) { filter = value }
    }

    private var grid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170, maximum: 300), spacing: 14)], spacing: 18) {
                    ForEach(visibleWallpapers) { record in
                        WallpaperCard(
                            record: record,
                            isSelected: router.selectedWallpaperID == record.id,
                            isOnDesktop: player.isShowing(record),
                            select: { router.selectedWallpaperID = record.id },
                            preview: { preview(record) })
                            .contextMenu { menu(for: record) }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)
                .padding(.bottom, 20)
            }
            .onChange(of: router.selectedWallpaperID, initial: true) { _, id in
                guard let id else { return }
                proxy.scrollTo(id)
            }
        }
    }

    @ViewBuilder private func menu(for record: WallpaperRecord) -> some View {
        Button("Set as Wallpaper", systemImage: "display") { router.apply(record) }
        if NSScreen.screens.count > 1, player.isActive {
            Menu("Set on One Display") {
                ForEach(NSScreen.screens, id: \.self) { screen in
                    Button(screen.localizedName) { router.apply(record, to: screen) }
                }
            }
        }
        Button("Preview", systemImage: "play.rectangle") { preview(record) }
        Divider()
        Button(record.isFavorite ? "Remove from Favorites" : "Add to Favorites",
            systemImage: record.isFavorite ? "heart.slash" : "heart") {
            library.setFavorite(record, value: !record.isFavorite)
        }
        if !library.playlists.isEmpty {
            Menu("Add to Playlist") {
                ForEach(library.playlists) { playlist in
                    Button(playlist.name) {
                        var updated = playlist
                        updated.wallpaperIDs.append(record.id)
                        library.save(updated)
                        router.notify("Added to “\(playlist.name)”")
                    }
                    .disabled(playlist.wallpaperIDs.contains(record.id))
                }
            }
        }
        Divider()
        if let id = record.workshopID,
            let url = URL(string: "https://steamcommunity.com/sharedfiles/filedetails/?id=\(id)") {
            Button("Open Workshop Page") { NSWorkspace.shared.open(url) }
        }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([record.rootURL]) }
        if let packagePath = record.packagePath {
            Button("Inspect Package") { router.packageToInspect = URL(fileURLWithPath: packagePath) }
        }
        if record.source == .steamWorkshop {
            Divider()
            Button("Move to Trash…", systemImage: "trash", role: .destructive) { pendingDeletion = record }
        }
    }

    // MARK: Actions

    /// Opens on the wallpaper that is playing, so the details panel starts with something useful.
    private func selectDefault() {
        guard selection == nil else { return }
        router.selectedWallpaperID = (library.wallpapers.first(where: player.isShowing)
            ?? visibleWallpapers.first)?.id
    }

    private func refresh() {
        library.load(roots: steam.workshopContentRoots)
    }

    private func preview(_ record: WallpaperRecord) {
        router.selectedWallpaperID = record.id
        router.loadPlayable(record) { previewProject = $0 }
    }

    private func delete(_ record: WallpaperRecord) {
        do {
            try steam.deleteWorkshopItem(at: record.rootURL)
            if router.selectedWallpaperID == record.id { router.selectedWallpaperID = nil }
            refresh()
            router.notify("Moved “\(record.title)” to the Trash", symbol: "trash")
        } catch {
            router.present(error)
        }
    }
}

extension WallpaperDesktopPlayer {
    func isShowing(_ record: WallpaperRecord) -> Bool {
        guard isActive else { return false }
        let assignments = WallpaperDisplayAssignments.shared
        let paths = NSScreen.screens.map { assignments.projectPath(for: $0) }
        if paths.contains(record.rootPath) { return true }
        // Every display has its own wallpaper, so the default one is not on screen.
        guard paths.contains(nil), let activeProject else { return false }
        // A restored wallpaper may play from an extracted copy, so fall back to its name.
        return activeProject.rootURL.path == record.rootPath
            || (activeProject.title == record.title && activeProject.kind == record.kind)
    }
}

private struct WallpaperCard: View {
    let record: WallpaperRecord
    let isSelected: Bool
    let isOnDesktop: Bool
    let select: () -> Void
    let preview: () -> Void

    @EnvironmentObject private var library: WallpaperLibraryModel
    @State private var isHovering = false

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 8) {
                WallpaperThumbnailView(url: record.previewURL, isAnimating: isHovering)
                    .aspectRatio(16 / 10, contentMode: .fit)
                    .overlay(alignment: .topLeading) {
                        if isOnDesktop {
                            Label("On desktop", systemImage: "display")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.brandPrimary, in: Capsule())
                                .padding(8)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(3)
                    .overlay {
                        RoundedRectangle(cornerRadius: 13)
                            .strokeBorder(isSelected ? Color.brandPrimary : .clear, lineWidth: 2.5)
                    }
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.title).fontWeight(.medium).lineLimit(1)
                    HStack(spacing: 4) {
                        Image(systemName: record.kind.systemImage)
                        Text(record.kind.displayName)
                        if record.compatibility == .failed {
                            Text("· Can’t be played").foregroundStyle(Color.brandHighlight)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture(count: 2).onEnded(preview))
        .overlay(alignment: .topTrailing) {
            if isHovering || record.isFavorite {
                Button { library.setFavorite(record, value: !record.isFavorite) } label: {
                    Image(systemName: record.isFavorite ? "heart.fill" : "heart")
                        .foregroundStyle(record.isFavorite ? Color.pink : .white)
                        .frame(width: 28, height: 28)
                        .background(.black.opacity(0.55), in: Circle())
                }
                .buttonStyle(.plain)
                .padding(11)
                .help(record.isFavorite ? "Remove from Favorites" : "Add to Favorites")
                .accessibilityLabel(record.isFavorite ? "Remove from Favorites" : "Add to Favorites")
            }
        }
        .onHover { isHovering = $0 }
        .help(record.title)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(record.title), \(record.kind.displayName)\(isOnDesktop ? ", on desktop" : "")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct WallpaperInspector: View {
    let record: WallpaperRecord?
    let preview: (WallpaperRecord) -> Void
    let delete: (WallpaperRecord) -> Void

    @EnvironmentObject private var library: WallpaperLibraryModel
    @EnvironmentObject private var router: AppRouter
    @ObservedObject private var player = WallpaperDesktopPlayer.shared

    var body: some View {
        if let record {
            ScrollView { details(record).padding(16) }
        } else {
            ContentUnavailableView("No selection", systemImage: "rectangle.dashed",
                description: Text("Click a wallpaper to see its details. Double-click to preview it."))
        }
    }

    private func details(_ record: WallpaperRecord) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Button { preview(record) } label: {
                WallpaperThumbnailView(url: record.previewURL, isAnimating: true)
                    .aspectRatio(16 / 10, contentMode: .fit)
                    .overlay {
                        Image(systemName: "play.fill")
                            .font(.title3)
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.black.opacity(0.5), in: Circle())
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .help("Preview")
            .accessibilityLabel("Preview \(record.title)")
            .id(record.id)

            VStack(alignment: .leading, spacing: 4) {
                Text(record.title).font(.title3.bold()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text([record.author, record.kind.displayName].compactMap { $0 }.joined(separator: " · "))
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 8) {
                applyButton(record)
                HStack(spacing: 8) {
                    Button { preview(record) } label: {
                        Label("Preview", systemImage: "play.rectangle").frame(maxWidth: .infinity)
                    }
                    Button { library.setFavorite(record, value: !record.isFavorite) } label: {
                        Label(record.isFavorite ? "Favorited" : "Favorite",
                            systemImage: record.isFavorite ? "heart.fill" : "heart")
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .controlSize(.large)

            if player.isShowing(record) {
                Button("Adjust Display & Playback…") { router.sheet = .displaySettings }
                    .buttonStyle(.link)
            }

            if record.compatibility == .failed {
                InlineMessage(
                    record.compatibilityMessage ?? "This wallpaper can’t be played.", style: .warning)
            } else if record.kind == .scene {
                Text("Some scene effects may look different than on Windows. Preview it to check.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                row("Added", record.dateAdded.formatted(date: .abbreviated, time: .omitted))
                if let played = record.lastPlayedAt {
                    row("Last played", played.formatted(.relative(presentation: .named)))
                }
                if let rating = record.ageRating { row("Age rating", rating.rawValue) }
                row("Source", record.workshopID == nil ? "This Mac" : "Steam Workshop")
            }
            .font(.callout)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([record.rootURL]) }
                .buttonStyle(.link)
            if let packagePath = record.packagePath {
                Button("Inspect Package") { router.packageToInspect = URL(fileURLWithPath: packagePath) }
                    .buttonStyle(.link)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func applyButton(_ record: WallpaperRecord) -> some View {
        let screens = NSScreen.screens
        if screens.count > 1, player.isActive {
            Menu {
                Button("All Displays") { router.apply(record) }
                Divider()
                ForEach(screens, id: \.self) { screen in
                    Button("Only \(screen.localizedName)") { router.apply(record, to: screen) }
                }
            } label: {
                Label("Set as Wallpaper", systemImage: "display").frame(maxWidth: .infinity)
            } primaryAction: {
                router.apply(record)
            }
            .buttonStyle(.borderedProminent)
            .disabled(record.compatibility == .failed)
        } else {
            Button { router.apply(record) } label: {
                Label("Set as Wallpaper", systemImage: "display").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(record.compatibility == .failed)
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value)
        }
    }
}
