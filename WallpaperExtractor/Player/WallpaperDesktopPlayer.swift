import AppKit
import Combine
import CoreGraphics
import SwiftUI

@MainActor
final class WallpaperDesktopPlayer: ObservableObject {
    static let shared = WallpaperDesktopPlayer()

    @Published private(set) var isActive = false
    @Published private(set) var activeProject: WallpaperProject?
    let sceneScriptRuntime = SceneScriptRuntime()

    private var controllers: [NSWindowController] = []
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.rebuildForActiveProject()
                }
            }
        )

        observers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.rebuildForActiveProject()
                }
            }
        )
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    func start(project: WallpaperProject) {
        SceneMouseTracker.shared.start()
        activeProject = project
        closeAllWindows()

        // Match phosphene's per-display context strategy: one renderer per screen.
        for screen in NSScreen.screens {
            let contentView = WallpaperProjectPlayerView(
                project: project,
                showChrome: false,
                forceMuted: false,
                scriptRuntime: sceneScriptRuntime
            )
            let hostingView = NSHostingView(rootView: contentView)
            let window = NSWindow(
                contentRect: screen.frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false,
                screen: screen
            )
            window.contentView = hostingView
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            window.ignoresMouseEvents = false
            window.isMovable = false
            window.isMovableByWindowBackground = false
            window.hidesOnDeactivate = false
            window.hasShadow = false
            window.backgroundColor = .black
            window.isOpaque = true
            let desktopIconLevel = CGWindowLevelForKey(.desktopIconWindow)
            window.level = NSWindow.Level(Int(desktopIconLevel) - 1)
            window.setFrame(screen.frame, display: true)

            let controller = NSWindowController(window: window)
            controllers.append(controller)
            controller.showWindow(nil)
            window.orderBack(nil)
        }

        isActive = !controllers.isEmpty
    }

    func stop() {
        activeProject = nil
        closeAllWindows()
        isActive = false
    }

    private func rebuildForActiveProject() {
        guard let activeProject else { return }
        start(project: activeProject)
    }

    private func closeAllWindows() {
        controllers.forEach { controller in
            controller.window?.orderOut(nil)
            controller.close()
        }
        controllers.removeAll()
    }
}
