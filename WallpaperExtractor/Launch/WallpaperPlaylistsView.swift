import AppKit
import SwiftUI

struct WallpaperPlaylistsView: View {
    @EnvironmentObject private var library: WallpaperLibraryModel
    @ObservedObject private var playback = PlaylistPlaybackCoordinator.shared
    @State private var selectedID: UUID?
    @State private var showsCreate = false
    @State private var newName = ""
    @State private var pendingDeletion: PlaylistRecord?

    private var selection: PlaylistRecord? {
        library.playlists.first { $0.id == selectedID }
    }

    var body: some View {
        Group {
            if library.playlists.isEmpty {
                ContentUnavailableView {
                    Label("Change wallpapers automatically", systemImage: "rectangle.stack")
                } description: {
                    Text("A playlist rotates through your favorite wallpapers on a schedule, on one display or all of them.")
                } actions: {
                    Button("New Playlist") { create() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
            } else {
                HStack(spacing: 0) {
                    list.frame(width: 240)
                    Divider()
                    if let selection {
                        PlaylistEditor(playlist: selection).id(selection.id)
                    } else {
                        ContentUnavailableView("Choose a playlist", systemImage: "rectangle.stack")
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Playlists")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(action: create) { Label("New Playlist", systemImage: "plus") }.help("New playlist")
            }
        }
        .alert("New Playlist", isPresented: $showsCreate) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                let playlist = PlaylistRecord(name: name.isEmpty ? "My Playlist" : name)
                library.save(playlist)
                selectedID = playlist.id
            }
        }
        .confirmationDialog(
            "Delete “\(pendingDeletion?.name ?? "")”?",
            isPresented: Binding(
                get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
            presenting: pendingDeletion
        ) { playlist in
            Button("Delete Playlist", role: .destructive) {
                if playback.activePlaylistID == playlist.id { playback.stop() }
                library.deletePlaylist(playlist)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The wallpapers stay in your library.")
        }
        .onAppear(perform: selectDefault)
        .onChange(of: library.playlists.map(\.id)) { selectDefault() }
    }

    private var list: some View {
        List(selection: $selectedID) {
            ForEach(library.playlists) { playlist in
                HStack(spacing: 10) {
                    WallpaperThumbnailView(url: cover(of: playlist))
                        .frame(width: 44, height: 30)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(playlist.name).lineLimit(1)
                        Text("\(playlist.wallpaperIDs.count) wallpaper\(playlist.wallpaperIDs.count == 1 ? "" : "s")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if playback.activePlaylistID == playlist.id {
                        Image(systemName: "play.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityLabel("Playing")
                    }
                }
                .padding(.vertical, 3)
                .tag(playlist.id)
                .contextMenu {
                    Button("Delete Playlist…", role: .destructive) { pendingDeletion = playlist }
                }
            }
        }
        .listStyle(.inset)
        .onDeleteCommand { pendingDeletion = selection }
    }

    private func cover(of playlist: PlaylistRecord) -> URL? {
        guard let first = playlist.wallpaperIDs.first else { return nil }
        return library.wallpapers.first { $0.id == first }?.previewURL
    }

    private func create() {
        newName = ""
        showsCreate = true
    }

    private func selectDefault() {
        if selection == nil { selectedID = library.playlists.first?.id }
    }
}

/// Edits save by themselves a moment after they are made.
private struct PlaylistEditor: View {
    let playlist: PlaylistRecord
    @EnvironmentObject private var library: WallpaperLibraryModel
    @ObservedObject private var playback = PlaylistPlaybackCoordinator.shared
    @State private var draft: PlaylistRecord
    @State private var saved: PlaylistRecord
    @State private var saveTask: Task<Void, Never>?
    @State private var showsPicker = false

    init(playlist: PlaylistRecord) {
        self.playlist = playlist
        _draft = State(initialValue: playlist)
        _saved = State(initialValue: playlist)
    }

    private var isPlaying: Bool { playback.activePlaylistID == draft.id }

    private static let intervals: [(title: String, seconds: TimeInterval)] = [
        ("Every minute", 60), ("Every 5 minutes", 300), ("Every 15 minutes", 900),
        ("Every 30 minutes", 1_800), ("Every hour", 3_600), ("Every 3 hours", 10_800),
        ("Every 6 hours", 21_600), ("Every 12 hours", 43_200), ("Every day", 86_400),
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                TextField("Playlist name", text: $draft.name)
                    .textFieldStyle(.plain)
                    .font(.title.bold())
                Spacer()
                if isPlaying {
                    Button("Previous", systemImage: "backward.fill") { playback.previous() }
                    Button("Next", systemImage: "forward.fill") { playback.next() }
                    Button("Stop", systemImage: "stop.fill") { playback.stop() }
                } else {
                    Button("Play", systemImage: "play.fill", action: play)
                        .buttonStyle(.borderedProminent)
                        .disabled(draft.wallpaperIDs.isEmpty)
                }
            }
            .labelStyle(PlaylistButtonLabelStyle())
            .controlSize(.large)
            .padding(20)

            options.padding(.horizontal, 20).padding(.bottom, 16)
            Divider()
            wallpapers
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showsPicker) {
            WallpaperPickerSheet(title: "Add to “\(draft.name)”", selection: $draft.wallpaperIDs)
                .environmentObject(library)
        }
        .onChange(of: draft) { scheduleSave() }
        // Playback moves the current position in the stored copy; take it unless edits are waiting.
        .onChange(of: playlist) { _, updated in
            guard draft == saved else { return }
            saved = updated
            draft = updated
        }
        .onDisappear(perform: saveNow)
    }

    private var options: some View {
        HStack(spacing: 20) {
            Picker("Change", selection: $draft.intervalSeconds) {
                ForEach(Self.intervals, id: \.seconds) { Text($0.title).tag($0.seconds) }
                if !Self.intervals.contains(where: { $0.seconds == draft.intervalSeconds }) {
                    Text("Every \(Int(draft.intervalSeconds / 60)) minutes").tag(draft.intervalSeconds)
                }
            }
            Picker("Order", selection: $draft.order) {
                Text("In order").tag(PlaylistOrder.sequential)
                Text("Shuffle").tag(PlaylistOrder.shuffled)
            }
            Picker("Show on", selection: $draft.target) {
                Text("All displays").tag(PlaylistTarget.allDisplays)
                ForEach(NSScreen.screens, id: \.self) { screen in
                    Text(screen.localizedName).tag(
                        PlaylistTarget.display(WallpaperDisplayAssignments.shared.id(for: screen)))
                }
                if case .display(let id) = draft.target, !NSScreen.screens.contains(where: {
                    WallpaperDisplayAssignments.shared.id(for: $0) == id }) {
                    Text("Disconnected display").tag(draft.target)
                }
            }
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var wallpapers: some View {
        if draft.wallpaperIDs.isEmpty {
            ContentUnavailableView {
                Label("Nothing in this playlist", systemImage: "photo.stack")
            } description: {
                Text("Add at least two wallpapers so there’s something to change between.")
            } actions: {
                Button("Add Wallpapers…") { showsPicker = true }.buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(draft.wallpaperIDs, id: \.self) { id in
                    if let record = library.wallpapers.first(where: { $0.id == id }) {
                        row(record)
                    } else {
                        Label("Wallpaper no longer on this Mac", systemImage: "questionmark.square.dashed")
                            .foregroundStyle(.secondary)
                            .contextMenu { removeButton(id) }
                    }
                }
                .onMove { draft.wallpaperIDs.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { draft.wallpaperIDs.remove(atOffsets: $0) }
            }
            .listStyle(.inset)
            Divider()
            HStack {
                Button("Add Wallpapers…", systemImage: "plus") { showsPicker = true }
                Spacer()
                if isPlaying, let date = playback.nextTransitionAt {
                    Text("Next change in \(date, style: .relative)").monospacedDigit()
                } else {
                    Text("Drag to reorder")
                }
            }
            .foregroundStyle(.secondary)
            .buttonStyle(.borderless)
            .padding(12)
        }
    }

    private func row(_ record: WallpaperRecord) -> some View {
        HStack(spacing: 12) {
            WallpaperThumbnailView(url: record.previewURL)
                .frame(width: 72, height: 45)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title).lineLimit(1)
                Text(record.kind.displayName).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            removeButton(record.id)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Remove from playlist")
        }
        .padding(.vertical, 3)
        .contextMenu { removeButton(record.id) }
    }

    private func removeButton(_ id: String) -> some View {
        Button("Remove", systemImage: "minus.circle") { draft.wallpaperIDs.removeAll { $0 == id } }
    }

    private func play() {
        saveTask?.cancel()
        Task {
            // Playback reads the stored playlist, so it has to be written first.
            let record = merged()
            try? await WallpaperLibraryStore.shared.save(record)
            saved = draft
            playback.start(record)
            library.load()
        }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        guard draft != saved else { return }
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            saveNow()
        }
    }

    private func saveNow() {
        saveTask?.cancel()
        // The playlist may be going away because it was just deleted.
        guard draft != saved, library.playlists.contains(where: { $0.id == draft.id }) else { return }
        library.save(merged())
        saved = draft
    }

    /// Keeps the position playback has reached instead of the one from when editing began.
    private func merged() -> PlaylistRecord {
        var record = draft
        if record.name.trimmingCharacters(in: .whitespaces).isEmpty { record.name = "My Playlist" }
        if let current = library.playlists.first(where: { $0.id == draft.id }) {
            record.currentIndex = current.currentIndex
            record.lastAdvancedAt = current.lastAdvancedAt
        }
        record.currentIndex = min(record.currentIndex, max(0, record.wallpaperIDs.count - 1))
        return record
    }
}

private struct PlaylistButtonLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

/// A searchable grid for choosing several wallpapers.
struct WallpaperPickerSheet: View {
    let title: String
    @Binding var selection: [String]
    @EnvironmentObject private var library: WallpaperLibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.title3.bold()).lineLimit(1)
                Spacer()
                TextField("Search", text: $search).textFieldStyle(.roundedBorder).frame(width: 200)
            }
            .padding(16)
            Divider()
            WallpaperPickerGrid(search: search, isSelected: { selection.contains($0.id) }) { record in
                if selection.contains(record.id) { selection.removeAll { $0 == record.id } }
                else { selection.append(record.id) }
            }
            Divider()
            HStack {
                Text("\(selection.count) chosen").foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 640, height: 560)
    }
}

struct WallpaperPickerGrid: View {
    let search: String
    let isSelected: (WallpaperRecord) -> Bool
    let choose: (WallpaperRecord) -> Void
    @EnvironmentObject private var library: WallpaperLibraryModel

    private var records: [WallpaperRecord] {
        library.wallpapers
            .filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        if records.isEmpty {
            ContentUnavailableView(
                search.isEmpty ? "Your library is empty" : "No results for “\(search)”",
                systemImage: search.isEmpty ? "photo" : "magnifyingglass")
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 12)], spacing: 14) {
                    ForEach(records) { record in
                        let selected = isSelected(record)
                        Button { choose(record) } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                WallpaperThumbnailView(url: record.previewURL)
                                    .aspectRatio(16 / 10, contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 8)
                                            .strokeBorder(selected ? Color.brandPrimary : .clear, lineWidth: 3)
                                    }
                                    .overlay(alignment: .bottomTrailing) {
                                        if selected {
                                            Image(systemName: "checkmark.circle.fill")
                                                .symbolRenderingMode(.palette)
                                                .foregroundStyle(.white, Color.brandPrimary)
                                                .font(.title3)
                                                .padding(7)
                                        }
                                    }
                                Text(record.title).font(.callout).lineLimit(1)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(16)
            }
        }
    }
}
