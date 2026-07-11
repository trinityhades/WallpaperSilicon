import AppKit
import Combine
import CryptoKit
import Foundation
import WebKit
import ObjectiveC

private var wkScrapeHandlersKey: UInt8 = 0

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

    private static let defaultsKey = "WallpaperSilicon.steamcmd.path"
    private static let installBaseDefaultsKey = "WallpaperSilicon.steamcmd.installBase"
    private static let assetRootDefaultsKey = "WallpaperSilicon.steamcmd.selectedAssetRoot"
    private static let keychainService = "WallpaperSilicon"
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

        let output = try await runSteamCMD(
            arguments: ["+@NoPromptForPassword", "1", "+login", trimmed, "+quit"])
        if output.indicatesSteamLoginFailure {
            isLoggedIn = false
            throw SteamCMDError.loginFailed("Saved Steam login expired. Please sign in again.")
        }

        isLoggedIn = true
        downloadProgress = "Using saved Steam login"
    }

    func login(username: String, password: String, steamGuardCode: String? = nil) async throws {
        guard isSteamCMDInstalled else { throw SteamCMDError.notInstalled }
        let trimmedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUsername.isEmpty, !password.isEmpty else { throw SteamCMDError.notLoggedIn }

        self.username = trimmedUsername
        downloadProgress = "Signing in to Steam…"
        try prepareSteamCMD()

        var arguments: [String] = []
        if let code = steamGuardCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
            arguments += ["+set_steam_guard_code", code]
        }
        arguments += ["+login", trimmedUsername, password, "+quit"]

        let output: String
        do {
            output = try await runSteamCMD(
                arguments: arguments,
                redacting: [password, steamGuardCode ?? "", trimmedUsername])
        } catch {
            isLoggedIn = false
            throw SteamCMDError.loginFailed(error.localizedDescription)
        }

        if output.indicatesSteamLoginFailure || output.localizedCaseInsensitiveContains("invalid password") {
            isLoggedIn = false
            throw SteamCMDError.loginFailed("Invalid Steam credentials or incomplete Steam Guard approval.")
        }
        guard output.localizedCaseInsensitiveContains("logged in ok")
            || output.localizedCaseInsensitiveContains("user info...ok")
        else {
            isLoggedIn = false
            throw SteamCMDError.loginFailed("Steam did not confirm the login.")
        }

        isLoggedIn = true
        downloadProgress = "Signed in to Steam"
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

        try prepareSteamCMD()
        let output = try await runSteamCMD(
            arguments: [
                "+login", username,
                "+workshop_download_item", workshopAppID, workshopID, "validate",
                "+quit",
            ],
            redacting: [username])
        if output.indicatesSteamLoginFailure {
            isLoggedIn = false
            throw SteamCMDError.loginFailed("Your Steam session expired. Sign in again.")
        }

        downloadProgress = "Download complete"
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Steam/steamapps/workshop/content")
            .appendingPathComponent(workshopAppID)
            .appendingPathComponent(workshopID)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SteamCMDError.downloadFailed("Download completed but the Workshop folder was not found.")
        }
        lastDownloadedPath = url
        return url
    }

    func updateWallpaperEngineSubscriptions() async throws {
        guard isSteamCMDInstalled else { throw SteamCMDError.notInstalled }

        if username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let savedUser = Keychain.loadString(
                service: Self.keychainService, account: Self.steamUsernameAccount)
        {
            username = savedUser
        }

       if !isLoggedIn, !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try await loginWithCachedCredentials(username: username)
        }

        guard isLoggedIn, !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SteamCMDError.notLoggedIn
        }

        isDownloading = true
        downloadProgress = "Updating subscribed Wallpaper Engine items (scraper)..."
        defer { isDownloading = false }

        try prepareSteamCMD()

        // Use the embedded WKWebView scraper as the sole method to discover
        // subscribed workshop item IDs. The scraper requires the user to be
        // logged into Steam in the embedded web view session.
        downloadProgress = "Scraping subscribed items from Steam Workshop..."
        let itemIDs: [String]
        do {
            itemIDs = try await scrapeSubscribedWorkshopItemIDsUsingWebView(appID: workshopAppID)
        } catch {
            print("[SteamCMDManager] Scraper failed: \(error.localizedDescription)")
            downloadProgress = "Failed to scrape subscriptions: \(error.localizedDescription)"
            NotificationCenter.default.post(name: .workshopItemsChanged, object: nil)
            return
        }

        if itemIDs.isEmpty {
            downloadProgress = "No subscribed items found via scraper"
            NotificationCenter.default.post(name: .workshopItemsChanged, object: nil)
            return
        }

        // Validate IDs and batch them so we only invoke steamcmd a few times
        let idOnlyPattern = "^\\d{6,20}$"
        var validIDs: [String] = []
        for itemID in itemIDs {
            if itemID.range(of: idOnlyPattern, options: .regularExpression) == nil {
                print("[SteamCMDManager] Skipping invalid item id: \(itemID)")
                continue
            }
            validIDs.append(itemID)
        }

        if validIDs.isEmpty {
            downloadProgress = "No valid subscribed items to download"
            NotificationCenter.default.post(name: .workshopItemsChanged, object: nil)
            return
        }

        // Filter out IDs that already exist in the local Steam workshop content
        let fm = FileManager.default
        let steamWorkshopBase = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library")
            .appendingPathComponent("Application Support")
            .appendingPathComponent("Steam")
            .appendingPathComponent("steamapps")
            .appendingPathComponent("workshop")
            .appendingPathComponent("content")
            .appendingPathComponent(workshopAppID)

        var idsToDownload: [String] = []
        var skipped = 0
        for id in validIDs {
            let p = steamWorkshopBase.appendingPathComponent(id).path
            if fm.fileExists(atPath: p) {
                skipped += 1
                continue
            }
            idsToDownload.append(id)
        }

        if !idsToDownload.isEmpty {
            if skipped > 0 {
                downloadProgress = "Skipping \(skipped) already-downloaded items"
            }
        } else {
            downloadProgress = skipped > 0 ? "All subscribed items already downloaded" : "No subscribed items to download"
            NotificationCenter.default.post(name: .workshopItemsChanged, object: nil)
            return
        }

        // Chunk size chosen to avoid extremely long command lines; tune if needed
        let chunkSize = 50
        for start in stride(from: 0, to: idsToDownload.count, by: chunkSize) {
            let end = min(start + chunkSize, idsToDownload.count)
            let chunk = Array(idsToDownload[start..<end])

            downloadProgress = "Downloading subscribed items \(start+1)-\(end) of \(idsToDownload.count)..."

            var args: [String] = []
            args.append("+login"); args.append(username)
            args.append("+@sSteamCmdForcePlatformType"); args.append("windows")

            for id in chunk {
                args.append("+workshop_download_item"); args.append(workshopAppID); args.append(id); args.append("validate")
            }

            args.append("+quit")

            let output = try await runSteamCMD(arguments: args)
            if output.indicatesSteamLoginFailure {
                isLoggedIn = false
                throw SteamCMDError.loginFailed("Saved Steam login expired. Please sign in again.")
            }

            if output.range(of: #"Error! App '?\\d+'? state is 0x"#, options: .regularExpression) != nil {
                throw SteamCMDError.downloadFailed(output)
            }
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

    func scrapeSubscribedWorkshopItemIDsUsingWebView(appID: String) async throws -> [String] {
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

        // Candidate URL patterns for the user's subscribed workshop pages
        let basePatterns = [
            "https://steamcommunity.com/workshop/myfiles/?appid=%@&p=%d&browsefilter=subscribed",
            "https://steamcommunity.com/sharedfiles/myfiles/?appid=%@&p=%d",
            "https://steamcommunity.com/app/%@/myworkshopfiles/?p=%d",
            "https://steamcommunity.com/app/%@/workshop/?p=%d&browsefilter=subscribed",
            "https://steamcommunity.com/workshop/browse/?appid=%@&p=%d&browsefilter=subscribed",
        ]

        // If we can find a SteamID64 for the current username, include profile-based patterns
        var profilePatterns: [String] = []
        var steamProfileID: String? = nil
        if !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            steamProfileID = findSteamID64ForUsername(username)
        }
        if steamProfileID != nil {
            profilePatterns = [
                "https://steamcommunity.com/profiles/%@/myworkshopfiles/?appid=%@&p=%d&browsefilter=mysubscriptions",
                "https://steamcommunity.com/profiles/%@/myworkshopfiles?appid=%@&p=%d&browsefilter=mysubscriptions",
                "https://steamcommunity.com/profiles/%@/myworkshopfiles/?appid=%@&p=%d",
                "https://steamcommunity.com/profiles/%@/myworkshopfiles?appid=%@&p=%d",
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

        for pat in basePatterns {
            let urlStr = String(format: pat, appID, 1)
            guard let url = URL(string: urlStr) else { continue }
            do {
                try await loadURL(url)
                if let (obj, last) = try await evaluateExtraction(), let items = obj["items"] as? [[String: Any]], !items.isEmpty {
                    chosenPatternTemplate = pat
                    chosenPatternIsProfile = false
                    page1Result = (items: items, lastPage: last)
                    break
                }
            } catch {
                continue
            }
        }

        if chosenPatternTemplate == nil {
            for pat in profilePatterns {
                guard let sid = steamProfileID else { break }
                let urlStr = String(format: pat, sid, appID, 1)
                guard let url = URL(string: urlStr) else { continue }
                do {
                    try await loadURL(url)
                    if let (obj, last) = try await evaluateExtraction(), let items = obj["items"] as? [[String: Any]], !items.isEmpty {
                        chosenPatternTemplate = pat
                        chosenPatternIsProfile = true
                        page1Result = (items: items, lastPage: last)
                        break
                    }
                } catch {
                    continue
                }
            }
        }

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
        } else {
            // Could not automatically detect the subscriptions page in the embedded web view.
            // Present an interactive window so the user can login/ensure the session is available
            // to this WKWebView instance, then click "Scrape" to extract the items.
            let linksFromUser: [String] = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String], Error>) in
                var didResume = false
                var cleanup: (() -> Void)? = nil
                func resumeSuccess(_ v: [String]) {
                    if !didResume {
                        didResume = true
                        cleanup?()
                        cont.resume(returning: v)
                    }
                }
                func resumeError(_ err: Error) {
                    if !didResume {
                        didResume = true
                        cleanup?()
                        cont.resume(throwing: err)
                    }
                }

                // Build a simple window containing the WKWebView and action buttons
                let win = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 980, height: 720),
                    styleMask: [.titled, .closable, .resizable],
                    backing: .buffered, defer: false)
                win.title = "Sign in to Steam — Scrape Subscriptions"

                guard let content = win.contentView else {
                    resumeError(SteamCMDError.downloadFailed("Unable to create login window"))
                    return
                }

                webView.frame = NSRect(x: 0, y: 40, width: content.bounds.width, height: content.bounds.height - 40)
                webView.autoresizingMask = [.width, .height]
                content.addSubview(webView)

                let bar = NSView(frame: NSRect(x: 0, y: 0, width: content.bounds.width, height: 40))
                bar.autoresizingMask = [.width, .minYMargin]
                content.addSubview(bar)

                let scrapeButton = NSButton(title: "Scrape", target: nil, action: nil)
                scrapeButton.bezelStyle = .rounded
                scrapeButton.frame = NSRect(x: content.bounds.width - 200, y: 5, width: 90, height: 30)
                scrapeButton.autoresizingMask = [.minXMargin]

                let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
                cancelButton.bezelStyle = .rounded
                cancelButton.frame = NSRect(x: content.bounds.width - 100, y: 5, width: 90, height: 30)
                cancelButton.autoresizingMask = [.minXMargin]

                bar.addSubview(scrapeButton)
                bar.addSubview(cancelButton)

                // Load a sensible starting URL so the user can sign in if needed
                let startURLString: String
                if let sid = steamProfileID {
                    startURLString = "https://steamcommunity.com/profiles/\(sid)/myworkshopfiles?appid=\(appID)&browsefilter=mysubscriptions"
                } else {
                    startURLString = String(format: basePatterns.first ?? "https://steamcommunity.com/workshop/myfiles/?appid=%@&p=%d&browsefilter=subscribed", appID, 1)
                }
                if let startURL = URL(string: startURLString) {
                    webView.load(URLRequest(url: startURL))
                }

                class ButtonHandler: NSObject {
                    let action: () -> Void
                    init(_ action: @escaping () -> Void) { self.action = action }
                    @objc func invoke(_ sender: Any?) { action() }
                }

                var strongRefs: [AnyObject] = []

                let scrapeHandler = ButtonHandler {
                    let jsToRun = "(function(){ try{ var r = " + extractScript + "; return JSON.stringify({ items: r.items, lastPage: r.lastPage, __error: null }); } catch(e) { return JSON.stringify({ items: [], lastPage: 1, __error: (e && (e.stack || e.toString())) }); } })();"
                    webView.evaluateJavaScript(jsToRun) { result, error in
                        if let err = error {
                            resumeError(err)
                            Task { @MainActor in win.close() }
                            return
                        }

                        var jsonStr: String? = nil
                        if let s = result as? String { jsonStr = s }
                        else if let obj = result {
                            if JSONSerialization.isValidJSONObject(obj) {
                                if let d = try? JSONSerialization.data(withJSONObject: obj, options: []), let s = String(data: d, encoding: .utf8) {
                                    jsonStr = s
                                }
                            }
                        }

                        guard let j = jsonStr, let data = j.data(using: .utf8) else {
                            resumeError(SteamCMDError.downloadFailed("Failed to stringify scraped DOM"))
                            Task { @MainActor in win.close() }
                            return
                        }

                        if let obj = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
                            if let errText = obj["__error"] as? String, !errText.isEmpty {
                                resumeError(SteamCMDError.downloadFailed("JavaScript error: \(errText)"))
                                Task { @MainActor in win.close() }
                                return
                            }
                            if let items = obj["items"] as? [[String: Any]] {
                                resumeSuccess(items.compactMap { $0["link"] as? String })
                                Task { @MainActor in win.close() }
                                return
                            } else if let arr = obj["items"] as? [Any], let itemsArr = arr as? [[String: Any]] {
                                resumeSuccess(itemsArr.compactMap { $0["link"] as? String })
                                Task { @MainActor in win.close() }
                                return
                            }
                        }

                        resumeError(SteamCMDError.downloadFailed("Unexpected scraped structure"))
                        Task { @MainActor in win.close() }
                    }
                }

                let cancelHandler = ButtonHandler {
                    resumeError(SteamCMDError.downloadFailed("User cancelled login"))
                    Task { @MainActor in win.close() }
                }

                strongRefs.append(scrapeHandler)
                strongRefs.append(cancelHandler)

                scrapeButton.target = scrapeHandler
                scrapeButton.action = #selector(ButtonHandler.invoke(_:))
                cancelButton.target = cancelHandler
                cancelButton.action = #selector(ButtonHandler.invoke(_:))

                class WinDelegate: NSObject, NSWindowDelegate {
                    let onClose: () -> Void
                    init(onClose: @escaping () -> Void) { self.onClose = onClose }
                    func windowWillClose(_ notification: Notification) { onClose() }
                }

                let winDelegate = WinDelegate {
                    resumeError(SteamCMDError.downloadFailed("Window closed"))
                }
                strongRefs.append(winDelegate)
                win.delegate = winDelegate

                // Retain handlers and delegate by associating them with the window
                objc_setAssociatedObject(win, &wkScrapeHandlersKey, strongRefs as NSArray, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                cleanup = {
                    objc_setAssociatedObject(win, &wkScrapeHandlersKey, nil, .OBJC_ASSOCIATION_ASSIGN)
                }

                win.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }

            // Convert extracted items into publishedfileids
            for link in linksFromUser {
                if let id = try? parseWorkshopURL(link) { foundIDs.append(id) }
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

        // Warn if inside app container; execution may be restricted in some setups
        if path.contains("/Library/Containers/") {
            // Not a hard error, but caller may show this info if subsequent exec fails
            print("[SteamCMDManager] steamcmd is inside an app container: \(path)")
        }
    }

    private func runSteamCMD(
        arguments: [String],
        redacting secrets: [String] = []
    ) async throws -> String {
        let result = try await SteamSubprocessRunner.shared.run(
            executable: steamCMDURL,
            currentDirectory: steamDirectoryURL,
            arguments: arguments,
            redacting: secrets
        ) { chunk in
            let progress = Self.friendlyProgress(from: chunk)
            guard let progress else { return }
            Task { @MainActor [weak self] in
                self?.downloadProgress = progress
            }
        }
        return result.output
    }

    nonisolated private static func friendlyProgress(from chunk: String) -> String? {
        let line = chunk.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { !$0.isEmpty }
        guard let line else { return nil }
        let lower = line.lowercased()
        if lower.contains("checking for available updates") { return "Checking for SteamCMD updates…" }
        if lower.contains("verifying installation") { return "Verifying Steam installation…" }
        if lower.contains("logging in") { return "Signing in to Steam…" }
        if lower.contains("waiting for confirmation") || lower.contains("steam guard") {
            return "Waiting for Steam Guard confirmation…"
        }
        if lower.contains("downloading") || lower.contains("progress:") || lower.contains("update state") {
            return "Downloading Workshop content…"
        }
        if lower.contains("success") || lower.contains("fully installed") { return "Steam operation complete" }
        if lower.contains("error") || lower.contains("failed") { return "Steam reported an error" }
        return line.count <= 120 ? line : String(line.prefix(117)) + "…"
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

        downloadProgress = "Validating SteamCMD…"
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
            throw SteamCMDError.downloadFailed("SteamCMD archive contains an unsafe path")
        }

        downloadProgress = "Installing SteamCMD…"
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

        let loginName = isLoggedIn ? username : "anonymous"
        let output = try await runSteamCMD(
            arguments: [
                "+force_install_dir", base.path,
                "+@sSteamCmdForcePlatformType", forcePlatform,
                "+login", loginName,
                "+app_update", appID, "validate",
                "+quit",
            ],
            redacting: isLoggedIn ? [username] : [])

        if output.range(
            of: #"Error! App '?\d+'? state is 0x"#, options: .regularExpression) != nil
        {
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
        let installDir = try await downloadApp(appID: appID)
        let roots = findAssetRoots(in: installDir)
        if roots.isEmpty {
            throw SteamCMDError.downloadFailed("No asset folders found in installed app")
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
