import AppKit
import ServiceManagement
import SwiftUI

/// First-run setup. Every step can be skipped, and Help › Setup Assistant opens it again.
struct WallpaperOnboardingView: View {
    let finish: (_ syncsSubscriptions: Bool) -> Void

    @ObservedObject private var steam = SteamCMDManager.shared
    @EnvironmentObject private var library: WallpaperLibraryModel
    @State private var step: Step = .welcome
    @State private var confirmsOwnership = false
    @State private var assetError: String?
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    private enum Step: Int, CaseIterable {
        case welcome, steam, files, ready

        var title: String {
            switch self {
            case .welcome: return "Welcome"
            case .steam: return "Steam"
            case .files: return "Scene files"
            case .ready: return "Ready"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidePanel.frame(width: 220)
            VStack(spacing: 0) {
                ScrollView {
                    Group {
                        switch step {
                        case .welcome: welcome
                        case .steam: steamStep
                        case .files: filesStep
                        case .ready: ready
                        }
                    }
                    .frame(maxWidth: 420, minHeight: 400)
                    .padding(.horizontal, 40)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
                Divider()
                footer.padding(16)
            }
        }
        .frame(width: 780, height: 540)
        .interactiveDismissDisabled()
    }

    // MARK: Side panel

    private var sidePanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            AppIconView(size: 72)
            Text("Wallpaper Silicon").font(.title3.bold()).padding(.top, 10)
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Step.allCases, id: \.self) { item in
                    HStack(spacing: 10) {
                        Image(systemName: item.rawValue < step.rawValue ? "checkmark.circle.fill"
                            : item == step ? "circle.inset.filled" : "circle")
                            .font(.body)
                        Text(item.title).fontWeight(item == step ? .semibold : .regular)
                    }
                    .opacity(item.rawValue <= step.rawValue ? 1 : 0.55)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(item == step ? .isSelected : [])
                }
            }
            .padding(.top, 36)
            Spacer()
        }
        .foregroundStyle(.white)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            LinearGradient(
                colors: [Color(red: 0.10, green: 0.27, blue: 0.78), .brandDeep],
                startPoint: .top, endPoint: .bottom))
    }

    // MARK: Steps

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Your desktop, in motion").font(.largeTitle.bold())
                Text("Play your Wallpaper Engine library on this Mac.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 18) {
                feature("sparkles", "Scenes, videos, web pages and images",
                    "Drawn by Metal, with cursor and sound effects.")
                feature("display.2", "A different wallpaper on each display",
                    "Or a playlist that changes through the day.")
                feature("leaf", "Easy on your battery",
                    "Slows down or pauses when your Mac needs the power.")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func feature(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(Color.brandPrimary)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var steamStep: some View {
        SteamConnectView { step = .files }
            .frame(maxHeight: .infinity)
    }

    private var filesStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Get the scene files").font(.title2.bold())
                Text("Many scene wallpapers borrow textures and effects from Wallpaper Engine itself. Videos, web pages and images play without them.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if steam.hasWallpaperEngineAssets {
                InlineMessage("The scene files are on this Mac. You’re all set.", style: .success)
            } else if let activity = steam.activity {
                SteamActivityView(activity: activity) {
                    Task { await steam.cancelCurrentOperation() }
                }
                .padding(12)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                Text("This can take several minutes.").font(.caption).foregroundStyle(.secondary)
            } else {
                if let assetError { InlineMessage(assetError) }
                if steam.isLoggedIn {
                    Toggle("I own Wallpaper Engine on Steam", isOn: $confirmsOwnership)
                } else {
                    InlineMessage("Sign in to Steam first to download these files.", style: .info)
                }
                Button(action: downloadAssets) {
                    Text("Download from Steam").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!confirmsOwnership || !steam.isLoggedIn)
                Button("Use a Wallpaper Engine folder on this Mac…", action: chooseAssets)
                    .buttonStyle(.link)
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var ready: some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 60))
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Text("You’re ready").font(.largeTitle.bold())
            Text(readyDetail)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Toggle("Open Wallpaper Silicon when I log in", isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) { _, enabled in
                    do {
                        if enabled { try SMAppService.mainApp.register() }
                        else { try SMAppService.mainApp.unregister() }
                    } catch {
                        launchAtLogin = SMAppService.mainApp.status == .enabled
                    }
                }
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var readyDetail: String {
        let count = library.wallpapers.count
        if count > 0 {
            return "\(count) wallpaper\(count == 1 ? " is" : "s are") already in your library."
        }
        return steam.isLoggedIn
            ? "Sync your subscriptions to fill your library, or browse the Workshop in Discover."
            : "Import a wallpaper folder to get started. You can connect Steam at any time in Settings."
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            if step == .welcome {
                Button("Set Up Later") { finish(false) }
            } else {
                Button("Back") { step = Step(rawValue: step.rawValue - 1) ?? .welcome }
                    .disabled(steam.activity != nil || steam.loginPhase != .idle)
            }
            Spacer()
            switch step {
            case .welcome:
                Button("Get Started") { step = .steam }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .steam:
                continueButton(isComplete: steam.isSteamCMDInstalled && !steam.needsRosetta && steam.isLoggedIn)
            case .files:
                continueButton(isComplete: steam.hasWallpaperEngineAssets)
            case .ready:
                if steam.isLoggedIn {
                    Button("Sync Subscriptions") { finish(true) }
                }
                Button("Open Library") { finish(false) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large)
    }

    @ViewBuilder private func continueButton(isComplete: Bool) -> some View {
        let advance = { step = Step(rawValue: step.rawValue + 1) ?? .ready }
        if isComplete {
            Button("Continue", action: advance)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        } else {
            Button("Skip for Now", action: advance)
                .disabled(steam.activity != nil || steam.loginPhase != .idle)
        }
    }

    // MARK: Actions

    private func downloadAssets() {
        assetError = nil
        Task {
            do {
                let destination = try WallpaperLibraryStore.applicationSupportRoot()
                    .appendingPathComponent("Assets", isDirectory: true)
                _ = try await steam.downloadAppAndExtractAssets(
                    appID: steam.workshopAppID, destination: destination)
            } catch SteamProcessRunnerError.cancelled {
            } catch {
                assetError = error.localizedDescription
            }
        }
    }

    private func chooseAssets() {
        guard let url = FolderPicker.choose(message: "Choose your wallpaper_engine folder.") else { return }
        do {
            try steam.useExistingAssets(at: url)
            assetError = nil
        } catch {
            assetError = error.localizedDescription
        }
    }
}

@MainActor
enum FolderPicker {
    static func choose(message: String, startingAt directory: URL? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = message
        panel.prompt = "Choose"
        panel.directoryURL = directory
        return panel.runModal() == .OK ? panel.url : nil
    }
}
