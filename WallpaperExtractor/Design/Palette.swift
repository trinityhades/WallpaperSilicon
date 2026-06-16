import SwiftUI

// Retro‑futuristic palette: restrained, usable for a desktop app.
// Values are chosen to avoid pure black/white and to give a memorable but
// restrained personality (teal primary, magenta accent, amber highlight).
extension Color {
    // Dominant (60%): calm teal — used for primary actions and accents
    static let brandPrimary = Color(red: 0.066, green: 0.655, blue: 0.722)

    // Supporting (30%): vivid magenta for headings, icons, and small emphasis
    static let brandAccent = Color(red: 1.0, green: 0.235, blue: 0.643)

    // Accent (10%): warm amber for warnings / highlights
    static let brandHighlight = Color(red: 1.0, green: 0.722, blue: 0.42)

    // Neutral tints (avoid pure black/white)
    static let surfaceLight = Color(red: 0.97, green: 0.98, blue: 0.99)
    static let surfaceDark = Color(red: 0.09, green: 0.10, blue: 0.11)

    static func brandSurface(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? surfaceDark : surfaceLight
    }
}
