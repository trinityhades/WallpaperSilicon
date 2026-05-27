import AppKit
import Combine
import Foundation

@MainActor
class SteamCMDManager: ObservableObject {
    @Published var isLoggedIn: Bool = false
    @Published var username: String = ""
    @Published var isDownloading: Bool = false
    @Published var downloadProgress: String = ""
    @Published var lastDownloadedPath: URL?
    @Published var configuredSteamCMDPath: URL? {
        didSet {
            if let url = configuredSteamCMDPath {
                UserDefaults.standard.set(url.path, forKey: Self.defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
            }
            objectWillChange.send()
        }
    }

    private static let defaultsKey = "steamcmd.path"
    private static let installBaseDefaultsKey = "steamcmd.installBase"
    private static let assetRootDefaultsKey = "steamcmd.selectedAssetRoot"
    private static let keychainService = "WallpaperExtractor"
    private static let steamUsernameAccount = "steam.username"

    // Optional configured base directory for app installs (root that contains per-app folders).
    @Published var configuredAppInstallBase: URL? {
        didSet {
            if let url = configuredAppInstallBase {
                UserDefaults.standard.set(url.path, forKey: Self.installBaseDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.installBaseDefaultsKey)
            }
            objectWillChange.send()
        }
    }

    // Legacy name: this is the user-selected workshop content folder override.
    @Published var selectedAssetRoot: URL? {
        didSet {
            if let url = selectedAssetRoot {
                UserDefaults.standard.set(url.path, forKey: Self.assetRootDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.assetRootDefaultsKey)
            }
            objectWillChange.send()
        }
    }

    @Published var defaultWallpaperAssetRoot: URL? {
        didSet {
            DefaultWallpaperAssetSettings.selectedRoot = defaultWallpaperAssetRoot
            objectWillChange.send()
        }
    }

    // Computed default base path for app installations.
    private var defaultAppInstallRootBase: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library")
            .appendingPathComponent("Application Support")
            .appendingPathComponent("WallpaperExtractor")
            .appendingPathComponent("steam_apps")
    }

    // Effective base used for app installs (configured or default)
    var effectiveAppInstallBase: URL {
        configuredAppInstallBase ?? defaultAppInstallRootBase
    }

    private var defaultSteamCMDURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Steam")
            .appendingPathComponent("steamcmd")
    }

    private var secondaryDefaultSteamCMDURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Steam")
            .appendingPathComponent("steamcmd.sh")
    }

    private var steamCMDURL: URL {
        if let set = configuredSteamCMDPath { return set }
        // Prefer 'steamcmd', fallback to 'steamcmd.sh'
        let fm = FileManager.default
        if fm.fileExists(atPath: defaultSteamCMDURL.path) { return defaultSteamCMDURL }
        if fm.fileExists(atPath: secondaryDefaultSteamCMDURL.path) {
            return secondaryDefaultSteamCMDURL
        }
        return defaultSteamCMDURL
    }

    private var steamDirectoryURL: URL { steamCMDURL.deletingLastPathComponent() }
    let workshopAppID = "431960"  // Wallpaper Engine
    // Cache for remote workshop metadata (title + image URL)
    private var remoteWorkshopCache: [String: (title: String?, imageURL: URL?)] = [:]

    init() {
        if let savedUser = Keychain.loadString(
            service: Self.keychainService, account: Self.steamUsernameAccount)
        {
            username = savedUser
        }

        if let saved = UserDefaults.standard.string(forKey: Self.defaultsKey) {
            let url = URL(fileURLWithPath: saved)
            if FileManager.default.fileExists(atPath: url.path) { configuredSteamCMDPath = url }
        }
        if let savedBase = UserDefaults.standard.string(forKey: Self.installBaseDefaultsKey) {
            let url = URL(fileURLWithPath: savedBase)
            if FileManager.default.fileExists(atPath: url.path) { configuredAppInstallBase = url }
        }

        if let savedAsset = UserDefaults.standard.string(forKey: Self.assetRootDefaultsKey) {
            let url = URL(fileURLWithPath: savedAsset)
            if FileManager.default.fileExists(atPath: url.path) { selectedAssetRoot = url }
        }
        defaultWallpaperAssetRoot = DefaultWallpaperAssetSettings.selectedRoot

        checkLoginStatus()
    }

    var isSteamCMDInstalled: Bool {
        let fm = FileManager.default
        if let set = configuredSteamCMDPath, fm.fileExists(atPath: set.path) { return true }
        if fm.fileExists(atPath: defaultSteamCMDURL.path) { return true }
        if fm.fileExists(atPath: secondaryDefaultSteamCMDURL.path) { return true }
        return false
    }

    // Expose the currently selected or detected path for UI display (show configured even if missing)
    var effectiveSteamCMDURL: URL? {
        if let set = configuredSteamCMDPath { return set }
        let fm = FileManager.default
        if fm.fileExists(atPath: defaultSteamCMDURL.path) { return defaultSteamCMDURL }
        if fm.fileExists(atPath: secondaryDefaultSteamCMDURL.path) {
            return secondaryDefaultSteamCMDURL
        }
        return nil
    }

    func checkLoginStatus() {
        // Check if there's a saved login by looking for the loginusers.vdf file
        let steamPath = steamDirectoryURL.appendingPathComponent("steamapps").path
        if FileManager.default.fileExists(atPath: steamPath) {
            // Try to read config to see if logged in
            let configPath = steamDirectoryURL.appendingPathComponent("config/config.vdf").path
            if FileManager.default.fileExists(atPath: configPath) {
                isLoggedIn = true
            }
        }
    }

    func loginWithCachedCredentials(username: String) async throws {
        guard isSteamCMDInstalled else { throw SteamCMDError.notInstalled }
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SteamCMDError.notLoggedIn }

        self.username = trimmed
        downloadProgress = "Checking saved Steam login..."
        try prepareSteamCMD()

        let output = try runSteamCMD(
            arguments: ["+@NoPromptForPassword", "1", "+login", trimmed, "+quit"])
        if output.indicatesSteamLoginFailure {
            isLoggedIn = false
            throw SteamCMDError.loginFailed("Saved Steam login expired. Please sign in again.")
        }

        isLoggedIn = true
        downloadProgress = "Using saved Steam login"
    }

    func login(username: String, password: String, steamGuardCode: String? = nil) async throws {
        guard isSteamCMDInstalled else {
            throw SteamCMDError.notInstalled
        }

        self.username = username
        downloadProgress = "Logging in to Steam..."

        do { try prepareSteamCMD() } catch { throw error }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")

        // Build command with optional Steam Guard code
        var command = "cd '\(steamDirectoryURL.path)' && ./\(steamCMDURL.lastPathComponent)"
        if let code = steamGuardCode, !code.isEmpty {
            command += " +set_steam_guard_code \(code)"
        }
        command += " +login \(username) \(password) +quit"

        process.arguments = ["-c", command]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        try process.run()

        // Read output on a background thread and update UI on main thread
        var allOutput = ""
        var loginSucceeded = false
        var loginFailed = false
        var waitingForUserInfo = false

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let outputHandle = pipe.fileHandleForReading

                while process.isRunning {
                    let data = outputHandle.availableData
                    if !data.isEmpty, let output = String(data: data, encoding: .utf8) {
                        allOutput += output
                        print("[SteamCMD] \(output)", terminator: "")

                        // Parse steamcmd output for meaningful status updates
                        let lines = output.components(separatedBy: "\n").filter { !$0.isEmpty }
                        for line in lines {
                            // Check for login success/failure indicators
                            if line.contains("Waiting for user info") {
                                waitingForUserInfo = true
                            } else if waitingForUserInfo
                                && line.trimmingCharacters(in: .whitespacesAndNewlines) == "OK"
                            {
                                loginSucceeded = true
                                waitingForUserInfo = false
                            } else if line.contains("Logged in OK")
                                || line.contains("user info...OK")
                            {
                                loginSucceeded = true
                            } else if line.contains("FAILED") || line.contains("Invalid Password")
                                || line.contains("Login Failure")
                            {
                                loginFailed = true
                            }

                            Task { @MainActor in
                                if line.contains("Steam Guard mobile authenticator")
                                    || line.contains("two-factor")
                                {
                                    self.downloadProgress =
                                        "🔐 Waiting for Steam Guard approval on your mobile device..."
                                } else if line.contains("Waiting for confirmation") {
                                    self.downloadProgress =
                                        "🔐 Waiting for Steam Guard confirmation..."
                                } else if line.contains("Waiting for client config")
                                    || line.contains("client config")
                                {
                                    self.downloadProgress = "⏳ Loading Steam configuration..."
                                } else if line.contains("Waiting for user info")
                                    || line.contains("user info")
                                {
                                    self.downloadProgress = "⏳ Retrieving user information..."
                                } else if line.contains("Logging in user") {
                                    self.downloadProgress = "🔄 Authenticating with Steam..."
                                } else if line.contains("Logged in OK") || line.contains("Success")
                                {
                                    self.downloadProgress = "✅ Login successful!"
                                } else if line.contains("FAILED")
                                    || line.contains("Invalid Password")
                                {
                                    self.downloadProgress = "❌ Login failed"
                                } else if !line.trimmingCharacters(in: .whitespacesAndNewlines)
                                    .isEmpty
                                {
                                    // Show any non-empty line as progress
                                    self.downloadProgress =
                                        "🔄 \(line.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))"
                                }
                            }
                        }
                    }
                    Thread.sleep(forTimeInterval: 0.1)
                }

                // Read any remaining data
                let remainingData = outputHandle.readDataToEndOfFile()
                if !remainingData.isEmpty, let output = String(data: remainingData, encoding: .utf8)
                {
                    allOutput += output
                    print("[SteamCMD] \(output)", terminator: "")

                    // Check final output for login indicators
                    let lines = output.components(separatedBy: "\n")
                    for line in lines {
                        if line.contains("Waiting for user info") {
                            waitingForUserInfo = true
                        } else if waitingForUserInfo
                            && line.trimmingCharacters(in: .whitespacesAndNewlines) == "OK"
                        {
                            loginSucceeded = true
                            waitingForUserInfo = false
                        } else if line.contains("Logged in OK") || line.contains("user info...OK") {
                            loginSucceeded = true
                        } else if line.contains("FAILED") || line.contains("Invalid Password")
                            || line.contains("Login Failure")
                        {
                            loginFailed = true
                        }
                    }
                }

                // Also check the complete output for the pattern
                if !loginSucceeded && allOutput.contains("Waiting for user info") {
                    let allLines = allOutput.components(separatedBy: "\n")
                    for (index, line) in allLines.enumerated() {
                        if line.contains("Waiting for user info") && index + 1 < allLines.count {
                            let nextLine = allLines[index + 1].trimmingCharacters(
                                in: .whitespacesAndNewlines)
                            if nextLine == "OK" {
                                loginSucceeded = true
                                break
                            }
                        }
                    }
                }

                print("[SteamCMD] Process completed with exit code: \(process.terminationStatus)")

                process.waitUntilExit()
                continuation.resume()
            }
        }

        // Check for explicit login success in output, not just exit code
        if loginFailed {
            // Explicit failure detected in output
            if allOutput.contains("Invalid Password") {
                throw SteamCMDError.loginFailed("Invalid username or password")
            } else if allOutput.contains("two-factor") || allOutput.contains("Steam Guard") {
                throw SteamCMDError.loginFailed(
                    "Steam Guard authentication required but not completed")
            } else {
                throw SteamCMDError.loginFailed("Login failed: \(allOutput)")
            }
        } else if loginSucceeded {
            // Explicit success detected in output
            isLoggedIn = true
            downloadProgress = "✅ Successfully logged in!"
        } else if process.terminationStatus == 0 {
            // Process exited cleanly but no explicit success/failure - check for known issues
            if allOutput.contains("operation not permitted") {
                throw SteamCMDError.permissionDenied(
                    "Execution blocked. Try moving steamcmd to ~/Steam and running: chmod +x steamcmd && xattr -d com.apple.quarantine steamcmd"
                )
            }
            // Exit code 0 but no "Logged in OK" - treat as uncertain/failed
            throw SteamCMDError.loginFailed(
                "Login process completed but status unclear. Output: \(allOutput)")
        } else {
            // Non-zero exit code
            if allOutput.contains("operation not permitted") {
                throw SteamCMDError.permissionDenied(
                    "Execution blocked. Try moving steamcmd to ~/Steam and running: chmod +x steamcmd && xattr -d com.apple.quarantine steamcmd"
                )
            }
            throw SteamCMDError.loginFailed(
                "Process failed with exit code \(process.terminationStatus). Output: \(allOutput)")
        }
    }

    func parseWorkshopURL(_ urlString: String) throws -> String {
        // If the caller passed just the numeric ID (e.g. "2360329512"), accept it.
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let idOnlyPattern = "^\\d{6,20}$"
        if trimmed.range(of: idOnlyPattern, options: .regularExpression) != nil {
            return trimmed
        }

        // Extract workshop item ID from URL like:
        // https://steamcommunity.com/sharedfiles/filedetails/?id=2360329512
        guard let url = URL(string: urlString),
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let queryItems = components.queryItems,
            let idItem = queryItems.first(where: { $0.name == "id" }),
            let workshopID = idItem.value
        else {
            throw SteamCMDError.invalidURL
        }

        return workshopID
    }

    func downloadWorkshopItem(workshopID: String) async throws -> URL {
        guard isSteamCMDInstalled else {
            throw SteamCMDError.notInstalled
        }

        guard isLoggedIn else {
            throw SteamCMDError.notLoggedIn
        }

        isDownloading = true
        downloadProgress = "Downloading workshop item \(workshopID)..."

        defer {
            isDownloading = false
        }

        do { try prepareSteamCMD() } catch { throw error }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        let cmd =
            "cd '\(steamDirectoryURL.path)' && ./\(steamCMDURL.lastPathComponent) +login \(username) "
            + "+workshop_download_item \(workshopAppID) \(workshopID) validate +quit"
        process.arguments = ["-c", cmd]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        // Read output asynchronously
        let outputHandle = pipe.fileHandleForReading
        outputHandle.readabilityHandler = { handle in
            let data = handle.availableData
            if let output = String(data: data, encoding: .utf8), !output.isEmpty {
                print("[SteamCMD Download] \(output)", terminator: "")
                Task { @MainActor in
                    self.downloadProgress =
                        output.components(separatedBy: "\n").last ?? self.downloadProgress
                }
            }
        }

        try process.run()
        process.waitUntilExit()

        outputHandle.readabilityHandler = nil
        print("[SteamCMD Download] Process completed with exit code: \(process.terminationStatus)")

        if process.terminationStatus == 0 {
            downloadProgress = "Download complete!"

            // The downloaded content is in ~/Library/Application Support/Steam/steamapps/workshop/content/431960/{workshopID}
            let homeDirectory = FileManager.default.homeDirectoryForCurrentUser.path
            let downloadPath =
                "\(homeDirectory)/Library/Application Support/Steam/steamapps/workshop/content/\(workshopAppID)/\(workshopID)"
            let url = URL(fileURLWithPath: downloadPath)

            if FileManager.default.fileExists(atPath: downloadPath) {
                lastDownloadedPath = url
                return url
            } else {
                throw SteamCMDError.downloadFailed(
                    "Download completed but files not found at expected location")
            }
        } else {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""
            if output.contains("operation not permitted") {
                throw SteamCMDError.permissionDenied(
                    "Execution blocked. Try moving steamcmd to ~/Steam and running: chmod +x steamcmd && xattr -d com.apple.quarantine steamcmd"
                )
            }
            throw SteamCMDError.downloadFailed(output)
        }
    }

    func updateWallpaperEngineSubscriptions() async throws {
        guard isSteamCMDInstalled else { throw SteamCMDError.notInstalled }

        if username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let savedUser = Keychain.loadString(
                service: Self.keychainService, account: Self.steamUsernameAccount)
        {
            username = savedUser
        }

        // Require either an existing login or a username to attempt login.
        guard isLoggedIn || !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SteamCMDError.notLoggedIn
        }

        isDownloading = true
        downloadProgress = "Downloading subscribed Wallpaper Engine items..."
        defer { isDownloading = false }

        try prepareSteamCMD()

        let arguments: [String]
        if isLoggedIn {
            arguments = [
                "+@NoPromptForPassword", "1",
                "+@sSteamCmdForcePlatformType windows",
                "+app_update", workshopAppID, "validate",
                "+quit",
            ]
        } else {
            arguments = [
                "+@NoPromptForPassword", "1",
                "+login", username,
                "+@sSteamCmdForcePlatformType windows",
                "+app_update", workshopAppID, "validate",
                "+quit",
            ]
        }

        let output = try runSteamCMD(arguments: arguments)

        if output.indicatesSteamLoginFailure {
            isLoggedIn = false
            throw SteamCMDError.loginFailed("Saved Steam login expired. Please sign in again.")
        }

        if output.range(of: #"Error! App '?\d+'? state is 0x"#, options: .regularExpression) != nil
        {
            throw SteamCMDError.downloadFailed(output)
        }

        downloadProgress = "Subscriptions updated"
        NotificationCenter.default.post(name: .workshopItemsChanged, object: nil)
    }

    // Fetch basic metadata (title + thumbnail URL) from the Steam Workshop page
    // Uses the og: meta tags on the sharedfiles/filedetails page. This is lightweight
    // scraping and does not require an API key.
    func fetchRemoteWorkshopMetadata(workshopID: String) async -> (title: String?, imageURL: URL?) {
        if let cached = remoteWorkshopCache[workshopID] { return cached }

        let urlString = "https://steamcommunity.com/sharedfiles/filedetails/?id=\(workshopID)"
        guard let url = URL(string: urlString) else {
            remoteWorkshopCache[workshopID] = (nil, nil)
            return (nil, nil)
        }

        do {
            var req = URLRequest(url: url)
            // Present a common User-Agent to avoid minimal blocking
            req.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/100 Safari/537.36",
                forHTTPHeaderField: "User-Agent")
            let (data, _) = try await URLSession.shared.data(for: req)
            guard let html = String(data: data, encoding: .utf8) else {
                remoteWorkshopCache[workshopID] = (nil, nil)
                return (nil, nil)
            }

            func extractMeta(_ prop: String) -> String? {
                do {
                    // Try patterns like: <meta property="og:title" content="..."> and variants
                    let pattern =
                        "<meta[^>]*(?:property|name)=[\'\"]\(prop)[\'\"][^>]*content=[\'\"]([^\'\"]+)[\'\"][^>]*>"
                    let re = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
                    let ns = html as NSString
                    if let m = re.firstMatch(
                        in: html, options: [], range: NSRange(location: 0, length: ns.length))
                    {
                        if m.numberOfRanges >= 2 {
                            return ns.substring(with: m.range(at: 1))
                        }
                    }
                } catch {
                    // fallthrough
                }
                // Fallback simple search for property then content order
                if let range = html.range(of: "property=\"\(prop)\"") {
                    // search nearby for content="..."
                    let tail = html[range.upperBound...]
                    if let cRange = tail.range(of: "content=\"") {
                        let start = tail[cRange.upperBound...]
                        if let end = start.firstIndex(of: Character("\"")) {
                            return String(start[..<end])
                        }
                    }
                }
                return nil
            }

            let title = extractMeta("og:title") ?? extractMeta("twitter:title")
            let imageStr = extractMeta("og:image") ?? extractMeta("twitter:image")
            let imageURL = imageStr.flatMap { URL(string: $0) }

            remoteWorkshopCache[workshopID] = (title, imageURL)
            return (title, imageURL)
        } catch {
            remoteWorkshopCache[workshopID] = (nil, nil)
            return (nil, nil)
        }
    }

    func findPKGFiles(in directory: URL) throws -> [URL] {
        let fileManager = FileManager.default
        var pkgFiles: [URL] = []

        if let enumerator = fileManager.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles])
        {
            for case let fileURL as URL in enumerator
            where fileURL.pathExtension.lowercased() == "pkg" {
                pkgFiles.append(fileURL)
            }
        }

        return pkgFiles
    }

    func setSteamCMDPath(_ url: URL) {
        print("[SteamCMDManager] Setting steamcmd path -> \(url.path)")
        configuredSteamCMDPath = url
        // Try to make it usable right away
        try? prepareSteamCMD()
    }

    func resetSteamCMDPath() {
        print("[SteamCMDManager] Resetting steamcmd path to default detection")
        configuredSteamCMDPath = nil
    }

    // MARK: - App install base / Assets selection

    func setAppInstallBase(_ url: URL) {
        print("[SteamCMDManager] Setting app install base -> \(url.path)")
        configuredAppInstallBase = url
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func resetAppInstallBase() {
        print("[SteamCMDManager] Resetting app install base to default")
        configuredAppInstallBase = nil
    }

    func setSelectedAssetRoot(_ url: URL?) {
        print("[SteamCMDManager] Setting selected workshop folder -> \(url?.path ?? "nil")")
        selectedAssetRoot = url
    }

    func setDefaultWallpaperAssetRoot(_ url: URL?) {
        print(
            "[SteamCMDManager] Setting default Wallpaper Engine asset root -> \(url?.path ?? "nil")"
        )
        defaultWallpaperAssetRoot = url
    }

    // Return the effective assets folder for a given app if present (selected override first).
    func effectiveAssetsFolder(forAppID appID: String) -> URL? {
        if let selected = selectedAssetRoot { return selected }
        let installedApp = effectiveAppInstallBase.appendingPathComponent(appID)
        let roots = findAssetRoots(in: installedApp)
        return roots.first
    }

    private func prepareSteamCMD() throws {
        guard let url = effectiveSteamCMDURL ?? configuredSteamCMDPath else { return }
        let path = url.path
        // If the file isn't executable, try to chmod +x
        if !FileManager.default.isExecutableFile(atPath: path) {
            let chmod = Process()
            chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
            chmod.arguments = ["+x", path]
            try chmod.run()
            chmod.waitUntilExit()
        }
        // Remove quarantine if present (Gatekeeper can block exec -> operation not permitted)
        let xattrList = Process()
        xattrList.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattrList.arguments = ["-p", "com.apple.quarantine", path]
        let pipe = Pipe()
        xattrList.standardOutput = pipe
        xattrList.standardError = Pipe()
        try? xattrList.run()
        xattrList.waitUntilExit()
        if xattrList.terminationStatus == 0 {  // attribute exists
            let xattrDel = Process()
            xattrDel.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
            xattrDel.arguments = ["-d", "com.apple.quarantine", path]
            try? xattrDel.run()
            xattrDel.waitUntilExit()
            if xattrDel.terminationStatus != 0 {
                throw SteamCMDError.permissionDenied(
                    "Unable to remove quarantine from steamcmd. Run: xattr -d com.apple.quarantine \"\(path)\""
                )
            }
        }

        // Warn if inside app container; execution may be restricted in some setups
        if path.contains("/Library/Containers/") {
            // Not a hard error, but caller may show this info if subsequent exec fails
            print("[SteamCMDManager] steamcmd is inside an app container: \(path)")
        }
    }

    private func runSteamCMD(arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = steamCMDURL
        process.currentDirectoryURL = steamDirectoryURL
        process.arguments = arguments

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        try process.run()

        let handle = pipe.fileHandleForReading
        var output = ""
        handle.readabilityHandler = { fileHandle in
            let data = fileHandle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            output += chunk
            print("[SteamCMD] \(chunk)", terminator: "")

            // Parse chunk lines and present friendlier progress messages to the UI
            Task { @MainActor in
                let lines = chunk.components(separatedBy: "\n").map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                }.filter { !$0.isEmpty }
                var lastFriendly: String? = nil
                for line in lines {
                    let l = line.lowercased()
                    var friendly: String? = nil

                    if l.contains("redirecting stderr") {
                        friendly = "📁 Redirecting Steam logs..."
                    } else if l.contains("logging directory") {
                        friendly = "📁 Preparing Steam logs..."
                    } else if l.contains("checking for available updates") {
                        friendly = "⏳ Checking for updates..."
                    } else if l.contains("verifying installation") {
                        friendly = "🔍 Verifying installation..."
                    } else if l.contains("loading steam api") {
                        friendly = "🔌 Loading Steam API..."
                    } else if l.contains("logging in using cached credentials")
                        || l.contains("using cached login")
                    {
                        friendly = "🔐 Using saved Steam login..."
                    } else if l.contains("logging in user") {
                        friendly = "🔄 Authenticating with Steam..."
                    } else if l.contains("waiting for client config") || l.contains("client config")
                    {
                        friendly = "⏳ Loading Steam configuration..."
                    } else if l.contains("waiting for user info") || l.contains("user info") {
                        friendly = "⏳ Retrieving user information..."
                    } else if l.contains("waiting for confirmation") {
                        friendly = "🔐 Waiting for Steam Guard confirmation..."
                    } else if l.contains("update state") || l.contains("updating workshop items")
                        || l.contains("preallocating") || l.contains("progress:")
                    {
                        // Try to extract a numeric progress value
                        if let regex = try? NSRegularExpression(
                            pattern: "progress:\\s*([0-9]+(?:\\.[0-9]+)?)",
                            options: [.caseInsensitive])
                        {
                            let nsLine = line as NSString
                            if let m = regex.firstMatch(
                                in: line, options: [],
                                range: NSRange(location: 0, length: nsLine.length)),
                                m.numberOfRanges >= 2
                            {
                                let p = nsLine.substring(with: m.range(at: 1))
                                friendly = "⬇️ Updating Workshop items: \(p)%"
                            } else {
                                // Fallback: try to find a bare percent number
                                if let regex2 = try? NSRegularExpression(
                                    pattern: "([0-9]{1,3}(?:\\.[0-9]+)?)\\s*%",
                                    options: [.caseInsensitive]),
                                    let m2 = regex2.firstMatch(
                                        in: line, options: [],
                                        range: NSRange(location: 0, length: nsLine.length)),
                                    m2.numberOfRanges >= 2
                                {
                                    let p2 = nsLine.substring(with: m2.range(at: 1))
                                    friendly = "⬇️ Updating Workshop items: \(p2)%"
                                } else {
                                    friendly = "⬇️ Updating Workshop items..."
                                }
                            }
                        } else {
                            friendly = "⬇️ Updating Workshop items..."
                        }
                    } else if l.contains("success!") || l.contains("subscriptions updated")
                        || l.contains("download complete") || l.contains("fully installed")
                    {
                        friendly = "✅ Subscriptions updated"
                    } else if l.contains("timed out") && l.contains("update") {
                        friendly = "⚠️ Update timed out waiting for update to start"
                    } else if l.contains("operation not permitted") {
                        friendly = "❌ Permission denied while running SteamCMD"
                    } else if l.range(
                        of: "error! app '?\\d+'? state is 0x", options: .regularExpression) != nil
                    {
                        friendly = "❌ SteamCMD reported an app update error"
                    } else if !line.isEmpty {
                        // Default: show the raw line (trimmed)
                        friendly = line
                    }

                    lastFriendly = friendly
                }

                if let msg = lastFriendly {
                    self.downloadProgress = msg
                }
            }
        }

        process.waitUntilExit()
        handle.readabilityHandler = nil

        let remainingData = handle.readDataToEndOfFile()
        if let remaining = String(data: remainingData, encoding: .utf8), !remaining.isEmpty {
            output += remaining
            print("[SteamCMD] \(remaining)", terminator: "")
        }

        if process.terminationStatus != 0 {
            if output.contains("operation not permitted") {
                throw SteamCMDError.permissionDenied(
                    "Execution blocked. Try moving steamcmd to ~/Steam and running: chmod +x steamcmd && xattr -d com.apple.quarantine steamcmd"
                )
            }
            throw SteamCMDError.downloadFailed(output)
        }

        return output
    }

    func installSteamCMD(to installDir: URL? = nil) async throws -> URL {
        let baseDir =
            installDir
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Steam")
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let archiveURL = URL(
            string: "https://steamcdn-a.akamaihd.net/client/installer/steamcmd_osx.tar.gz")!
        downloadProgress = "Downloading SteamCMD..."

        let (tmpFile, response) = try await URLSession.shared.download(from: archiveURL)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SteamCMDError.downloadFailed("Failed to download SteamCMD")
        }

        downloadProgress = "Installing SteamCMD..."
        // Extract archive into baseDir
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = baseDir
        tar.arguments = ["-xzf", tmpFile.path]
        try tar.run()
        tar.waitUntilExit()
        if tar.terminationStatus != 0 { throw SteamCMDError.downloadFailed("Extraction failed") }

        // Pick the installed executable: prefer 'steamcmd', fallback to 'steamcmd.sh'
        let fm = FileManager.default
        let exe = baseDir.appendingPathComponent("steamcmd")
        let sh = baseDir.appendingPathComponent("steamcmd.sh")
        let steamcmd = fm.fileExists(atPath: exe.path) ? exe : sh

        // Ensure executable bit
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["+x", steamcmd.path]
        try? chmod.run()
        chmod.waitUntilExit()

        configuredSteamCMDPath = steamcmd
        return steamcmd
    }

    // Download an app (e.g., Wallpaper Engine) using steamcmd into a chosen install directory.
    // Supports forcing platform type (useful to fetch Windows files on macOS).
    func downloadApp(appID: String, forcePlatform: String = "windows", installDir: URL? = nil)
        async throws -> URL
    {
        guard isSteamCMDInstalled else { throw SteamCMDError.notInstalled }

        // Destination dir for the app installation (use configured base or the default)
        let base = installDir ?? effectiveAppInstallBase.appendingPathComponent(appID)

        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

        downloadProgress = "Downloading app \(appID)..."

        try prepareSteamCMD()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")

        // Use steamcmd's force platform setting to request Windows build.
        // Build command: cd to steam directory, run steamcmd with force platform and force_install_dir
        let escapedInstall = base.path.replacingOccurrences(of: "'", with: "'\\''")
        var cmd = "cd '\(steamDirectoryURL.path)' && ./\(steamCMDURL.lastPathComponent) "
        cmd += "+@sSteamCmdForcePlatformType \(forcePlatform) "
        // Use existing login state if possible; otherwise anonymous
        if isLoggedIn {
            cmd += "+login \(username) "
        } else {
            cmd += "+login anonymous "
        }
        cmd += "+app_update \(appID) validate +quit"

        process.arguments = ["-c", cmd]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        try process.run()

        let outHandle = pipe.fileHandleForReading
        // Read output asynchronously to update progress
        outHandle.readabilityHandler = { handle in
            let data = handle.availableData
            if let s = String(data: data, encoding: .utf8), !s.isEmpty {
                Task { @MainActor in
                    self.downloadProgress =
                        s.components(separatedBy: "\n").last ?? self.downloadProgress
                }
                print("[SteamCMD app_update] \(s)", terminator: "")
            }
        }

        process.waitUntilExit()
        outHandle.readabilityHandler = nil

        // Read any remaining output and check for explicit SteamCMD error states
        let remainingData = pipe.fileHandleForReading.readDataToEndOfFile()
        let remainingOutput = String(data: remainingData, encoding: .utf8) ?? ""

        // If SteamCMD printed an "Error! App 'NNNN' state is 0x..." line, treat as failure
        if remainingOutput.range(
            of: #"Error! App '?\d+'? state is 0x"#, options: .regularExpression) != nil
        {
            if remainingOutput.contains("operation not permitted") {
                throw SteamCMDError.permissionDenied(
                    "Execution blocked. Try removing quarantine on steamcmd or moving it to ~/Steam"
                )
            }
            throw SteamCMDError.downloadFailed("App download failed: \(remainingOutput)")
        }

        if process.terminationStatus != 0 {
            let output = remainingOutput
            if output.contains("operation not permitted") {
                throw SteamCMDError.permissionDenied(
                    "Execution blocked. Try removing quarantine on steamcmd or moving it to ~/Steam"
                )
            }
            throw SteamCMDError.downloadFailed("App download failed: \(output)")
        }

        downloadProgress = "App download complete"
        lastDownloadedPath = base
        return base
    }

    // Search for valid Wallpaper Engine asset roots under a directory.
    func findAssetRoots(in directory: URL) -> [URL] {
        var found: [URL] = []
        let fm = FileManager.default
        if let enumerator = fm.enumerator(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])
        {
            for case let url as URL in enumerator {
                if url.lastPathComponent.lowercased() == "assets" {
                    // verify presence of shaders/common.h
                    let shaderHeader = url.appendingPathComponent("shaders/common.h")
                    if fm.fileExists(atPath: shaderHeader.path) {
                        found.append(url)
                    }
                }
            }
        }
        return found
    }

    // Copy discovered asset roots to a destination directory. Returns list of copied destinations.
    func extractAssetRoots(_ roots: [URL], to destination: URL) throws -> [URL] {
        var results: [URL] = []
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for root in roots {
            var dest = destination.appendingPathComponent(
                root.deletingLastPathComponent().lastPathComponent)
            // If collision, append numeric suffix
            var index = 1
            while fm.fileExists(atPath: dest.path) {
                dest = destination.appendingPathComponent(
                    "\(root.deletingLastPathComponent().lastPathComponent)-\(index)")
                index += 1
            }
            try fm.copyItem(at: root, to: dest)
            results.append(dest)
        }
        return results
    }

    // Convenience: download an app and extract asset roots into the chosen destination.
    func downloadAppAndExtractAssets(appID: String, destination: URL) async throws -> Bool {
        let installDir = try await downloadApp(appID: appID)
        let roots = findAssetRoots(in: installDir)
        if roots.isEmpty {
            throw SteamCMDError.downloadFailed("No asset folders found in installed app")
        }
        return true
        // return try extractAssetRoots(roots, to: destination)
    }

    // Scan local Steam caches and userdata for workshop item IDs the user has visited
    // or subscribed to. This is heuristic-based (htmlcache + userdata content) and
    // may return visited items as well; it's intended to provide a list for
    // SteamCMD-driven downloads without opening the browser.
    func scanSubscribedWorkshopIDs() -> [String] {
        let fm = FileManager.default
        var found = Set<String>()

        let home = fm.homeDirectoryForCurrentUser
        let steamRoot =
            home
            .appendingPathComponent("Library")
            .appendingPathComponent("Application Support")
            .appendingPathComponent("Steam")

        // 1) Scan htmlcache for links containing filedetails/?id=
        let htmlcache = steamRoot.appendingPathComponent("htmlcache")
        if fm.fileExists(atPath: htmlcache.path) {
            if let files = try? fm.contentsOfDirectory(
                at: htmlcache, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            {
                for file in files {
                    if let data = try? Data(contentsOf: file),
                        let s = String(data: data, encoding: .utf8)
                    {
                        extractWorkshopIDs(from: s, into: &found)
                    }
                }
            }
        }

        // 2) Scan userdata for small files that may contain workshop IDs (VDF/html/json)
        let userdata = steamRoot.appendingPathComponent("userdata")
        if fm.fileExists(atPath: userdata.path) {
            if let users = try? fm.contentsOfDirectory(
                at: userdata, includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles])
            {
                for userDir in users {
                    if let enumerator = fm.enumerator(
                        at: userDir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                        options: [.skipsHiddenFiles])
                    {
                        for case let fileURL as URL in enumerator {
                            // Skip large files to avoid heavy reads
                            if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                                let size = attrs[.size] as? NSNumber
                            {
                                if size.intValue > 200_000 { continue }
                            }
                            if let data = try? Data(contentsOf: fileURL),
                                let s = String(data: data, encoding: .utf8)
                            {
                                extractWorkshopIDs(from: s, into: &found)
                            }
                        }
                    }
                }
            }
        }

        return Array(found).sorted()
    }

    private func extractWorkshopIDs(from text: String, into set: inout Set<String>) {
        do {
            let patterns = [
                "filedetails\\?id=(\\d+)",
                "filedetails/\\?id=(\\d+)",
                "PublishedFileId\\D*(\\d{6,20})",
                "\\\"publishedfileid\\\"\\s*[:=]\\s*\\\"?(\\d+)\\\"?",
            ]
            for pat in patterns {
                let re = try NSRegularExpression(pattern: pat, options: .caseInsensitive)
                let ns = text as NSString
                let matches = re.matches(
                    in: text, options: [], range: NSRange(location: 0, length: ns.length))
                for m in matches {
                    if m.numberOfRanges >= 2 {
                        let r = m.range(at: 1)
                        if r.location != NSNotFound {
                            let id = ns.substring(with: r)
                            if !id.isEmpty { set.insert(id) }
                        }
                    }
                }
            }
        } catch {
            // Ignore regex errors — nothing to extract
        }
    }
}

enum SteamCMDError: LocalizedError {
    case notInstalled
    case notLoggedIn
    case invalidURL
    case loginFailed(String)
    case downloadFailed(String)
    case permissionDenied(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            let expected1 = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                "Steam/steamcmd"
            ).path
            let expected2 = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                "Steam/steamcmd.sh"
            ).path
            return
                "SteamCMD not found. Install it or choose an existing executable (expected at \(expected1) or \(expected2))."
        case .notLoggedIn:
            return "You must be logged in to download workshop items"
        case .invalidURL:
            return
                "Invalid Steam Workshop URL. Expected format: https://steamcommunity.com/sharedfiles/filedetails/?id=XXXXXXXXX"
        case .loginFailed(let message):
            return "Login failed: \(message)"
        case .downloadFailed(let message):
            return "Download failed: \(message)"
        case .permissionDenied(let message):
            return "Permission issue: \(message)"
        }
    }
}

extension String {
    fileprivate var indicatesSteamLoginFailure: Bool {
        contains("Invalid Password")
            || contains("Login Failure")
            || contains("FAILED")
            || contains("No cached credentials")
            || contains("No cached login")
            || contains("Steam Guard")
            || contains("two-factor")
            || contains("requires password")
            || contains("Enter the current code")
    }
}
