import SwiftUI

struct AppCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var router = AppRouter.shared
    @ObservedObject private var releaseServices = ReleaseServices.shared

    var body: some Commands {
        SidebarCommands()
        ToolbarCommands()

        CommandGroup(replacing: .appInfo) {
            Button("About Wallpaper Silicon") { inMainWindow { router.sheet = .about } }
            Button("Check for Updates…") { releaseServices.checkForUpdates() }
                .disabled(!releaseServices.canCheckForUpdates)
        }

        CommandGroup(replacing: .newItem) {
            Button("Import Wallpaper…") { inMainWindow { router.importWallpaper() } }
                .keyboardShortcut("o")
            Button("Add from Workshop Link…") { inMainWindow { router.sheet = .addByLink } }
                .keyboardShortcut("l")
            Button("Sync Steam Subscriptions") { inMainWindow { router.syncSubscriptions() } }
                .keyboardShortcut("r", modifiers: [.command, .shift])
        }

        CommandGroup(before: .sidebar) {
            Button("Library") { inMainWindow { router.show(.library) } }.keyboardShortcut("1")
            Button("Discover") { inMainWindow { router.show(.discover) } }.keyboardShortcut("2")
            Button("Playlists") { inMainWindow { router.show(.playlists) } }.keyboardShortcut("3")
            Button("Package Inspector") { inMainWindow { router.show(.advanced) } }.keyboardShortcut("4")
            Divider()
            Button("Command Palette…") { inMainWindow { router.showsCommandPalette.toggle() } }
                .keyboardShortcut("k")
            Divider()
        }

        CommandGroup(replacing: .help) {
            Button("Setup Assistant…") { inMainWindow { router.sheet = .onboarding } }
            Link("Wallpaper Silicon on GitHub",
                destination: URL(string: "https://github.com/trinityhades/WallpaperSilicon")!)
        }
    }

    /// The library window may be closed while the app keeps running in the menu bar.
    private func inMainWindow(_ action: () -> Void) {
        openWindow(id: "library")
        action()
    }
}
