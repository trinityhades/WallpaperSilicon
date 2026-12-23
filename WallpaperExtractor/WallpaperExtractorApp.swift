//
//  WallpaperExtractorApp.swift
//  WallpaperExtractor
//
//  Created by TrinityHades on 11/2/25.
//

import SwiftUI

@main
struct WallpaperExtractorApp: App {
    @StateObject private var extractor = PackageExtractor()
    @StateObject private var desktopPlayer = WallpaperDesktopPlayer.shared
    @StateObject private var releaseServices = ReleaseServices.shared

    private var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    var body: some Scene {
        Window("Wallpaper Silicon", id: "library") {
            ContentView()
                .environmentObject(extractor)
                .tint(.brandPrimary)
                .frame(minWidth: 940, minHeight: 600)
                .onAppear {
                    guard !isRunningTests else { return }
                    releaseServices.configure()
                    // Cleanup temp directory once at launch
                    extractor.cleanupTemporaryRawDirectory()
                    Task {
                        await WallpaperSiliconMigrationCoordinator.shared.runIfNeeded()
                        SteamCMDManager.shared.reloadSavedState()
                        // This replaces the load that ContentView started, so it scans the same folders.
                        WallpaperLibraryModel.shared.load(
                            roots: SteamCMDManager.shared.workshopContentRoots)
                        await desktopPlayer.restoreLastActiveProject()
                    }
                }
        }
        .defaultSize(width: 1180, height: 760)
        .windowToolbarStyle(.unified)
        .commands {
            AppCommands()
        }

        MenuBarExtra {
            MenuBarPanel()
                .tint(.brandPrimary)
        } label: {
            Label("Wallpaper Silicon", systemImage: desktopPlayer.isActive ? "display" : "display.slash")
        }
        .menuBarExtraStyle(.window)

        Settings {
            WallpaperSiliconSettingsView()
                .tint(.brandPrimary)
        }
    }
}
