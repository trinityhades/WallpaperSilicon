import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

enum SettingsTab: String {
    case general, playback, steam, folders
    static let defaultsKey = "WallpaperSilicon.settingsTab"
}

struct WallpaperSiliconSettingsView: View {
    @AppStorage(SettingsTab.defaultsKey) private var tab: SettingsTab = .general

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }.tag(SettingsTab.general)
            PlaybackSettings()
                .tabItem { Label("Playback", systemImage: "play.rectangle") }.tag(SettingsTab.playback)
            SteamSettings()
                .tabItem { Label("Steam", systemImage: "person.crop.circle") }.tag(SettingsTab.steam)
            FolderSettings()
                .tabItem { Label("Folders", systemImage: "folder") }.tag(SettingsTab.folders)
        }
        .formStyle(.grouped)
        .frame(width: 580, height: 480)
    }
}

private struct GeneralSettings: View {
    @ObservedObject private var releaseServices = ReleaseServices.shared
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var launchError: String?
    @AppStorage("WallpaperSilicon.diagnosticsConsent") private var diagnosticsConsent = false
    @AppStorage("WallpaperSilicon.checksForUpdates") private var checksForUpdates = true
    @AppStorage("WallpaperSilicon.installsUpdates") private var installsUpdates = true

    var body: some View {
        Form {
            Section("Startup") {
                Toggle("Open at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in updateLaunchAtLogin(enabled) }
                if let launchError { InlineMessage(launchError) }
            }
            Section("Updates") {
                Toggle("Check for updates automatically", isOn: $checksForUpdates)
                    .onChange(of: checksForUpdates) { _, enabled in
                        releaseServices.setAutomaticUpdateChecks(enabled)
                    }
                    .disabled(!releaseServices.canCheckForUpdates)
                Toggle(isOn: $installsUpdates) {
                    Text("Install updates automatically")
                    Text("They download in the background and install when you quit the app.")
                }
                .onChange(of: installsUpdates) { _, enabled in
                    releaseServices.setAutomaticUpdateInstalls(enabled)
                }
                .disabled(!releaseServices.canCheckForUpdates || !checksForUpdates)
                if releaseServices.canCheckForUpdates {
                    LabeledContent {
                        Button("Check for Updates…") { releaseServices.checkForUpdates() }
                    } label: {
                        Text("Version \(Self.version)")
                        if let date = releaseServices.lastUpdateCheck {
                            Text("Last checked \(date.formatted(date: .abbreviated, time: .shortened))")
                        }
                    }
                } else {
                    Text("This build doesn’t receive updates.").font(.callout).foregroundStyle(.secondary)
                }
            }
            Section("Privacy") {
                Toggle(isOn: $diagnosticsConsent) {
                    Text("Share anonymous crash and performance reports")
                    Text("Never includes your Steam account, file locations, wallpaper names or screenshots.")
                }
                .onChange(of: diagnosticsConsent) { _, enabled in
                    releaseServices.configureDiagnostics(enabled: enabled)
                }
            }
        }
    }

    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"

    private func updateLaunchAtLogin(_ enabled: Bool) {
        guard enabled != (SMAppService.mainApp.status == .enabled) else { return }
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

private struct PlaybackSettings: View {
    @ObservedObject private var playbackPolicy = WallpaperPlaybackPolicyController.shared
    @ObservedObject private var systemAudio = SystemAudioMonitor.shared

    var body: some View {
        Form {
            Section("Performance") {
                PerformancePicker()
                LabeledContent("Right now", value: playbackPolicy.budget.summary)
            }
            Section("Sound") {
                Toggle(isOn: $systemAudio.isEnabled) {
                    Text("React to the sound on this Mac")
                    Text("Visualizers and particles follow your music. Sound is analyzed on this Mac and never recorded.")
                }
                if systemAudio.isEnabled {
                    LabeledContent("Status") {
                        switch systemAudio.status {
                        case .off: Text("Off")
                        case .waiting: Text("Waiting for a wallpaper that uses sound")
                        case .listening: Text("Listening")
                        case .failed: Text("Unavailable")
                        }
                    }
                    if case .failed(let message) = systemAudio.status {
                        InlineMessage("\(message) Turn this setting off and on to try again.")
                    }
                    LabeledContent {
                        Button("Open Privacy Settings…") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    } label: {
                        Text("Wallpapers not moving?")
                        Text("Allow Wallpaper Silicon under Screen & System Audio Recording.")
                    }
                }
            }
        }
    }
}

/// The same choice appears in Settings, the display sheet and the menu bar.
struct PerformancePicker: View {
    @ObservedObject private var playbackPolicy = WallpaperPlaybackPolicyController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Performance", selection: $playbackPolicy.policy) {
                ForEach(WallpaperPerformancePolicy.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(playbackPolicy.policy.detail).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension WallpaperRenderBudget {
    var summary: String {
        isSuspended ? "Paused" : "\(framesPerSecond) fps at \(Int(resolutionScale * 100))% effect resolution"
    }
}

private struct SteamSettings: View {
    @ObservedObject private var steam = SteamCMDManager.shared
    @State private var showsSignIn = false
    @State private var showsLocator = false
    @State private var hasWebSession = false

    var body: some View {
        Form {
            Section("Account") {
                if steam.isLoggedIn {
                    LabeledContent {
                        Button("Sign Out") {
                            Task {
                                await steam.signOut()
                                hasWebSession = false
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            AccountBadge(name: steam.username, size: 34)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(steam.username).fontWeight(.medium).privacySensitive()
                                Text("Signed in for downloads").font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if steam.savedPassword != nil {
                        LabeledContent("Password saved in Keychain") {
                            Button("Forget Password") { steam.savePassword(nil) }
                        }
                    }
                    LabeledContent("Subscription list") {
                        Text(hasWebSession ? "Connected" : "Asks you to sign in the first time you sync")
                    }
                } else {
                    LabeledContent {
                        Button("Connect Steam…") { showsSignIn = true }
                    } label: {
                        Text("Not connected")
                        Text("Connect the account that owns Wallpaper Engine to download wallpapers.")
                    }
                }
            }
            Section("SteamCMD") {
                LabeledContent {
                    Menu("Change") {
                        Button("Choose Another Copy…") { showsLocator = true }
                        Button("Find Automatically") { steam.resetSteamCMDPath() }
                        if let url = steam.effectiveSteamCMDURL {
                            Divider()
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                        }
                    }
                    .fixedSize()
                } label: {
                    Text(steam.isSteamCMDInstalled ? "Installed" : "Not installed")
                    Text(steam.effectiveSteamCMDURL?.abbreviatedPath ?? "Installed when you connect Steam.")
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .task { hasWebSession = await SteamWebSession.isSignedIn() }
        .sheet(isPresented: $showsSignIn) {
            VStack(spacing: 0) {
                SteamConnectView { showsSignIn = false }.padding(28)
                Divider()
                HStack {
                    Spacer()
                    Button("Cancel") {
                        Task { await steam.cancelCurrentOperation() }
                        showsSignIn = false
                    }
                    .keyboardShortcut(.cancelAction)
                }
                .padding(14)
            }
            .frame(width: 440)
        }
        .fileImporter(isPresented: $showsLocator, allowedContentTypes: [.item]) { result in
            if case .success(let url) = result { steam.setSteamCMDPath(url) }
        }
    }
}

private struct FolderSettings: View {
    @ObservedObject private var steam = SteamCMDManager.shared
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                folder("Extra wallpapers folder",
                    detail: "Also looked in, besides Steam’s own Workshop folder.",
                    url: steam.selectedAssetRoot,
                    choose: { steam.setSelectedAssetRoot($0); rescan() },
                    reset: { steam.setSelectedAssetRoot(nil); rescan() })
                folder("Wallpaper Engine files",
                    detail: "Shared textures and effects that many scenes need.",
                    url: steam.defaultWallpaperAssetRoot,
                    placeholder: steam.hasWallpaperEngineAssets ? "Found automatically" : "Not found",
                    choose: { url in
                        do {
                            try steam.useExistingAssets(at: url)
                            error = nil
                        } catch { self.error = error.localizedDescription }
                    },
                    reset: { steam.setDefaultWallpaperAssetRoot(nil) })
                folder("Download location",
                    detail: "Where Wallpaper Engine’s files are downloaded.",
                    url: steam.effectiveAppInstallBase,
                    isDefault: steam.configuredAppInstallBase == nil,
                    choose: { steam.setAppInstallBase($0); rescan() },
                    reset: { steam.resetAppInstallBase(); rescan() })
            } footer: {
                if let error { InlineMessage(error) }
            }
        }
    }

    private func folder(
        _ title: String, detail: String, url: URL?, placeholder: String = "None", isDefault: Bool = false,
        choose: @escaping (URL) -> Void, reset: @escaping () -> Void
    ) -> some View {
        LabeledContent {
            Menu("Change") {
                Button("Choose Folder…") {
                    if let picked = FolderPicker.choose(message: title, startingAt: url) { choose(picked) }
                }
                Button("Use Default", action: reset).disabled(url == nil || isDefault)
                if let url {
                    Divider()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }
            .fixedSize()
        } label: {
            Text(title)
            Text(detail)
            Text(url?.abbreviatedPath ?? placeholder).lineLimit(1).truncationMode(.middle)
        }
    }

    private func rescan() {
        WallpaperLibraryModel.shared.load(roots: steam.workshopContentRoots)
    }
}

extension URL {
    /// The path with the home folder shortened to "~".
    var abbreviatedPath: String { (path as NSString).abbreviatingWithTildeInPath }
}
