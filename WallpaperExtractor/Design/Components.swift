import AppKit
import SwiftUI

// Shared pieces of the app's interface.

/// The app's own icon, so artwork inside the app always matches the Dock.
struct AppIconView: View {
    var size: CGFloat = 96

    var body: some View {
        Image(nsImage: NSApplication.shared.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A short status line inside a form or sheet.
struct InlineMessage: View {
    enum Style { case error, warning, success, info }

    let style: Style
    let text: String

    init(_ text: String, style: Style = .error) {
        self.text = text
        self.style = style
    }

    private var symbol: String {
        switch style {
        case .error: return "exclamationmark.octagon.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private var color: Color {
        switch style {
        case .error: return .red
        case .warning: return .brandHighlight
        case .success: return .green
        case .info: return .brandPrimary
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(10)
        .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

/// Progress for the Steam job that is running, with a way to stop it.
struct SteamActivityView: View {
    let activity: SteamActivity
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(activity.title).fontWeight(.medium).lineLimit(1)
                    Spacer()
                    Text(activity.detail).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
                .font(.callout)
                ProgressView(value: activity.fraction)
                    .progressViewStyle(.linear)
                    .accessibilityLabel(activity.title)
            }
            Button("Cancel", action: cancel).controlSize(.small)
        }
    }
}

/// A filter that shows how many items it would leave.
struct FilterChip: View {
    let title: String
    var systemImage: String?
    let count: Int
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage { Image(systemName: systemImage).imageScale(.small) }
                Text(title)
                Text("\(count)").monospacedDigit().opacity(0.65)
            }
            .font(.callout)
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .background(
                isSelected ? AnyShapeStyle(Color.brandPrimary) : AnyShapeStyle(.quaternary.opacity(0.6)),
                in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(count)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A round initial for the signed-in Steam account.
struct AccountBadge: View {
    let name: String
    var size: CGFloat = 28

    var body: some View {
        Text(name.prefix(1).uppercased())
            .font(.system(size: size * 0.46, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                LinearGradient(colors: [.brandAccent, .brandDeep], startPoint: .top, endPoint: .bottom),
                in: Circle())
            .accessibilityHidden(true)
    }
}

extension WallpaperProjectKind {
    var systemImage: String {
        switch self {
        case .scene: return "sparkles"
        case .preset: return "paintpalette"
        case .web: return "globe"
        case .video: return "film"
        case .image: return "photo"
        case .unknown: return "questionmark.square.dashed"
        }
    }

    var pluralName: String {
        switch self {
        case .scene: return "Scenes"
        case .preset: return "Presets"
        case .web: return "Web"
        case .video: return "Videos"
        case .image: return "Images"
        case .unknown: return "Other"
        }
    }
}
