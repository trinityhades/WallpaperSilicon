import AppKit
import SwiftUI

struct WallpaperOnboardingView: View {
    @ObservedObject var steamManager: SteamCMDManager
    @Binding var isPresented: Bool
    @Binding var completed: Bool
    @EnvironmentObject private var library: WallpaperLibraryModel

    @State private var step = 0
    @State private var username = ""
    @State private var password = ""
    @State private var steamGuardCode = ""
    @State private var storePassword = false
    @State private var confirmsOwnership = false
    @State private var isWorking = false
    @State private var errorMessage: String?

    private let steps = ["Welcome", "Steam", "Sign In", "Assets", "Ready"]

    var body: some View {
        VStack(spacing: 0) {
            progressHeader
            Divider()
            Group {
                switch step {
                case 0: welcomeStep
                case 1: steamStep
                case 2: signInStep
                case 3: assetStep
                default: readyStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(width: 720, height: 560)
        .interactiveDismissDisabled(step < steps.count - 1)
        .onAppear {
            username = Keychain.loadString(service: "WallpaperSilicon", account: "steam.username")
                ?? Keychain.loadString(service: "WallpaperExtractor", account: "steam.username")
                ?? steamManager.username
        }
    }

    private var progressHeader: some View {
        HStack(spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, title in
                HStack(spacing: 6) {
                    Image(systemName: index < step ? "checkmark.circle.fill" : "\(index + 1).circle.fill")
                        .foregroundStyle(index <= step ? Color.brandPrimary : Color.secondary)
                    Text(title)
                        .font(.caption.weight(index == step ? .semibold : .regular))
                        .foregroundStyle(index <= step ? .primary : .secondary)
                }
                if index < steps.count - 1 {
                    Rectangle().fill(.separator).frame(height: 1)
                }
            }
        }
        .padding(18)
    }

    private var welcomeStep: some View {
        VStack(spacing: 20) {
            Image(systemName: "sparkles.rectangle.stack.fill")
                .font(.system(size: 76))
                .symbolRenderingMode(.palette)
                .foregroundStyle(Color.brandPrimary, Color.brandAccent)
            Text("Welcome to Wallpaper Silicon")
                .font(.largeTitle.bold())
            Text("A native Apple Silicon player for your Wallpaper Engine library.")
                .font(.title3)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                Label("Metal-accelerated scene, video, web, and image wallpapers", systemImage: "cpu")
                Label("Independent wallpapers and playlists for each display", systemImage: "display.2")
                Label("Adaptive performance for battery and thermal conditions", systemImage: "gauge.with.dots.needle.50percent")
            }
            .padding(.top, 8)
        }
        .padding(40)
    }

    private var steamStep: some View {
        VStack(spacing: 18) {
            Image(systemName: steamManager.isSteamCMDInstalled ? "checkmark.seal.fill" : "shippingbox.fill")
                .font(.system(size: 58))
                .foregroundStyle(steamManager.isSteamCMDInstalled ? .green : Color.brandPrimary)
            Text(steamManager.isSteamCMDInstalled ? "SteamCMD is Ready" : "Connect to Steam")
                .font(.largeTitle.bold())
            Text(steamManager.isSteamCMDInstalled
                ? (steamManager.effectiveSteamCMDURL?.path ?? "SteamCMD detected")
                : "Wallpaper Silicon uses Valve's SteamCMD to authenticate and download wallpapers you own.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 520)
            if !steamManager.isSteamCMDInstalled {
                Button {
                    installSteamCMD()
                } label: {
                    if isWorking { ProgressView().controlSize(.small) }
                    else { Label("Install SteamCMD", systemImage: "arrow.down.circle") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isWorking)
            }
            statusOrError
        }
        .padding(40)
    }

    private var signInStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Sign in to Steam")
                .font(.largeTitle.bold())
            Text("Your password is sent only to SteamCMD. It is stored in Keychain only if you opt in below.")
                .foregroundStyle(.secondary)

            TextField("Steam username", text: $username)
                .textFieldStyle(.roundedBorder)
                .textContentType(.username)
                .privacySensitive()
            SecureField("Steam password", text: $password)
                .textFieldStyle(.roundedBorder)
                .textContentType(.password)
                .privacySensitive()
            TextField("Steam Guard code, if requested", text: $steamGuardCode)
                .textFieldStyle(.roundedBorder)
                .textContentType(.oneTimeCode)
                .privacySensitive()
            Toggle("Store password securely in Keychain", isOn: $storePassword)
            HStack {
                Button("Use saved Steam session") { useSavedSession() }
                    .disabled(username.isEmpty || isWorking)
                Spacer()
                Button("Sign In") { signIn() }
                    .buttonStyle(.borderedProminent)
                    .disabled(username.isEmpty || password.isEmpty || isWorking)
            }
            statusOrError
        }
        .frame(maxWidth: 520)
        .padding(40)
    }

    private var assetStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Prepare Wallpaper Engine Assets")
                .font(.largeTitle.bold())
            Text("Wallpaper Silicon does not redistribute Wallpaper Engine resources. It can download the Windows app assets from your licensed Steam account and keep them in its managed support folder.")
                .foregroundStyle(.secondary)
            Toggle("I own a licensed copy of Wallpaper Engine", isOn: $confirmsOwnership)
            Button {
                acquireAssets()
            } label: {
                if isWorking { ProgressView().controlSize(.small) }
                else { Label("Download Required Assets", systemImage: "square.and.arrow.down") }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!confirmsOwnership || isWorking || !steamManager.isLoggedIn)

            if steamManager.defaultWallpaperAssetRoot != nil {
                Label("Wallpaper Engine assets are ready", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            statusOrError
        }
        .frame(maxWidth: 560)
        .padding(40)
    }

    private var readyStep: some View {
        VStack(spacing: 20) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 72))
                .foregroundStyle(.green)
            Text("You're Ready")
                .font(.largeTitle.bold())
            Text("Sync your subscriptions in Discover, or import a local project from Library.")
                .foregroundStyle(.secondary)
            if library.isLoading {
                ProgressView("Indexing wallpapers…")
            } else {
                Text("\(library.wallpapers.count) wallpaper\(library.wallpapers.count == 1 ? "" : "s") indexed")
                    .font(.headline)
            }
        }
        .padding(40)
    }

    @ViewBuilder
    private var statusOrError: some View {
        if let errorMessage {
            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .textSelection(.enabled)
        } else if isWorking || !steamManager.downloadProgress.isEmpty {
            Text(steamManager.downloadProgress)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack {
            if step > 0 && step < steps.count - 1 {
                Button("Back") { step -= 1 }
            }
            if step > 0 && step < 4 {
                Button("Skip for Now") { step += 1 }
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if step == steps.count - 1 {
                Button("Open Library") { finish() }
                    .buttonStyle(.borderedProminent)
            } else {
                Button("Continue") { step += 1 }
                    .buttonStyle(.borderedProminent)
                    .disabled(step == 1 && !steamManager.isSteamCMDInstalled)
            }
        }
        .padding(16)
    }

    private func installSteamCMD() {
        isWorking = true
        errorMessage = nil
        Task {
            do {
                _ = try await steamManager.installSteamCMD(
                    to: try WallpaperLibraryStore.applicationSupportRoot()
                        .appendingPathComponent("SteamCMD", isDirectory: true))
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    private func useSavedSession() {
        isWorking = true
        errorMessage = nil
        Task {
            do {
                try await steamManager.loginWithCachedCredentials(username: username)
                try? Keychain.saveString(service: "WallpaperSilicon", account: "steam.username", value: username)
                step = 3
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    private func signIn() {
        isWorking = true
        errorMessage = nil
        Task {
            do {
                try await steamManager.login(
                    username: username,
                    password: password,
                    steamGuardCode: steamGuardCode.isEmpty ? nil : steamGuardCode)
                try? Keychain.saveString(service: "WallpaperSilicon", account: "steam.username", value: username)
                if storePassword {
                    try? Keychain.saveString(service: "WallpaperSilicon", account: "steam.password", value: password)
                } else {
                    Keychain.delete(service: "WallpaperSilicon", account: "steam.password")
                }
                password = ""
                steamGuardCode = ""
                step = 3
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    private func acquireAssets() {
        isWorking = true
        errorMessage = nil
        Task {
            do {
                let support = try WallpaperLibraryStore.applicationSupportRoot()
                let destination = support.appendingPathComponent("Assets", isDirectory: true)
                _ = try await steamManager.downloadAppAndExtractAssets(
                    appID: steamManager.workshopAppID,
                    destination: destination)
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    private func finish() {
        completed = true
        isPresented = false
        library.load()
    }
}
