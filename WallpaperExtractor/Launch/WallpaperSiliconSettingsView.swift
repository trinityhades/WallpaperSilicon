import ServiceManagement
import SwiftUI

struct WallpaperSiliconSettingsView: View {
    @StateObject private var playbackPolicy = WallpaperPlaybackPolicyController.shared
    @StateObject private var releaseServices = ReleaseServices.shared
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var launchError: String?
    @AppStorage("WallpaperSilicon.diagnosticsConsent") private var diagnosticsConsent = false
    @AppStorage("WallpaperSilicon.checksForUpdates") private var checksForUpdates = true

    var body: some View {
        Form {
            Section("Playback") {
                Picker("Performance", selection: $playbackPolicy.policy) {
                    ForEach(WallpaperPerformancePolicy.allCases) { policy in
                        Text(policy.title).tag(policy)
                    }
                }
                Text(playbackPolicy.policy.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LabeledContent("Current target") {
                    Text(playbackPolicy.budget.isSuspended
                        ? "Paused"
                        : "\(playbackPolicy.budget.framesPerSecond) fps · \(Int(playbackPolicy.budget.resolutionScale * 100))% resolution")
                }
            }

            Section("Startup") {
                Toggle("Launch Wallpaper Silicon at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in updateLaunchAtLogin(enabled) }
                if let launchError {
                    Text(launchError).font(.caption).foregroundStyle(.red)
                }
            }

            Section("Updates & Privacy") {
                Toggle("Automatically check for updates", isOn: $checksForUpdates)
                    .onChange(of: checksForUpdates) { _, enabled in
                        releaseServices.setAutomaticUpdateChecks(enabled)
                    }
                Button("Check for Updates…") {
                    releaseServices.checkForUpdates()
                }
                .disabled(!releaseServices.canCheckForUpdates)
                Toggle("Share anonymous crash and performance diagnostics", isOn: $diagnosticsConsent)
                    .onChange(of: diagnosticsConsent) { _, enabled in
                        releaseServices.configureDiagnostics(enabled: enabled)
                    }
                Text("Diagnostics never include Steam credentials, account identifiers, local paths, wallpaper names, content, or screenshots.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 440)
        .padding()
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchError = nil
        } catch {
            launchError = error.localizedDescription
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}
