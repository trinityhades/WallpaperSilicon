import SwiftUI

// Shared UI components and modifiers for the app's visual system.

struct CardStyle: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.brandSurface(colorScheme).opacity(0.98))
                    .overlay(
                        LinearGradient(
                            gradient: Gradient(colors: [Color.brandAccent.opacity(0.04), Color.clear]),
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    )
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.brandPrimary.opacity(0.06)))
                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.55 : 0.04), radius: 8, x: 0, y: 4)
            )
    }
}

struct TagStyle: ViewModifier {
    let color: Color

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.12))
            .foregroundColor(.primary)
            .cornerRadius(6)
    }
}

extension View {
    func cardStyle() -> some View { modifier(CardStyle()) }
    func tagStyle(_ color: Color) -> some View { modifier(TagStyle(color: color)) }
}
