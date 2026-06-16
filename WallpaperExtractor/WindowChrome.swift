import AppKit

@MainActor
enum WindowChrome {
    static func configure(_ window: NSWindow) {
        window.title = ""
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.toolbar = nil

        keepTrafficLightsNative(in: window)
    }

    private static func keepTrafficLightsNative(in window: NSWindow) {
        let buttons: [NSWindow.ButtonType] = [
            .closeButton,
            .miniaturizeButton,
            .zoomButton
        ]

        for type in buttons {
            guard let button = window.standardWindowButton(type) else { continue }
            button.isHidden = false
            button.alphaValue = 1
            button.toolTip = tooltip(for: type)
        }
    }

    private static func tooltip(for type: NSWindow.ButtonType) -> String {
        switch type {
        case .closeButton:
            return "Close"
        case .miniaturizeButton:
            return "Minimize"
        case .zoomButton:
            return "Zoom"
        default:
            return ""
        }
    }
}
