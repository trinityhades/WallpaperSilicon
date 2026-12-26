import AppKit
import Combine
import SwiftUI

enum AppTab: Int, CaseIterable, Identifiable, Hashable {
    case library, discover, playlists, advanced
    var id: Int { rawValue }
}

enum AppSheet: Identifiable, Equatable {
    case onboarding
    case connectSteam(reason: String?)
    /// `syncs` when a subscription sync is waiting for it.
    case steamWebSignIn(syncs: Bool)
    case addByLink
    case displaySettings
    case about

    var id: String {
        switch self {
        case .onboarding: return "onboarding"
        case .connectSteam: return "connectSteam"
        case .steamWebSignIn: return "steamWebSignIn"
        case .addByLink: return "addByLink"
        case .displaySettings: return "displaySettings"
        case .about: return "about"
        }
    }
}

struct AppNotice: Equatable {
    let id = UUID()
    var message: String
    var symbol = "checkmark.circle.fill"
}

/// Where the main window is and what it is showing. Menus, the menu-bar panel and every screen
/// share it, so a command still works when the window was closed.
@MainActor
final class AppRouter: ObservableObject {
    static let shared = AppRouter()

    @Published var tab: AppTab = .library
    @Published var sheet: AppSheet?
    @Published var showsImporter = false
    @Published var showsCommandPalette = false
    @Published var selectedWallpaperID: String?
    @Published var packageToInspect: URL?
    @Published var errorMessage: String?
    @Published private(set) var notice: AppNotice?

    private let steam = SteamCMDManager.shared
    private let library = WallpaperLibraryModel.shared
    private var pendingSteamAction: (@MainActor () -> Void)?
    private var noticeTask: Task<Void, Never>?

    private init() {}

    func show(_ tab: AppTab) {
        self.tab = tab
    }

    func importWallpaper() {
        tab = .library
        showsImporter = true
    }

    func reveal(wallpaperID: String) {
        tab = .library
        selectedWallpaperID = wallpaperID
    }

    func notify(_ message: String, symbol: String = "checkmark.circle.fill") {
        notice = AppNotice(message: message, symbol: symbol)
        AccessibilityNotification.Announcement(message).post()
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            notice = nil
        }
    }

    func present(_ error: Error) {
        if error is CancellationError { return }
        if case SteamProcessRunnerError.cancelled = error { return }
        errorMessage = error.localizedDescription
    }

    // MARK: Wallpaper

    /// Shows a wallpaper on every display, or on one display while the others keep theirs.
    func apply(_ record: WallpaperRecord, to screen: NSScreen? = nil) {
        loadPlayable(record) { [self] project in
            let player = WallpaperDesktopPlayer.shared
            stopPlaylist(targeting: screen)
            if let screen, let active = player.activeProject {
                WallpaperDisplayAssignments.shared.setProjectPath(project.rootURL.path, for: screen)
                player.start(project: active)
                notify("“\(record.title)” is on \(screen.localizedName)", symbol: "display")
            } else {
                WallpaperDisplayAssignments.shared.clearAll()
                player.start(project: project)
                notify("“\(record.title)” is on your desktop", symbol: "display")
            }
            library.markPlayed(record)
        }
    }

    /// Hands over the wallpaper once it can play. A preset may first need its base wallpaper.
    func loadPlayable(_ record: WallpaperRecord, then action: @escaping @MainActor (WallpaperProject) -> Void) {
        do {
            let project = try record.loadProject()
            guard let baseID = project.missingPresetBaseID else { return action(project) }
            withSteam(reason: "“\(record.title)” is a preset. Sign in to download the wallpaper it changes.") { [self] in
                Task {
                    do {
                        try await steam.downloadWorkshopItem(workshopID: baseID, title: record.title)
                        await library.synchronize(roots: steam.workshopContentRoots)
                        action(project)
                    } catch {
                        presentSteam(error, retry: { [self] in loadPlayable(record, then: action) })
                    }
                }
            }
        } catch {
            present(error)
        }
    }

    /// A wallpaper chosen by hand should stay; one playlist on another display can keep going.
    private func stopPlaylist(targeting screen: NSScreen?) {
        let playback = PlaylistPlaybackCoordinator.shared
        guard let id = playback.activePlaylistID else { return }
        if let screen, let playlist = library.playlists.first(where: { $0.id == id }),
            case .display(let displayID) = playlist.target,
            displayID != WallpaperDisplayAssignments.shared.id(for: screen) { return }
        playback.stop()
    }

    // MARK: Steam

    /// Runs `action` once SteamCMD is installed and signed in, asking for whichever is missing.
    func withSteam(reason: String, perform action: @escaping @MainActor () -> Void) {
        guard !steam.isSteamCMDInstalled || steam.needsRosetta || !steam.isLoggedIn else { return action() }
        pendingSteamAction = action
        sheet = .connectSteam(reason: reason)
    }

    /// Closes a sign-in sheet and carries on with what the person was doing. With nothing waiting,
    /// signing in to SteamCMD leads to the website's sign-in, which Discover needs and SteamCMD
    /// cannot share.
    func finishSignIn(offersWebsite: Bool = false) {
        let action = pendingSteamAction
        cancelSignIn()
        guard action != nil || offersWebsite else { return }
        Task {
            // Let the sheet leave first; the next step may need to show another one.
            try? await Task.sleep(for: .milliseconds(400))
            if let action {
                action()
            } else if await !SteamWebSession.isSignedIn(), sheet == nil {
                sheet = .steamWebSignIn(syncs: false)
            }
        }
    }

    func cancelSignIn() {
        pendingSteamAction = nil
        sheet = nil
    }

    func downloadWorkshopItem(id: String, title: String? = nil) {
        withSteam(reason: "Sign in to download this wallpaper.") { [self] in
            Task {
                do {
                    try await steam.downloadWorkshopItem(workshopID: id, title: title)
                    await library.synchronize(roots: steam.workshopContentRoots)
                    if let record = library.wallpapers.first(where: { $0.workshopID == id }) {
                        selectedWallpaperID = record.id
                        notify("Added “\(record.title)” to your library")
                    } else {
                        errorMessage = "The download finished, but it isn’t a wallpaper this app can play."
                    }
                } catch {
                    presentSteam(error, retry: { [self] in downloadWorkshopItem(id: id, title: title) })
                }
            }
        }
    }

    func syncSubscriptions() {
        withSteam(reason: "Sign in to download your subscriptions.") { [self] in
            Task {
                do {
                    let result = try await steam.updateWallpaperEngineSubscriptions()
                    await library.synchronize(roots: steam.workshopContentRoots)
                    notify(result.message, symbol: result.failed > 0
                        ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                } catch {
                    presentSteam(error, retry: { [self] in syncSubscriptions() })
                }
            }
        }
    }

    private func presentSteam(_ error: Error, retry: @escaping @MainActor () -> Void) {
        switch error {
        case SteamCMDError.webSignInRequired:
            pendingSteamAction = retry
            sheet = .steamWebSignIn(syncs: true)
        case SteamCMDError.signIn(.sessionExpired), SteamCMDError.notLoggedIn:
            pendingSteamAction = retry
            sheet = .connectSteam(reason: error.localizedDescription)
        default:
            present(error)
        }
    }
}
