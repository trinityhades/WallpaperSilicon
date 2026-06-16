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
                .accentColor(.brandPrimary)
                .frame(minWidth: 900, minHeight: 600)
                // Insert an invisible accessor view to configure the NSWindow
                .background(
                    WindowAccessor { window in
                        guard let window = window else { return }
                        // Hide the window title text and make the titlebar transparent so
                        // the content can provide its own chrome.
                        window.titleVisibility = .hidden
                        window.titlebarAppearsTransparent = true
                        window.styleMask.insert(.fullSizeContentView)
                        // Allow dragging by background so the user can move window from our custom header
                        window.isMovableByWindowBackground = true
                    }
                )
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
        .commands {
            AppCommands()
        }

        MenuBarExtra {
            DesktopWallpaperMenuBarView()
                .environmentObject(extractor)
        } label: {
            Label(
                "Wallpaper",
                systemImage: desktopPlayer.isActive
                    ? "display" : "display.trianglebadge.exclamationmark")
        }
        .menuBarExtraStyle(.window)
        
    }
}
