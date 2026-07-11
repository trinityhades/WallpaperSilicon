import AppKit
import SwiftUI

struct WallpaperPlaylistsView: View {
    @EnvironmentObject private var library: WallpaperLibraryModel
    @StateObject private var playback = PlaylistPlaybackCoordinator.shared
    @State private var selectedID: UUID?
    @State private var showingCreate = false
    @State private var newName = ""

    var body: some View {
        NavigationSplitView {
            List(selection: $selectedID) {
                ForEach(library.playlists) { playlist in
                    Label(playlist.name, systemImage: "music.note.list")
                        .tag(playlist.id)
                        .contextMenu {
                            Button("Delete", role: .destructive) {
                                library.deletePlaylist(playlist)
                            }
                        }
                }
            }
            .navigationTitle("Playlists")
            .safeAreaInset(edge: .bottom) {
                Button {
                    newName = ""
                    showingCreate = true
                } label: {
                    Label("New Playlist", systemImage: "plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .padding(12)
                .background(.bar)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 230)
        } detail: {
            if let playlist = library.playlists.first(where: { $0.id == selectedID }) {
                WallpaperPlaylistEditor(playlist: playlist)
            } else {
                ContentUnavailableView(
                    "Choose a Playlist",
                    systemImage: "music.note.list",
                    description: Text("Create a playlist to rotate wallpapers on all displays or one display."))
            }
        }
        .alert("New Playlist", isPresented: $showingCreate) {
            TextField("Playlist name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                let playlist = PlaylistRecord(name: name.isEmpty ? "My Playlist" : name)
                library.save(playlist)
                selectedID = playlist.id
            }
        }
        .onAppear {
            if selectedID == nil { selectedID = library.playlists.first?.id }
        }
    }
}

private struct WallpaperPlaylistEditor: View {
    let playlist: PlaylistRecord
    @EnvironmentObject private var library: WallpaperLibraryModel
    @StateObject private var playback = PlaylistPlaybackCoordinator.shared
    @State private var draft: PlaylistRecord
    @State private var showingWallpaperPicker = false

    init(playlist: PlaylistRecord) {
        self.playlist = playlist
        _draft = State(initialValue: playlist)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                TextField("Playlist name", text: $draft.name)
                    .textFieldStyle(.plain)
                    .font(.largeTitle.bold())
                Spacer()
                if playback.activePlaylistID == draft.id {
                    Button("Stop", role: .destructive) { playback.stop() }
                } else {
                    Button("Play") {
                        library.save(draft)
                        playback.start(draft)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.wallpaperIDs.isEmpty)
                }
            }

            HStack(spacing: 18) {
                Picker("Order", selection: $draft.order) {
                    Text("In Order").tag(PlaylistOrder.sequential)
                    Text("Shuffle").tag(PlaylistOrder.shuffled)
                }
                Picker("Display", selection: $draft.target) {
                    Text("All Displays").tag(PlaylistTarget.allDisplays)
                    ForEach(NSScreen.screens, id: \.self) { screen in
                        Text(screen.localizedName).tag(
                            PlaylistTarget.display(WallpaperDisplayAssignments.shared.id(for: screen)))
                    }
                }
                Stepper(value: $draft.intervalSeconds, in: 60...86_400, step: 300) {
                    Text("Every \(durationText(draft.intervalSeconds))")
                }
                Spacer()
            }

            Divider()

            HStack {
                Text("Wallpapers")
                    .font(.title2.bold())
                Spacer()
                Button {
                    showingWallpaperPicker = true
                } label: {
                    Label("Add Wallpapers", systemImage: "plus")
                }
            }

            if draft.wallpaperIDs.isEmpty {
                ContentUnavailableView(
                    "Empty Playlist",
                    systemImage: "photo.stack",
                    description: Text("Add wallpapers from your library to begin."))
            } else {
                List {
                    ForEach(Array(draft.wallpaperIDs.enumerated()), id: \.element) { index, id in
                        if let record = library.wallpapers.first(where: { $0.id == id }) {
                            HStack {
                                Text("\(index + 1)")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28, alignment: .trailing)
                                VStack(alignment: .leading) {
                                    Text(record.title)
                                    Text(record.kind.displayName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    draft.wallpaperIDs.removeAll { $0 == id }
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .onMove { offsets, destination in
                        draft.wallpaperIDs.move(fromOffsets: offsets, toOffset: destination)
                    }
                }
            }

            HStack {
                if playback.activePlaylistID == draft.id {
                    Button { playback.previous() } label: { Label("Previous", systemImage: "backward.fill") }
                    Button { playback.next() } label: { Label("Next", systemImage: "forward.fill") }
                    if let date = playback.nextTransitionAt {
                        Text("Next change \(date, style: .relative)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Save") { library.save(draft) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .sheet(isPresented: $showingWallpaperPicker) {
            PlaylistWallpaperPicker(selection: $draft.wallpaperIDs)
                .environmentObject(library)
        }
        .onChange(of: playlist) { _, updated in draft = updated }
    }

    private func durationText(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes) min" }
        let hours = Double(minutes) / 60
        return hours.rounded() == hours ? "\(Int(hours)) hr" : String(format: "%.1f hr", hours)
    }
}

private struct PlaylistWallpaperPicker: View {
    @Binding var selection: [String]
    @EnvironmentObject private var library: WallpaperLibraryModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Add Wallpapers").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
            }
            .padding()
            Divider()
            List(library.wallpapers) { record in
                Toggle(isOn: Binding(
                    get: { selection.contains(record.id) },
                    set: { enabled in
                        if enabled, !selection.contains(record.id) { selection.append(record.id) }
                        if !enabled { selection.removeAll { $0 == record.id } }
                    })) {
                    VStack(alignment: .leading) {
                        Text(record.title)
                        Text(record.kind.displayName).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(width: 520, height: 560)
    }
}
