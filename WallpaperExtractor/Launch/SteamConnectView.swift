import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Drives one sign-in attempt from account name to Steam Guard.
@MainActor
final class SteamSignInModel: ObservableObject {
    enum Stage: Equatable {
        case savedAccount
        case credentials
        case code(SteamGuardMethod)
    }

    @Published var stage: Stage
    @Published var username: String
    @Published var password = ""
    @Published var code = ""
    @Published var remembersPassword: Bool
    @Published private(set) var isWorking = false
    @Published private(set) var errorMessage: String?
    /// Changes whenever the password field should take the keyboard.
    @Published private(set) var needsPassword = false

    private let steam: SteamCMDManager
    private var attempt: Task<Void, Never>?

    init(steam: SteamCMDManager) {
        self.steam = steam
        username = steam.username
        stage = steam.username.isEmpty ? .credentials : .savedAccount
        let saved = steam.savedPassword
        password = saved ?? ""
        remembersPassword = saved != nil
    }

    var canSubmit: Bool {
        guard !isWorking, !username.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        switch stage {
        // Without a password, SteamCMD may still have a session for this account.
        case .savedAccount, .credentials: return true
        case .code: return code.count >= 5
        }
    }

    func submit() {
        guard canSubmit else { return }
        let usesSavedSession = stage == .savedAccount || (stage == .credentials && password.isEmpty)
        let guardCode: String? = if case .code = stage { code } else { nil }
        errorMessage = nil
        needsPassword = false
        isWorking = true
        attempt = Task {
            defer { isWorking = false }
            do {
                if usesSavedSession {
                    try await steam.loginWithCachedCredentials(username: username)
                } else {
                    try await steam.login(
                        username: username, password: password, steamGuardCode: guardCode)
                    steam.savePassword(remembersPassword ? password : nil)
                }
                password = ""
                code = ""
            } catch {
                handle(error)
            }
        }
    }

    func cancel() {
        Task { await steam.cancelCurrentOperation() }
    }

    /// Stops waiting for the phone and asks for the code from the app instead.
    func enterCodeInstead() {
        let running = attempt
        Task {
            await steam.cancelCurrentOperation()
            await running?.value
            errorMessage = nil
            code = ""
            stage = .code(.authenticator)
        }
    }

    func useAnotherAccount() {
        username = ""
        password = ""
        startOver()
    }

    func startOver() {
        code = ""
        errorMessage = nil
        stage = .credentials
    }

    private func handle(_ error: Error) {
        if case SteamProcessRunnerError.cancelled = error { return }
        guard case SteamCMDError.signIn(let outcome) = error else {
            errorMessage = error.localizedDescription
            return
        }
        switch outcome {
        case .guardCodeNeeded(let method):
            code = ""
            stage = .code(method)
        case .guardCodeRejected:
            code = ""
            errorMessage = outcome.message
            if case .code = stage {} else { stage = .code(.authenticator) }
        case .sessionExpired:
            stage = .credentials
            errorMessage = "Enter the password for \(username) to sign in."
            needsPassword = true
        case .invalidPassword:
            stage = .credentials
            password = ""
            errorMessage = outcome.message
        default:
            errorMessage = outcome.message
        }
    }
}

/// Everything between "no Steam" and "signed in": installs SteamCMD, then signs in.
struct SteamConnectView: View {
    @ObservedObject var steam = SteamCMDManager.shared
    @StateObject private var model = SteamSignInModel(steam: .shared)
    var onSignedIn: () -> Void = {}

    private enum Field { case username, password, code }
    @FocusState private var focus: Field?
    @State private var installError: String?
    @State private var showsLocator = false

    var body: some View {
        Group {
            if !steam.isSteamCMDInstalled || steam.activity?.title == "Setting up SteamCMD" {
                installer
            } else if steam.needsRosetta || steam.activity?.title == "Installing Rosetta" {
                rosettaInstaller
            } else if steam.isLoggedIn {
                signedIn
            } else if steam.loginPhase == .awaitingPhoneApproval {
                phoneApproval
            } else {
                form
            }
        }
        .frame(maxWidth: 400)
        .animation(.snappy(duration: 0.2), value: model.stage)
        .animation(.snappy(duration: 0.2), value: steam.loginPhase)
        // Rosetta may have been installed outside the app.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            steam.objectWillChange.send()
        }
        .onChange(of: steam.isLoggedIn) { _, signedIn in if signedIn { onSignedIn() } }
        .fileImporter(isPresented: $showsLocator, allowedContentTypes: [.item]) { result in
            if case .success(let url) = result {
                if FileManager.default.isExecutableFile(atPath: url.path) {
                    installError = nil
                    steam.setSteamCMDPath(url)
                } else {
                    installError = "That file isn’t a program. Choose the file named steamcmd."
                }
            }
        }
    }

    // MARK: Install

    private var installer: some View {
        VStack(alignment: .leading, spacing: 16) {
            header(symbol: "shippingbox", title: "Set up SteamCMD",
                subtitle: "SteamCMD is Valve’s own download tool. Wallpaper Silicon uses it to fetch the wallpapers you’re subscribed to.")
            if let activity = steam.activity {
                SteamActivityView(activity: activity) {
                    Task { await steam.cancelCurrentOperation() }
                }
                .padding(12)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            } else {
                if let installError { InlineMessage(installError) }
                Button(action: install) {
                    Text("Download and Install SteamCMD").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                Button("Use a copy already on this Mac…") { showsLocator = true }
                    .buttonStyle(.link)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func install() {
        installError = nil
        Task {
            do {
                _ = try await steam.installSteamCMD(
                    to: try WallpaperLibraryStore.applicationSupportRoot()
                        .appendingPathComponent("SteamCMD", isDirectory: true))
            } catch SteamProcessRunnerError.cancelled {
            } catch {
                installError = error.localizedDescription
            }
        }
    }

    private var rosettaInstaller: some View {
        VStack(alignment: .leading, spacing: 16) {
            header(symbol: "cpu", title: "Install Rosetta",
                subtitle: "Valve makes SteamCMD for Intel Macs only. Rosetta is Apple’s free tool that lets it run on Apple silicon.")
            if let activity = steam.activity {
                SteamActivityView(activity: activity) {
                    Task { await steam.cancelCurrentOperation() }
                }
                .padding(12)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            } else {
                if let installError { InlineMessage(installError) }
                Button(action: installRosetta) {
                    Text("Agree and Install Rosetta").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                Text("By installing, you agree to Apple’s [software license](https://www.apple.com/legal/sla/).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func installRosetta() {
        installError = nil
        Task {
            do {
                try await steam.installRosetta()
                // An account from before is still signed in, so nothing else would continue.
                if steam.isLoggedIn { onSignedIn() }
            } catch SteamProcessRunnerError.cancelled {
            } catch {
                installError = error.localizedDescription
            }
        }
    }

    // MARK: Sign in

    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch model.stage {
            case .savedAccount:
                VStack(spacing: 10) {
                    AccountBadge(name: model.username, size: 56)
                    Text("Welcome back").font(.title2.bold())
                    Text(model.username).foregroundStyle(.secondary).privacySensitive()
                }
                .frame(maxWidth: .infinity)
                message
                submitButton("Continue as \(model.username)")
                Button("Use a Different Account") { model.useAnotherAccount() }
                    .buttonStyle(.link)
                    .frame(maxWidth: .infinity)
                    .disabled(model.isWorking)

            case .credentials:
                header(symbol: "person.crop.circle", title: "Sign in to Steam",
                    subtitle: "Use the account that owns Wallpaper Engine.")
                message
                VStack(spacing: 8) {
                    TextField("Steam account name", text: $model.username)
                        .textContentType(.username)
                        .focused($focus, equals: .username)
                        .onSubmit { focus = .password }
                    SecureField("Password", text: $model.password)
                        .textContentType(.password)
                        .focused($focus, equals: .password)
                        .onSubmit { model.submit() }
                }
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .autocorrectionDisabled()
                .privacySensitive()
                .disabled(model.isWorking)
                Toggle("Save password in Keychain", isOn: $model.remembersPassword)
                    .disabled(model.isWorking)
                submitButton("Sign In")
                Label("Your password goes only to Steam’s own tool on this Mac.", systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)

            case .code(let method):
                header(symbol: method == .email ? "envelope" : "lock.iphone",
                    title: "Enter your Steam Guard code",
                    subtitle: method == .email
                        ? "Steam sent a code to the email address on your account."
                        : "Open the Steam Mobile app, choose Steam Guard, and enter the code shown there.")
                message
                TextField("Code", text: $model.code, prompt: Text("Code").foregroundStyle(.quaternary))
                    .textFieldStyle(.plain)
                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .textContentType(.oneTimeCode)
                    .autocorrectionDisabled()
                    .padding(.vertical, 10)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                    .focused($focus, equals: .code)
                    .privacySensitive()
                    .disabled(model.isWorking)
                    .onChange(of: model.code) { _, value in
                        let cleaned = String(value.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(5))
                        if cleaned != value { model.code = cleaned }
                        if cleaned.count == 5 { model.submit() }
                    }
                submitButton("Continue")
                Button("Back to Sign In") { model.startOver() }
                    .buttonStyle(.link)
                    .frame(maxWidth: .infinity)
                    .disabled(model.isWorking)
            }
        }
        .onAppear(perform: focusFirstField)
        .onChange(of: model.stage) { focusFirstField() }
        .onChange(of: model.needsPassword) { _, needed in if needed { focus = .password } }
    }

    private var phoneApproval: some View {
        VStack(spacing: 14) {
            Image(systemName: "iphone.radiowaves.left.and.right")
                .font(.system(size: 46))
                .foregroundStyle(Color.brandPrimary)
                .symbolEffect(.variableColor.iterative)
                .accessibilityHidden(true)
            Text("Approve on your phone").font(.title2.bold())
            Text("Open the Steam Mobile app and approve the sign-in for \(model.username). This window continues by itself.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            ProgressView().controlSize(.small).padding(.vertical, 4)
            HStack {
                Button("Cancel") { model.cancel() }
                Button("Enter a Code Instead") { model.enterCodeInstead() }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var signedIn: some View {
        VStack(spacing: 10) {
            AccountBadge(name: steam.username, size: 56)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "checkmark.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .green)
                        .font(.title3)
                        .offset(x: 4, y: 4)
                }
            Text("You’re signed in").font(.title2.bold())
            Text(steam.username).foregroundStyle(.secondary).privacySensitive()
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var message: some View {
        if let error = model.errorMessage {
            InlineMessage(error, style: model.needsPassword ? .info : .error)
        }
    }

    private func submitButton(_ title: String) -> some View {
        VStack(spacing: 8) {
            Button(action: model.submit) {
                HStack(spacing: 8) {
                    if model.isWorking { ProgressView().controlSize(.small) }
                    Text(model.isWorking ? "Contacting Steam…" : title).lineLimit(1)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canSubmit)
            // Always laid out, so the form does not jump when an attempt starts.
            Button("Cancel") { model.cancel() }
                .buttonStyle(.link)
                .opacity(model.isWorking ? 1 : 0)
                .disabled(!model.isWorking)
                .accessibilityHidden(!model.isWorking)
        }
    }

    private func header(symbol: String, title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 30))
                .foregroundStyle(Color.brandPrimary)
                .accessibilityHidden(true)
                .padding(.bottom, 4)
            Text(title).font(.title2.bold())
            Text(subtitle)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func focusFirstField() {
        switch model.stage {
        case .savedAccount: focus = nil
        case .credentials: focus = model.username.isEmpty ? .username : .password
        case .code: focus = .code
        }
    }
}

/// `SteamConnectView` as a sheet over whatever needed Steam.
struct SteamConnectSheet: View {
    let reason: String?
    @ObservedObject private var steam = SteamCMDManager.shared

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                if let reason { InlineMessage(reason, style: .info) }
                SteamConnectView { AppRouter.shared.finishSignIn(offersWebsite: true) }
            }
            .padding(28)
            Divider()
            HStack {
                Spacer()
                Button("Not Now") {
                    Task { await steam.cancelCurrentOperation() }
                    AppRouter.shared.cancelSignIn()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
        .frame(width: 440)
    }
}
