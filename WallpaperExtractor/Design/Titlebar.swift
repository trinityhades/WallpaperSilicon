import SwiftUI

/// Custom title bar integrated into app chrome. Placed when using
/// `fullSizeContentView` with a transparent titlebar.
struct CustomTitleBar: View {
    @Binding var selectedTab: AppTab
    @Environment(\.colorScheme) private var colorScheme
    // When hosted in the real titlebar accessory we don't need to inset for traffic lights.
    var inTitlebar: Bool = false

    // Approximate left inset to avoid traffic lights overlap when NOT in the titlebar.
    private var trafficLightInset: CGFloat { inTitlebar ? 0 : 48 }

    var body: some View {
        Group {
            if inTitlebar {
                HStack(spacing: 8) {
                    // When hosted in the native titlebar we don't draw the rounded
                    // decorative panel; keep the contents compact and let the
                    // system visual effect show through.
                    if trafficLightInset > 0 {
                        Spacer().frame(width: trafficLightInset)
                    }

                    Text("Workshop Extractor")
                        .font(.subheadline)
                        .fontWeight(.semibold)

                    Picker("", selection: $selectedTab) {
                        Text("Workshop").tag(AppTab.workshop)
                        Text("Download").tag(AppTab.download)
                        Text("Extractor").tag(AppTab.extractor)
                    }
                    .pickerStyle(.segmented)
                    .frame(minWidth: 200, idealWidth: 320)

                    Spacer()

                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Text("⌘K")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .padding(.vertical, 4)
                                .padding(.horizontal, 6)
                                .background(Color.brandSurface(colorScheme).opacity(0.5))
                                .cornerRadius(6)
                            Text("Quick Actions")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        .padding(.trailing, 4)
                    }
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 10)
            } else {
                ZStack(alignment: .leading) {
                    // Decorative rounded panel (in-tree header)
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.brandSurface(colorScheme).opacity(0.98))
                        .overlay(
                            LinearGradient(
                                gradient: Gradient(colors: [Color.brandAccent.opacity(0.04), Color.clear]),
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        )
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.brandPrimary.opacity(0.04)))

                    HStack(spacing: 8) {
                        if trafficLightInset > 0 {
                            Spacer().frame(width: trafficLightInset)
                        }

                        HStack(spacing: 10) {
                            Text("Workshop Extractor")
                                .font(.headline)
                                .fontWeight(.semibold)
                        }

                        Picker("", selection: $selectedTab) {
                            Text("Workshop").tag(AppTab.workshop)
                            Text("Download").tag(AppTab.download)
                            Text("Extractor").tag(AppTab.extractor)
                        }
                        .pickerStyle(.segmented)
                        .frame(minWidth: 260, idealWidth: 360)

                        Spacer()
                        HStack(spacing: 8) {
                            HStack(spacing: 6) {
                                Text("⌘K")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .padding(.vertical, 6)
                                    .padding(.horizontal, 8)
                                    .background(Color.brandSurface(colorScheme).opacity(0.6))
                                    .cornerRadius(6)
                                Text("Quick Actions")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .padding(.trailing, 6)
                        }
                    }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 12)
                }
            }
        }
        .frame(height: inTitlebar ? 36 : 56)
        .padding(.horizontal, inTitlebar ? 6 : 12)
    }
}
