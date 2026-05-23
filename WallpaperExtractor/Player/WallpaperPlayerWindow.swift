import AppKit
import SwiftUI

@MainActor
enum WallpaperPlayerWindow {
    private static var controllers: [NSWindowController] = []
    private static var closeObservers: [NSObjectProtocol] = []

    static func open(project: WallpaperProject) {
        let contentView = WallpaperProjectPlayerView(project: project)
        let hostingView = NSHostingView(rootView: contentView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.title = project.title
        window.contentView = hostingView
        window.minSize = NSSize(width: 720, height: 420)
        window.center()

        let controller = NSWindowController(window: window)
        controllers.append(controller)
        let windowID = ObjectIdentifier(window)

        let observer = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { _ in
            Task { @MainActor in
                controllers.removeAll { controller in
                    guard let window = controller.window else { return false }
                    return ObjectIdentifier(window) == windowID
                }
            }
        }
        closeObservers.append(observer)

        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
