import AppKit
import SwiftUI

// Colours come from the app icon: a deep blue field, a sky-blue frame and a warm paper white.
// Neutrals are left to the system so windows, sheets and menus match the rest of macOS.
extension Color {
    /// Main actions and selection. Dark enough in light mode for white button text.
    static let brandPrimary = dynamic(light: (0.12, 0.33, 0.84), dark: (0.25, 0.53, 0.98))

    /// The icon's sky blue, for artwork and small emphasis.
    static let brandAccent = Color(red: 0.25, green: 0.64, blue: 0.99)

    /// The icon's background blue.
    static let brandDeep = Color(red: 0.05, green: 0.13, blue: 0.50)

    /// Warnings.
    static let brandHighlight = dynamic(light: (0.76, 0.42, 0.02), dark: (1.0, 0.72, 0.42))

    private typealias RGB = (red: Double, green: Double, blue: Double)

    private static func dynamic(light: RGB, dark: RGB) -> Color {
        let lightColor = NSColor(srgbRed: light.red, green: light.green, blue: light.blue, alpha: 1)
        let darkColor = NSColor(srgbRed: dark.red, green: dark.green, blue: dark.blue, alpha: 1)
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? darkColor : lightColor
        })
    }
}
