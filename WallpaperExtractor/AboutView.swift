import SwiftUI

struct AboutView: View {
    @Environment(\.dismiss) private var dismiss

    private var version: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return "Version \(version) (\(build))"
    }

    var body: some View {
        VStack(spacing: 6) {
            AppIconView(size: 112)
            Text("Wallpaper Silicon").font(.title.bold()).padding(.top, 6)
            Text(version).foregroundStyle(.secondary).monospacedDigit().textSelection(.enabled)
            Text("Plays your Wallpaper Engine library on Apple silicon.")
                .multilineTextAlignment(.center)
                .padding(.top, 8)
            Link(destination: URL(string: "https://buymeacoffee.com/trinityhades")!) {
                Label("Buy me 1 MB of Mac RAM", systemImage: "cup.and.saucer.fill")
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.vertical, 14)
            HStack(spacing: 4) {
                Text("Made by")
                Link("TrinityHades", destination: URL(string: "https://github.com/TrinityHades")!)
                Text("· Inspired by")
                Link("RePKG", destination: URL(string: "https://github.com/notscuffed/repkg")!)
            }
            .font(.callout)
            Text("Not affiliated with Wallpaper Engine, Valve or Steam.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .padding(.top, 14)
        }
        .padding(28)
        .frame(width: 380)
    }
}
