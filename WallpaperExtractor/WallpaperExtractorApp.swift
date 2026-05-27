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

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(extractor)
                .frame(minWidth: 900, minHeight: 600)
                .onAppear {
                    // Cleanup temp directory once at launch
                    extractor.cleanupTemporaryRawDirectory()
                    SceneMouseTracker.shared.start()
                    Task {
                        await desktopPlayer.restoreLastActiveProject()
                    }
                }
                .onOpenURL { url in
                    Task {
                        try? await extractor.extractPackage(from: url)
                    }
                }
        }

        MenuBarExtra {
            DesktopWallpaperMenuBarView()
        } label: {
            Label(
                "Wallpaper",
                systemImage: desktopPlayer.isActive
                    ? "display" : "display.trianglebadge.exclamationmark")
        }
        .menuBarExtraStyle(.window)
    }
}
