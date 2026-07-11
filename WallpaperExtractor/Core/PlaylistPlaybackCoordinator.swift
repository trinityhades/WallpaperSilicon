import AppKit
import Combine
import Foundation

@MainActor
final class PlaylistPlaybackCoordinator: ObservableObject {
    static let shared = PlaylistPlaybackCoordinator()

    @Published private(set) var activePlaylistID: UUID?
    @Published private(set) var nextTransitionAt: Date?
    @Published private(set) var errorMessage: String?

    private let store = WallpaperLibraryStore.shared
    private var timer: Timer?
    private var preloadedProject: WallpaperProject?
    private var preloadedWallpaperID: String?

    private init() {}

    func start(_ playlist: PlaylistRecord) {
        activePlaylistID = playlist.id
        nextTransitionAt = Date().addingTimeInterval(max(60, playlist.intervalSeconds))
        installTimer()
        Task { await playCurrent(playlistID: playlist.id) }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        activePlaylistID = nil
        nextTransitionAt = nil
        preloadedProject = nil
        preloadedWallpaperID = nil
    }

    func next() {
        guard let activePlaylistID else { return }
        Task { await advance(playlistID: activePlaylistID, delta: 1) }
    }

    func previous() {
        guard let activePlaylistID else { return }
        Task { await advance(playlistID: activePlaylistID, delta: -1) }
    }

    private func installTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() async {
        guard let activePlaylistID,
            let nextTransitionAt,
            let playlist = try? await store.playlists().first(where: { $0.id == activePlaylistID })
        else { return }

        let remaining = nextTransitionAt.timeIntervalSinceNow
        if remaining <= 0 {
            await advance(playlistID: activePlaylistID, delta: 1)
        } else if remaining <= 10, preloadedProject == nil {
            await preloadNext(in: playlist)
        }
    }

    private func playCurrent(playlistID: UUID) async {
        guard let playlist = try? await store.playlists().first(where: { $0.id == playlistID }),
            !playlist.wallpaperIDs.isEmpty
        else { return }
        await play(index: playlist.currentIndex, in: playlist)
    }

    private func advance(playlistID: UUID, delta: Int) async {
        guard var playlist = try? await store.playlists().first(where: { $0.id == playlistID }),
            !playlist.wallpaperIDs.isEmpty
        else { return }

        let count = playlist.wallpaperIDs.count
        if playlist.order == .shuffled, delta > 0, count > 1 {
            var next = Int.random(in: 0..<count)
            if next == playlist.currentIndex { next = (next + 1) % count }
            playlist.currentIndex = next
        } else {
            playlist.currentIndex = (playlist.currentIndex + delta + count) % count
        }
        playlist.lastAdvancedAt = Date()
        try? await store.save(playlist)
        await play(index: playlist.currentIndex, in: playlist)
        nextTransitionAt = Date().addingTimeInterval(max(60, playlist.intervalSeconds))
    }

    private func preloadNext(in playlist: PlaylistRecord) async {
        guard !playlist.wallpaperIDs.isEmpty else { return }
        let nextIndex = (playlist.currentIndex + 1) % playlist.wallpaperIDs.count
        let wallpaperID = playlist.wallpaperIDs[nextIndex]
        guard let record = try? await store.wallpaper(id: wallpaperID) else { return }
        preloadedProject = try? record.loadProject()
        preloadedWallpaperID = wallpaperID
    }

    private func play(index: Int, in playlist: PlaylistRecord) async {
        let normalized = max(0, min(index, playlist.wallpaperIDs.count - 1))
        let wallpaperID = playlist.wallpaperIDs[normalized]
        let project: WallpaperProject?
        if preloadedWallpaperID == wallpaperID {
            project = preloadedProject
        } else if let record = try? await store.wallpaper(id: wallpaperID) {
            project = try? record.loadProject()
        } else {
            project = nil
        }
        preloadedProject = nil
        preloadedWallpaperID = nil

        guard let project else {
            errorMessage = "The next wallpaper could not be loaded."
            return
        }

        switch playlist.target {
        case .allDisplays:
            WallpaperDesktopPlayer.shared.start(project: project)
        case .display(let displayID):
            if let screen = NSScreen.screens.first(where: {
                WallpaperDisplayAssignments.shared.id(for: $0) == displayID
            }) {
                WallpaperDisplayAssignments.shared.setProjectPath(project.rootURL.path, for: screen)
            }
            if let active = WallpaperDesktopPlayer.shared.activeProject {
                WallpaperDesktopPlayer.shared.start(project: active)
            } else {
                WallpaperDesktopPlayer.shared.start(project: project)
            }
        }
        try? await store.markPlayed(id: wallpaperID)
        WallpaperLibraryModel.shared.load()
        errorMessage = nil
    }
}
