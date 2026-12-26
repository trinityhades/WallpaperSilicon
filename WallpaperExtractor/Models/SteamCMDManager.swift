import AppKit
import Combine
import CryptoKit
import Foundation
import WebKit

extension Notification.Name {
    static let workshopItemsChanged = Notification.Name("WorkshopItemsChanged")
}

/// The Steam job the app is running, described for people rather than for a log.
struct SteamActivity: Equatable {
    var title: String
    var detail: String = ""
    /// Nil while the amount of work is unknown.
    var fraction: Double?
}

enum SteamLoginPhase: Equatable {
    case idle
    case contacting
    case awaitingPhoneApproval
}

struct SteamSyncResult: Equatable {
    var downloaded = 0
    var alreadyInLibrary = 0
    var failed = 0

    var message: String {
        if downloaded + alreadyInLibrary + failed == 0 {
            return "You aren’t subscribed to any wallpapers yet."
        }
        var parts: [String] = []
        if downloaded > 0 { parts.append("Added \(downloaded) wallpaper\(downloaded == 1 ? "" : "s")") }
        if failed > 0 { parts.append("\(failed) couldn’t be downloaded") }
        if parts.isEmpty {
            return alreadyInLibrary == 1
                ? "Your subscription is already in your library."
                : "All \(alreadyInLibrary) of your subscriptions are already in your library."
        }
        return parts.joined(separator: ". ") + "."
    }
}

@MainActor
class SteamCMDManager: ObservableObject {
    /// Every screen shares one session, so signing in anywhere signs in everywhere.
    static let shared = SteamCMDManager()

    @Published private(set) var isLoggedIn: Bool = false
    @Published private(set) var username: String = ""
    @Published private(set) var loginPhase: SteamLoginPhase = .idle
    @Published private(set) var activity: SteamActivity?
    @Published private(set) var isDownloading: Bool = false
    @Published var lastDownloadedPath: URL?
    @Published var configuredSteamCMDPath: URL? {
        didSet {
            if let url = configuredSteamCMDPath {
                defaults.set(url.path, forKey: Self.defaultsKey)
            } else {
                defaults.removeObject(forKey: Self.defaultsKey)
            }
            objectWillChange.send()
        }
    }

    private static let defaultsKey = "WallpaperSilicon.steamcmd.path"
    private static let installBaseDefaultsKey = "WallpaperSilicon.steamcmd.installBase"
    private static let assetRootDefaultsKey = "WallpaperSilicon.steamcmd.selectedAssetRoot"
    private static let keychainService = "WallpaperSilicon"
    private static let steamUsernameAccount = "steam.username"
    private static let steamPasswordAccount = "steam.password"
    /// Account whose SteamCMD session last worked. Steam keeps the session itself.
    private static let sessionAccountDefaultsKey = "WallpaperSilicon.steamcmd.sessionAccount"

    // Optional configured base directory for app installs (root that contains per-app folders).
    @Published var configuredAppInstallBase: URL? {
        didSet {
            if let url = configuredAppInstallBase {
                defaults.set(url.path, forKey: Self.installBaseDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.installBaseDefaultsKey)
            }
            objectWillChange.send()
        }
    }

    // Legacy name: this is the user-selected workshop content folder override.
    @Published var selectedAssetRoot: URL? {
        didSet {
            if let url = selectedAssetRoot {
                defaults.set(url.path, forKey: Self.assetRootDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.assetRootDefaultsKey)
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
            .appendingPathComponent("Wallpaper Silicon")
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
    private var isCancelling = false
    // Cache for remote workshop metadata (title + image URL)
    private var remoteWorkshopCache: [String: (title: String?, imageURL: URL?)] = [:]

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        reloadSavedState()
    }

    /// Reads the saved account and folders. Runs again after settings move over from an older app.
    func reloadSavedState() {
        if let savedUser = Keychain.loadString(
            service: Self.keychainService, account: Self.steamUsernameAccount)
        {
            username = savedUser
        }

        if let saved = defaults.string(forKey: Self.defaultsKey) {
            let url = URL(fileURLWithPath: saved)
            if FileManager.default.fileExists(atPath: url.path) { configuredSteamCMDPath = url }
        }
        if let savedBase = defaults.string(forKey: Self.installBaseDefaultsKey) {
            let url = URL(fileURLWithPath: savedBase)
            if FileManager.default.fileExists(atPath: url.path) { configuredAppInstallBase = url }
        }

        if let savedAsset = defaults.string(forKey: Self.assetRootDefaultsKey) {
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

    /// SteamCMD is on this Mac but cannot start until Rosetta is installed.
    var needsRosetta: Bool {
        guard let url = effectiveSteamCMDURL else { return false }
        return Rosetta.isMissing(for: url)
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

    /// Trusts the last session that worked. If Steam has since expired it, the next request
    /// reports that and the app asks for a new sign-in.
    func checkLoginStatus() {
        let account = defaults.string(forKey: Self.sessionAccountDefaultsKey) ?? ""
        isLoggedIn = isSteamCMDInstalled && !username.isEmpty && account == username
    }

    var savedPassword: String? {
        Keychain.loadString(service: Self.keychainService, account: Self.steamPasswordAccount)
    }

    func savePassword(_ password: String?) {
        if let password {
            try? Keychain.saveString(
                service: Self.keychainService, account: Self.steamPasswordAccount, value: password)
        } else {
            Keychain.delete(service: Self.keychainService, account: Self.steamPasswordAccount)
        }
        objectWillChange.send()
    }

    func loginWithCachedCredentials(username: String) async throws {
        try await signIn(
            username: username,
            arguments: { ["+@NoPromptForPassword", "1", "+login", $0, "+quit"] },
            secrets: [], usesSavedSession: true)
    }

    func login(username: String, password: String, steamGuardCode: String? = nil) async throws {
        guard !password.isEmpty else { throw SteamCMDError.signIn(.invalidPassword) }
        let code = steamGuardCode?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try await signIn(
            username: username,
            arguments: { account in
                (code.isEmpty ? [] : ["+set_steam_guard_code", code])
                    + ["+login", account, password, "+quit"]
            },
            secrets: [password, code], usesSavedSession: false)
    }

    private func signIn(
        username: String,
        arguments: (String) -> [String],
        secrets: [String],
        usesSavedSession: Bool
    ) async throws {
        guard isSteamCMDInstalled else { throw SteamCMDError.notInstalled }
        let account = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty else { throw SteamCMDError.notLoggedIn }
        try prepareSteamCMD()

        loginPhase = .contacting
        defer { loginPhase = .idle }
        let output = try await runSteamCMD(
            arguments: arguments(account), redacting: secrets,
            onOutput: { [weak self] output in
                guard let self, self.loginPhase != .idle,
                    SteamOutputParser.isAwaitingPhoneApproval(output) else { return }
                self.loginPhase = .awaitingPhoneApproval
            })

        var outcome = SteamOutputParser.loginOutcome(in: output)
        // Steam also answers "Invalid Password" when a saved session is no longer valid.
        if usesSavedSession, outcome != .signedIn, outcome != .offline, outcome != .rateLimited {
            outcome = .sessionExpired
        }
        guard outcome == .signedIn else {
            if account == self.username { markSessionExpired() }
            throw SteamCMDError.signIn(outcome)
        }

        self.username = account
        isLoggedIn = true
        defaults.set(account, forKey: Self.sessionAccountDefaultsKey)
        try? Keychain.saveString(
            service: Self.keychainService, account: Self.steamUsernameAccount, value: account)
    }

    /// Forgets the account in this app. SteamCMD's own cached session is shared with other Steam
    /// tools on this Mac, so it is left alone.
    func signOut() async {
        await cancelCurrentOperation()
        Keychain.delete(service: Self.keychainService, account: Self.steamUsernameAccount)
        Keychain.delete(service: Self.keychainService, account: Self.steamPasswordAccount)
        defaults.removeObject(forKey: Self.sessionAccountDefaultsKey)
        username = ""
        isLoggedIn = false
        await SteamWebSession.signOut()
    }

    func cancelCurrentOperation() async {
        isCancelling = true
        await SteamSubprocessRunner.shared.cancel()
    }

    private func markSessionExpired() {
        isLoggedIn = false
        defaults.removeObject(forKey: Self.sessionAccountDefaultsKey)
    }

    /// Checks the sign-in part of a download run and turns a stale session into a clear request.
    private func requireSession(in output: String) throws {
        let outcome = SteamOutputParser.loginOutcome(in: output)
        guard outcome != .signedIn, outcome != .unknown else { return }
        if outcome == .offline || outcome == .rateLimited { throw SteamCMDError.signIn(outcome) }
        markSessionExpired()
        throw SteamCMDError.signIn(.sessionExpired)
    }

    private func begin(_ activity: SteamActivity) throws {
        guard !isDownloading else { throw SteamCMDError.busy }
        isCancelling = false
        isDownloading = true
        self.activity = activity
    }

    private func finishActivity() {
        isDownloading = false
        activity = nil
    }

    nonisolated static func workshopItemID(at url: URL?) -> String? {
        guard let url, let host = url.host?.lowercased(),
            ["steamcommunity.com", "www.steamcommunity.com"].contains(host),
            ["sharedfiles/filedetails", "workshop/filedetails"].contains(
                url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))),
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let id = components.queryItems?.first(where: { $0.name == "id" })?.value,
            !id.isEmpty, id.count <= 20, id.allSatisfy({ $0.isASCII && $0.isNumber })
        else { return nil }
        return id
    }

    func parseWorkshopURL(_ urlString: String) throws -> String {
        // If the caller passed just the numeric ID (e.g. "2360329512"), accept it.
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let idOnlyPattern = "^\\d{6,20}$"
        if trimmed.range(of: idOnlyPattern, options: .regularExpression) != nil {
            return trimmed
        }

        // Or a page address such as https://steamcommunity.com/sharedfiles/filedetails/?id=2360329512
        guard let id = Self.workshopItemID(at: URL(string: trimmed)) else {
            throw SteamCMDError.invalidURL
        }
        return id
    }

    @discardableResult
    func downloadWorkshopItem(workshopID: String, title: String? = nil) async throws -> URL {
        guard isSteamCMDInstalled else { throw SteamCMDError.notInstalled }
        guard isLoggedIn else { throw SteamCMDError.notLoggedIn }
        try prepareSteamCMD()
        try begin(SteamActivity(title: title.map { "Downloading “\($0)”" } ?? "Downloading wallpaper",
            detail: "Connecting to Steam…"))
        defer { finishActivity() }

        let output = try await runSteamCMD(
            arguments: [
                "+login", username,
                "+workshop_download_item", workshopAppID, workshopID, "validate",
                "+quit",
            ],
            onOutput: { [weak self] output in self?.showTransfer(output) })
        try requireSession(in: output)
        if let reason = SteamOutputParser.failedItems(in: output)[workshopID] {
            throw SteamCMDError.downloadFailed(SteamOutputParser.itemFailureMessage(reason))
        }

        // Steam says where it saved the item; fall back to its usual folder.
        let url = SteamOutputParser.downloadedItems(in: output)[workshopID]
            ?? steamWorkshopContentURL.appendingPathComponent(workshopID)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SteamCMDError.downloadFailed(SteamOutputParser.itemFailureMessage(""))
        }
        lastDownloadedPath = url
        NotificationCenter.default.post(name: .workshopItemsChanged, object: nil)
        return url
    }

    private var steamWorkshopContentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Steam/steamapps/workshop/content")
            .appendingPathComponent(workshopAppID)
    }

    /// Wallpapers that presets among these items need and that are not on this Mac.
    private func missingPresetBaseIDs(among ids: [String]) -> [String] {
        Array(Set(ids.compactMap { id in
            workshopContentRoots.lazy
                .compactMap { try? WallpaperProjectLoader.loadProject(at: $0.appendingPathComponent(id)) }
                .first?.missingPresetBaseID
        }))
    }

    /// Workshop IDs whose folders are already on this Mac.
    var downloadedWorkshopIDs: Set<String> {
        Set(workshopContentRoots.flatMap {
            (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? []
        })
    }

    private func showTransfer(_ output: String) {
        guard activity != nil else { return }
        if let progress = SteamOutputParser.transferProgress(in: output) {
            activity?.fraction = progress.fraction
            if let done = progress.completedBytes, let total = progress.totalBytes, total > 0 {
                activity?.detail = "\(Self.byteText(done)) of \(Self.byteText(total))"
                return
            }
        }
        if output.localizedCaseInsensitiveContains("downloading") {
            activity?.detail = "Downloading from Steam…"
        }
    }

    private static func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Downloads every subscribed wallpaper that is not on this Mac yet.
    func updateWallpaperEngineSubscriptions() async throws -> SteamSyncResult {
        guard isSteamCMDInstalled else { throw SteamCMDError.notInstalled }
        guard isLoggedIn else { throw SteamCMDError.notLoggedIn }
        try prepareSteamCMD()
        try begin(SteamActivity(title: "Syncing subscriptions", detail: "Reading your subscription list…"))
        defer {
            finishActivity()
            NotificationCenter.default.post(name: .workshopItemsChanged, object: nil)
        }

        let subscribed = try await scrapeSubscribedWorkshopItemIDsUsingWebView(appID: workshopAppID)
            .filter { $0.range(of: #"^\d{6,20}$"#, options: .regularExpression) != nil }
        let existing = downloadedWorkshopIDs
        let missing = subscribed.filter { !existing.contains($0) }
        var result = SteamSyncResult(alreadyInLibrary: subscribed.count - missing.count)

        // Several items share one SteamCMD run; the size keeps the command line within limits.
        let chunkSize = 50
        for start in stride(from: 0, to: missing.count, by: chunkSize) {
            if isCancelling { throw SteamProcessRunnerError.cancelled }
            let chunk = Array(missing[start..<min(start + chunkSize, missing.count)])
            let finishedBefore = result.downloaded + result.failed
            let total = missing.count
            activity?.detail = "Wallpaper \(finishedBefore + 1) of \(total)"
            activity?.fraction = Double(finishedBefore) / Double(total)

            let output = try await runSteamCMD(
                arguments: ["+login", username, "+@sSteamCmdForcePlatformType", "windows"]
                    + chunk.flatMap { ["+workshop_download_item", workshopAppID, $0, "validate"] }
                    + ["+quit"],
                onOutput: { [weak self] output in
                    let done = finishedBefore + SteamOutputParser.downloadedItems(in: output).count
                        + SteamOutputParser.failedItems(in: output).count
                    self?.activity?.detail = "Wallpaper \(min(done + 1, total)) of \(total)"
                    self?.activity?.fraction = Double(done) / Double(total)
                })
            try requireSession(in: output)
            let saved = SteamOutputParser.downloadedItems(in: output)
            result.downloaded += chunk.filter { saved[$0] != nil }.count
            result.failed += chunk.filter { saved[$0] == nil }.count
        }
        // A preset names its base only once it is here. Bases are not subscriptions, so they
        // stay out of the count; opening the preset asks again for one that failed.
        let wanted = missingPresetBaseIDs(among: subscribed)
        for start in stride(from: 0, to: wanted.count, by: chunkSize) {
            if isCancelling { throw SteamProcessRunnerError.cancelled }
            activity?.detail = "Getting the wallpapers your presets need…"
            activity?.fraction = nil
            let output = try await runSteamCMD(
                arguments: ["+login", username, "+@sSteamCmdForcePlatformType", "windows"]
                    + wanted[start..<min(start + chunkSize, wanted.count)].flatMap {
                        ["+workshop_download_item", workshopAppID, $0, "validate"]
                    } + ["+quit"])
            try requireSession(in: output)
        }
        return result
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

    func scrapeSubscribedWorkshopItemIDsUsingWebView(appID: String) async throws -> [String] {
        guard await SteamWebSession.isSignedIn() else { throw SteamCMDError.webSignInRequired }

        // Must run on main actor because WKWebView is UI-related
        let webpagePrefs = WKWebpagePreferences()
        webpagePrefs.allowsContentJavaScript = true
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences = webpagePrefs
        config.websiteDataStore = WKWebsiteDataStore.default()

        let webView = WKWebView(frame: .zero, configuration: config)
        // Use a common desktop UA to avoid mobile variants
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/100 Safari/537.36"

        // Helper to load a URL and wait until finished
        class NavDelegate: NSObject, WKNavigationDelegate {
            var finishedContinuation: CheckedContinuation<Void, Error>?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                finishedContinuation?.resume()
                finishedContinuation = nil
            }
            func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
                finishedContinuation?.resume(throwing: error)
                finishedContinuation = nil
            }
            func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
                finishedContinuation?.resume(throwing: error)
                finishedContinuation = nil
            }
        }

        let delegate = NavDelegate()
        webView.navigationDelegate = delegate

        func loadURL(_ url: URL) async throws {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                delegate.finishedContinuation = cont
                webView.load(URLRequest(url: url))
            }
        }

        // JS snippet to extract items and last page number from the current DOM
        // Use a raw Swift multiline string so backslashes (e.g. \1) are preserved verbatim.
        let extractScript = #"""
        (function() {
            function getCurrSubscribed() {
                const currElements = Array.from(document.querySelectorAll('.workshopItemSubscription, .workshopItem'));
                const list = [];
                for (const ele of currElements) {
                    try {
                        // Skip unsubscribed or hidden sections
                        if (!ele.id) continue;
                        if (/unsubscribed/i.test(ele.id)) continue;
                        const style = window.getComputedStyle(ele);
                        if (style && (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0')) continue;

                        // Prefer anchors that point to sharedfiles/filedetails
                        const titleLink = ele.querySelector('a[href*="/sharedfiles/filedetails/"], a[href*="sharedfiles/filedetails"]') || ele.querySelector('a');

                        const titleEle = ele.querySelector('.workshopItemTitle') || (titleLink ? titleLink : null);
                        const thumbEle = ele.querySelector('.workshopItemPreviewImage img, .workshopItemPreviewImage, .workshopItemPreviewHolder img, img.workshopItemPreviewImage, .backgroundImg');

                        const title = titleEle ? (titleEle.innerText || titleEle.textContent || '').trim() : '';
                        const link = titleLink ? (titleLink.href || titleLink.getAttribute('href') || '') : '';

                        let thumb = '';
                        if (thumbEle) {
                            if (thumbEle.tagName && thumbEle.tagName.toLowerCase() === 'img') {
                                thumb = thumbEle.getAttribute('src') || thumbEle.src || thumbEle.getAttribute('data-src') || '';
                            } else {
                                const srcAttr = thumbEle.getAttribute && (thumbEle.getAttribute('src') || thumbEle.getAttribute('data-src'));
                                if (srcAttr) thumb = srcAttr;
                                else {
                                    const bg = window.getComputedStyle(thumbEle).backgroundImage;
                                    if (bg && bg !== 'none') {
                                        const m = /^url\((['\"]?)(.*)\1\)$/.exec(bg);
                                        if (m) thumb = m[2];
                                    }
                                }
                            }
                            thumb = thumb.replace(/\?.*/, '');
                        }

                        list.push({ title: title, link: link, thumb: thumb });
                    } catch (e) { /* ignore */ }
                }
                return list;
            }
            function getLastPage() {
                try {
                    const paging = document.querySelector('.workshopBrowsePagingControls') || document.querySelector('.workshopBrowsePaging');
                    if (!paging) return 1;
                    const links = paging.querySelectorAll('.pagelink');
                    if (!links || links.length === 0) {
                        const cur = paging.querySelector('.page_current') || document.querySelector('.page_current');
                        if (cur) {
                            const n = parseInt((cur.innerText || cur.textContent || '').trim(), 10);
                            return isNaN(n) ? 1 : n;
                        }
                        return 1;
                    }
                    const last = links[links.length - 1].innerText;
                    const n = parseInt(last, 10);
                    return isNaN(n) ? 1 : n;
                } catch (e) { return 1; }
            }
            return { items: getCurrSubscribed(), lastPage: getLastPage() };
        })();
        """#

        // Only pages that list this account's subscriptions. A general Workshop page would
        // return popular items the user never asked for.
        let basePatterns = [
            "https://steamcommunity.com/my/myworkshopfiles/?appid=%@&p=%d&browsefilter=mysubscriptions",
            "https://steamcommunity.com/workshop/myfiles/?appid=%@&p=%d&browsefilter=mysubscriptions",
            "https://steamcommunity.com/workshop/myfiles/?appid=%@&p=%d&browsefilter=subscribed",
        ]

        var profilePatterns: [String] = []
        var steamProfileID: String? = nil
        if !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            steamProfileID = findSteamID64ForUsername(username)
        }
        if steamProfileID != nil {
            profilePatterns = [
                "https://steamcommunity.com/profiles/%@/myworkshopfiles/?appid=%@&p=%d&browsefilter=mysubscriptions"
            ]
        }

        // Try patterns until one yields subscription items. We track whether the
        // chosen pattern needs the profile ID as the first format parameter.
        var chosenPatternTemplate: String? = nil
        var chosenPatternIsProfile = false
        var page1Result: (items: [[String: Any]], lastPage: Int)? = nil

        func evaluateExtraction() async throws -> ([String: Any], Int)? {
            // Wrap the extractor execution in a JS try/catch so evaluateJavaScript
            // never raises a JS exception; instead we always return a JSON string
            // with an optional __error field.
            let jsToRun = "(function(){ try{ var r = " + extractScript + "; return JSON.stringify({ items: r.items, lastPage: r.lastPage, __error: null }); } catch(e) { return JSON.stringify({ items: [], lastPage: 1, __error: (e && (e.stack || e.toString())) }); } })();"

            let jsonStr: String = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                webView.evaluateJavaScript(jsToRun) { result, error in
                    if let err = error { cont.resume(throwing: err); return }
                    if let s = result as? String { cont.resume(returning: s); return }
                    if let obj = result {
                        if JSONSerialization.isValidJSONObject(obj) {
                            if let d = try? JSONSerialization.data(withJSONObject: obj, options: []), let s = String(data: d, encoding: .utf8) {
                                cont.resume(returning: s); return
                            }
                        }
                    }
                    cont.resume(throwing: NSError(domain: "SteamCMDManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unexpected JS result"]))
                }
            }

            if let data = jsonStr.data(using: .utf8), let obj = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
                if let errText = obj["__error"] as? String, !errText.isEmpty {
                    print("[SteamCMDManager] JS extractor error: \(errText)")
                    throw SteamCMDError.downloadFailed("JavaScript error: \(errText)")
                }
                let last: Int
                if let lp = obj["lastPage"] as? Int { last = lp }
                else if let lps = obj["lastPage"] as? String, let n = Int(lps) { last = n }
                else { last = 1 }
                return (obj, last)
            }
            return nil
        }

        /// Nil means the page could not be loaded; empty items mean it loaded without any.
        func loadList(_ urlString: String) async throws -> (items: [[String: Any]], lastPage: Int)? {
            if isCancelling { throw SteamProcessRunnerError.cancelled }
            guard let url = URL(string: urlString) else { return nil }
            do { try await loadURL(url) } catch { return nil }
            // Steam redirects here once the web session has expired.
            if webView.url?.path.lowercased().hasPrefix("/login") == true {
                throw SteamCMDError.webSignInRequired
            }
            guard let (obj, last) = try? await evaluateExtraction(),
                let items = obj["items"] as? [[String: Any]] else { return ([], 1) }
            return (items, last)
        }

        var candidates = basePatterns.map { (template: $0, isProfile: false) }
        if steamProfileID != nil { candidates += profilePatterns.map { (template: $0, isProfile: true) } }
        var loadedPages = 0
        for candidate in candidates {
            let address = candidate.isProfile
                ? String(format: candidate.template, steamProfileID ?? "", appID, 1)
                : String(format: candidate.template, appID, 1)
            guard let page = try await loadList(address) else { continue }
            loadedPages += 1
            guard !page.items.isEmpty else { continue }
            chosenPatternTemplate = candidate.template
            chosenPatternIsProfile = candidate.isProfile
            page1Result = page
            break
        }
        if loadedPages == 0 { throw SteamCMDError.signIn(.offline) }

        var foundIDs: [String] = []

        if let usedTemplate = chosenPatternTemplate {
            // If we have page1Result, use it and iterate remaining pages
            let lastPage = page1Result?.lastPage ?? 1
            if let firstItems = page1Result?.items {
                for item in firstItems {
                    if let link = item["link"] as? String {
                        if let id = try? parseWorkshopURL(link) { foundIDs.append(id) }
                    }
                }
            }

            if lastPage > 1 {
                for p in 2...lastPage {
                    if isCancelling { throw SteamProcessRunnerError.cancelled }
                    let urlStr: String
                    if chosenPatternIsProfile {
                        guard let sid = steamProfileID else { continue }
                        urlStr = String(format: usedTemplate, sid, appID, p)
                    } else {
                        urlStr = String(format: usedTemplate, appID, p)
                    }

                    guard let url = URL(string: urlStr) else { continue }
                    do {
                        try await loadURL(url)
                        if let (obj, _) = try await evaluateExtraction(), let items = obj["items"] as? [[String: Any]] {
                            for item in items {
                                if let link = item["link"] as? String {
                                    if let id = try? parseWorkshopURL(link) { foundIDs.append(id) }
                                }
                            }
                        }
                    } catch {
                        print("[SteamCMDManager] Failed to load page \(p): \(error.localizedDescription)")
                    }
                }
            }
        }

        // Deduplicate and return
        let unique = Array(NSOrderedSet(array: foundIDs)) as? [String] ?? Array(Set(foundIDs))
        return unique
    }

    func findSteamID64ForUsername(_ username: String) -> String? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let loginUsers = home
            .appendingPathComponent("Library")
            .appendingPathComponent("Application Support")
            .appendingPathComponent("Steam")
            .appendingPathComponent("config")
            .appendingPathComponent("loginusers.vdf")

        guard fm.fileExists(atPath: loginUsers.path), let data = try? Data(contentsOf: loginUsers), let text = String(data: data, encoding: .utf8) else {
            return nil
        }

        do {
            let pattern = "\"(\\d{17,})\"\\s*\\{[^}]*?\"AccountName\"\\s*\"([^\"]+)\""
            let re = try NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive])
            let ns = text as NSString
            let matches = re.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
            for m in matches {
                if m.numberOfRanges >= 3 {
                    let id = ns.substring(with: m.range(at: 1))
                    let acct = ns.substring(with: m.range(at: 2))
                    if acct.caseInsensitiveCompare(username) == .orderedSame || acct == username {
                        return id
                    }
                }
            }
        } catch {
            // ignore
        }

        return nil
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

    private static func isAssetRoot(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent("shaders/common.h").path)
    }

    /// Whether scenes can find Wallpaper Engine's shared shaders and textures.
    var hasWallpaperEngineAssets: Bool {
        if defaultWallpaperAssetRoot != nil { return true }
        return [effectiveAppInstallBase, effectiveAppInstallBase.appendingPathComponent(workshopAppID)]
            .contains { Self.isAssetRoot($0.appendingPathComponent("assets")) }
    }

    /// Uses a Wallpaper Engine folder, or its assets folder, that is already on this Mac.
    func useExistingAssets(at url: URL) throws {
        guard let root = [url, url.appendingPathComponent("assets")].first(where: Self.isAssetRoot) else {
            throw SteamCMDError.downloadFailed(
                "That folder doesn’t contain Wallpaper Engine’s files. Choose the wallpaper_engine folder or the assets folder inside it.")
        }
        setDefaultWallpaperAssetRoot(root)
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
        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw SteamCMDError.permissionDenied(
                "The selected SteamCMD file is not executable. Choose another installation or explicitly repair its permissions in Finder or Terminal."
            )
        }

        guard !needsRosetta else { throw SteamCMDError.rosettaRequired }

        // Warn if inside app container; execution may be restricted in some setups
        if path.contains("/Library/Containers/") {
            // Not a hard error, but caller may show this info if subsequent exec fails
            print("[SteamCMDManager] steamcmd is inside an app container: \(path)")
        }
    }

    private func runSteamCMD(
        arguments: [String],
        redacting secrets: [String] = [],
        onOutput: @escaping @MainActor (String) -> Void = { _ in }
    ) async throws -> String {
        // SteamCMD exits with this code to ask for a restart after it updates itself.
        let restartStatus: Int32 = 42
        for _ in 0..<3 {
            do {
                return try await SteamSubprocessRunner.shared.run(
                    executable: steamCMDURL,
                    currentDirectory: steamDirectoryURL,
                    arguments: arguments,
                    redacting: secrets,
                    usesTerminal: true,
                    onOutput: { output in Task { @MainActor in onOutput(output) } },
                    stopWhen: { SteamOutputParser.isPromptingForCode($0) }
                ).output
            } catch SteamProcessRunnerError.failed(let status, let output) {
                if status == restartStatus { continue }
                // Steam also exits with an error for a refused sign-in or a missing item.
                // The transcript says which, so let the caller read it.
                return output
            }
        }
        throw SteamCMDError.downloadFailed("SteamCMD kept restarting. Try again in a moment.")
    }

    func installSteamCMD(to installDir: URL? = nil) async throws -> URL {
        let baseDir =
            installDir
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Steam")
        try begin(SteamActivity(title: "Setting up SteamCMD", detail: "Downloading from Valve…"))
        defer { finishActivity() }
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let archiveURL = URL(
            string: "https://steamcdn-a.akamaihd.net/client/installer/steamcmd_osx.tar.gz")!
        let (tmpFile, response) = try await URLSession.shared.download(from: archiveURL)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SteamCMDError.downloadFailed("Valve’s server didn’t return SteamCMD. Try again in a moment.")
        }

        if isCancelling { throw SteamProcessRunnerError.cancelled }
        activity?.detail = "Checking the download…"
        let listing = try await SteamSubprocessRunner.shared.run(
            executable: URL(fileURLWithPath: "/usr/bin/tar"),
            currentDirectory: nil,
            arguments: ["-tzf", tmpFile.path]).output
        let entries = listing.components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard !entries.isEmpty,
            entries.allSatisfy({ entry in
                !entry.hasPrefix("/")
                    && !entry.split(separator: "/").contains("..")
                    && !entry.contains("\\")
            })
        else {
            throw SteamCMDError.downloadFailed("The SteamCMD download looked unsafe, so it wasn’t installed.")
        }

        activity?.detail = "Installing…"
        _ = try await SteamSubprocessRunner.shared.run(
            executable: URL(fileURLWithPath: "/usr/bin/tar"),
            currentDirectory: baseDir,
            arguments: ["-xzf", tmpFile.path])

        // Pick the installed executable: prefer 'steamcmd', fallback to 'steamcmd.sh'
        let fm = FileManager.default
        let exe = baseDir.appendingPathComponent("steamcmd")
        let sh = baseDir.appendingPathComponent("steamcmd.sh")
        let steamcmd = fm.fileExists(atPath: exe.path) ? exe : sh

        // Ensure executable bit
        _ = try? await SteamSubprocessRunner.shared.run(
            executable: URL(fileURLWithPath: "/bin/chmod"),
            currentDirectory: baseDir,
            arguments: ["+x", steamcmd.path])
        _ = try? await SteamSubprocessRunner.shared.run(
            executable: URL(fileURLWithPath: "/usr/bin/xattr"),
            currentDirectory: baseDir,
            arguments: ["-d", "com.apple.quarantine", steamcmd.path])

        configuredSteamCMDPath = steamcmd

        // Setup asks for Rosetta next, and does the first launch after installing it.
        guard !needsRosetta else { return steamcmd }
        try await updateSteamCMD()
        return steamcmd
    }

    /// Installs Rosetta with Apple's own tool. Call only after the user has agreed to Apple's
    /// license, because the tool is told to accept it.
    func installRosetta() async throws {
        try begin(SteamActivity(title: "Installing Rosetta", detail: "Downloading from Apple…"))
        defer { finishActivity() }
        do {
            _ = try await SteamSubprocessRunner.shared.run(
                executable: URL(fileURLWithPath: "/usr/sbin/softwareupdate"),
                currentDirectory: nil,
                arguments: ["--install-rosetta", "--agree-to-license"])
        } catch SteamProcessRunnerError.failed {
            // The check below decides, and explains what to do.
        }
        guard Rosetta.isInstalled else { throw SteamCMDError.rosettaInstallFailed }
        if isSteamCMDInstalled { try await updateSteamCMD() }
    }

    private func updateSteamCMD() async throws {
        // The first launch downloads the rest of SteamCMD. Doing it now keeps that wait out of
        // the sign-in step; if it fails, the next launch simply tries again.
        activity?.detail = "Getting the latest version…"
        _ = try await runSteamCMD(
            arguments: ["+quit"], onOutput: { [weak self] output in self?.showTransfer(output) })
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

        activity?.detail = "Connecting to Steam…"
        try prepareSteamCMD()

        let loginName = isLoggedIn ? username : "anonymous"
        let output = try await runSteamCMD(
            arguments: [
                "+force_install_dir", base.path,
                "+@sSteamCmdForcePlatformType", forcePlatform,
                "+login", loginName,
                "+app_update", appID, "validate",
                "+quit",
            ],
            onOutput: { [weak self] output in self?.showTransfer(output) })
        if isLoggedIn { try requireSession(in: output) }
        if let message = SteamOutputParser.appFailure(in: output) {
            throw SteamCMDError.downloadFailed(message)
        }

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
                root.lastPathComponent)
            // If collision, append numeric suffix
            var index = 1
            while fm.fileExists(atPath: dest.path) {
                dest = destination.appendingPathComponent(
                    "\(root.lastPathComponent)-\(index)")
                index += 1
            }
            try fm.copyItem(at: root, to: dest)
            results.append(dest)
        }
        return results
    }

    // Convenience: download an app and extract asset roots into the chosen destination.
    func downloadAppAndExtractAssets(appID: String, destination: URL) async throws -> Bool {
        guard isLoggedIn else { throw SteamCMDError.notLoggedIn }
        try begin(SteamActivity(title: "Downloading Wallpaper Engine files"))
        defer { finishActivity() }
        let installDir = try await downloadApp(appID: appID)
        activity?.detail = "Preparing files…"
        activity?.fraction = nil
        let roots = findAssetRoots(in: installDir)
        if roots.isEmpty {
            throw SteamCMDError.downloadFailed(
                "Steam didn’t deliver the Wallpaper Engine files. Check that this account owns it.")
        }
        let version = managedAssetVersion(for: roots)
        let versionedDestination = destination.appendingPathComponent(
            "\(appID)-\(version)", isDirectory: true)
        let existing = findAssetRoots(in: versionedDestination)
        let copied = existing.isEmpty
            ? try extractAssetRoots(roots, to: versionedDestination)
            : existing
        guard let managedRoot = copied.first else {
            throw SteamCMDError.downloadFailed("Wallpaper Engine assets could not be prepared")
        }
        setDefaultWallpaperAssetRoot(managedRoot)
        return true
    }

    private func managedAssetVersion(for roots: [URL]) -> String {
        var hasher = SHA256()
        for root in roots.sorted(by: { $0.path < $1.path }) {
            hasher.update(data: Data(root.lastPathComponent.utf8))
            if let values = try? root.resourceValues(forKeys: [
                .contentModificationDateKey, .fileSizeKey,
            ]) {
                hasher.update(data: Data(String(values.contentModificationDate?.timeIntervalSince1970 ?? 0).utf8))
                hasher.update(data: Data(String(values.fileSize ?? 0).utf8))
            }
        }
        return hasher.finalize().prefix(6)
            .map { String(format: "%02x", $0) }
            .joined()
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
    case busy
    case rosettaRequired
    case rosettaInstallFailed
    case webSignInRequired
    case signIn(SteamLoginOutcome)
    case downloadFailed(String)
    case permissionDenied(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            return "SteamCMD isn’t set up yet. Install it from Settings › Steam."
        case .notLoggedIn:
            return "Sign in to Steam to download wallpapers."
        case .invalidURL:
            return "That doesn’t look like a Workshop link. Paste an item’s page address or its ID number."
        case .busy:
            return "Another Steam task is still running. Wait for it to finish, or cancel it first."
        case .rosettaRequired:
            return "SteamCMD needs Apple’s Rosetta on this Mac. Install it from Settings › Steam."
        case .rosettaInstallFailed:
            return "Rosetta couldn’t be installed. Check your internet connection and try again, or run “softwareupdate --install-rosetta” in Terminal."
        case .webSignInRequired:
            return "Sign in to Steam Community to read your subscriptions."
        case .signIn(let outcome):
            return outcome.message
        case .downloadFailed(let message), .permissionDenied(let message):
            return message
        }
    }
}
