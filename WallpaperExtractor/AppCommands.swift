import Foundation
import SwiftUI

extension Notification.Name {
    static let showCommandPalette = Notification.Name("WallpaperExtractor.showCommandPalette")
}

struct AppCommands: Commands {
    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Command Palette…") {
                NotificationCenter.default.post(name: .showCommandPalette, object: nil)
            }
            .keyboardShortcut("k", modifiers: [.command])
        }
    }
}
