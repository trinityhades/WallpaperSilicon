import AppKit
import Combine
import SwiftUI
import WebKit

/// The Workshop browser. It outlives the view, so switching tabs keeps the page.
@MainActor
final class WorkshopBrowser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = WorkshopBrowser()

    let home = URL(string: "https://steamcommunity.com/app/\(SteamCMDManager.shared.workshopAppID)/workshop/")!
    @Published private(set) var url: URL?
    @Published private(set) var pageTitle = ""
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var isLoading = false
    @Published private(set) var progress = 0.0
    @Published private(set) var failure: String?
    /// Whether Steam's website knows who is browsing. Assumed until checked, to avoid a flash.
    @Published private(set) var isSignedIn = true

    private(set) lazy var webView: WKWebView = makeWebView()
    private var observations: Set<AnyCancellable> = []

    /// The Workshop item on screen, if the page shows one.
    var itemID: String? { SteamCMDManager.workshopItemID(at: url) }

    var itemTitle: String? {
        guard itemID != nil else { return nil }
        let name = pageTitle.replacingOccurrences(of: "Steam Workshop::", with: "")
            .trimmingCharacters(in: .whitespaces)
        return name.isEmpty || name.hasPrefix("http") ? nil : name
    }

    func refreshSession() async { isSignedIn = await SteamWebSession.isSignedIn() }

    /// Pages opened before signing in still show the signed-out version.
    func signedIn() {
        isSignedIn = true
        if webView.url != nil { reload() }
    }

    func start() {
        if webView.url == nil { goHome() }
    }

    func goHome() {
        failure = nil
        webView.load(URLRequest(url: home))
    }

    func reload() {
        failure = nil
        if webView.url == nil { goHome() } else { webView.reload() }
    }

    private func makeWebView() -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.publisher(for: \.url).sink { [weak self] in self?.url = $0 }.store(in: &observations)
        webView.publisher(for: \.title).sink { [weak self] in self?.pageTitle = $0 ?? "" }
            .store(in: &observations)
        webView.publisher(for: \.canGoBack).sink { [weak self] in self?.canGoBack = $0 }
            .store(in: &observations)
        webView.publisher(for: \.canGoForward).sink { [weak self] in self?.canGoForward = $0 }
            .store(in: &observations)
        webView.publisher(for: \.isLoading).sink { [weak self] in self?.isLoading = $0 }
            .store(in: &observations)
        webView.publisher(for: \.estimatedProgress).sink { [weak self] in self?.progress = $0 }
            .store(in: &observations)
        return webView
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { failure = nil }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { await refreshSession() }
    }

    func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
    ) {
        if (error as NSError).code != NSURLErrorCancelled { failure = error.localizedDescription }
    }

    // Links that ask for a new window open here instead of doing nothing.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
        return nil
    }
}

struct DiscoverView: View {
    @StateObject private var browser = WorkshopBrowser.shared
    @ObservedObject private var steam = SteamCMDManager.shared
    @EnvironmentObject private var library: WallpaperLibraryModel
    @EnvironmentObject private var router: AppRouter

    private var libraryRecord: WallpaperRecord? {
        browser.itemID.flatMap { id in library.wallpapers.first { $0.workshopID == id } }
    }

    var body: some View {
        VStack(spacing: 0) {
            itemBar
            Divider()
            ZStack(alignment: .top) {
                if let failure = browser.failure {
                    ContentUnavailableView {
                        Label("The Workshop didn’t load", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button("Try Again") { browser.reload() }
                    }
                } else {
                    HostedWebView(webView: browser.webView)
                }
                if browser.isLoading {
                    ProgressView(value: browser.progress)
                        .progressViewStyle(.linear)
                        .frame(height: 2)
                        .accessibilityLabel("Loading page")
                }
            }
        }
        .navigationTitle("Discover")
        .onAppear { browser.start() }
        .task { await browser.refreshSession() }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { browser.webView.goBack() } label: { Label("Back", systemImage: "chevron.left") }
                    .disabled(!browser.canGoBack)
                Button { browser.webView.goForward() } label: { Label("Forward", systemImage: "chevron.right") }
                    .disabled(!browser.canGoForward)
            }
            if !browser.isSignedIn {
                ToolbarItem(placement: .primaryAction) {
                    Button("Sign In") { router.sheet = .steamWebSignIn(syncs: false) }
                        .help("Sign in to Steam’s website to subscribe and see your subscriptions")
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { browser.goHome() } label: { Label("Workshop Home", systemImage: "house") }
                    .help("Go to the Wallpaper Engine Workshop")
                Button { browser.reload() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                    .help("Reload this page")
                Button { router.sheet = .addByLink } label: { Label("Add from Link", systemImage: "link") }
                    .help("Download a wallpaper from its Workshop link")
            }
        }
    }

    private var itemBar: some View {
        HStack(spacing: 12) {
            if let id = browser.itemID {
                VStack(alignment: .leading, spacing: 1) {
                    Text(browser.itemTitle ?? "Workshop item").fontWeight(.semibold).lineLimit(1)
                    Text(libraryRecord == nil ? "Not in your library" : "In your library")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    if let url = browser.url { NSWorkspace.shared.open(url) }
                } label: { Image(systemName: "safari") }
                    .help("Open in your browser")
                    .accessibilityLabel("Open in your browser")
                if let record = libraryRecord {
                    Button("Show in Library") { router.reveal(wallpaperID: record.id) }
                    Button("Set as Wallpaper") { router.apply(record) }.buttonStyle(.borderedProminent)
                } else {
                    Button {
                        router.downloadWorkshopItem(id: id, title: browser.itemTitle)
                    } label: {
                        Label("Download", systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(steam.isDownloading)
                }
            } else {
                Image(systemName: "hand.tap").foregroundStyle(.secondary).accessibilityHidden(true)
                Text("Open a wallpaper’s page to download it.").foregroundStyle(.secondary)
                Spacer()
                Button("Sync Subscriptions") { router.syncSubscriptions() }
                    .help("Download every wallpaper you’re subscribed to")
                    .disabled(steam.isDownloading)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
        .background(.bar)
    }
}

private struct HostedWebView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

/// Steam's website sign-in, which is separate from SteamCMD and unlocks the subscription list.
struct SteamWebSignInSheet: View {
    let syncs: Bool
    @State private var webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
    @State private var host = "steamcommunity.com"
    @State private var hasLoaded = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "list.bullet.rectangle.portrait")
                    .font(.title)
                    .foregroundStyle(Color.brandPrimary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(syncs ? "Sign in to see your subscriptions" : "Sign in to Discover").font(.headline)
                    Text(syncs
                        ? "Steam’s website has its own sign-in. Use your password or scan the code with the Steam Mobile app. Syncing starts by itself afterwards."
                        : "Steam’s website has its own sign-in, separate from the one for downloads. With it you can subscribe in Discover and sync your subscriptions. Scanning the code with the Steam Mobile app is quickest.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            .padding(16)
            Divider()
            HostedWebView(webView: webView)
                .overlay {
                    if !hasLoaded {
                        ProgressView("Loading Steam…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(nsColor: .windowBackgroundColor))
                    }
                }
            Divider()
            HStack {
                Label(host, systemImage: "lock.fill").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(syncs ? "Cancel" : "Not Now") { AppRouter.shared.cancelSignIn() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 860, height: 680)
        .task {
            webView.load(URLRequest(url: SteamWebSession.signInURL))
            // Steam may take a few redirects to set its cookie, so watch for it.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                host = webView.url?.host ?? host
                if !webView.isLoading { hasLoaded = true }
                let isOnSignInPage = webView.url?.path.lowercased().hasPrefix("/login") ?? true
                if !isOnSignInPage, await SteamWebSession.isSignedIn() {
                    WorkshopBrowser.shared.signedIn()
                    AppRouter.shared.finishSignIn()
                    return
                }
            }
        }
    }
}

/// Downloads one item from a pasted Workshop address.
struct AddByLinkSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var error: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add from Workshop link").font(.title3.bold())
            Text("Paste the address of a wallpaper’s Workshop page, or its ID number.")
                .foregroundStyle(.secondary)
            TextField("Workshop link", text: $link,
                prompt: Text(verbatim: "https://steamcommunity.com/sharedfiles/filedetails/?id=…"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .controlSize(.large)
                .focused($isFocused)
                .onSubmit(download)
                .onChange(of: link) { error = nil }
            if let error { InlineMessage(error) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Download", action: download)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { isFocused = true }
    }

    private func download() {
        do {
            let id = try SteamCMDManager.shared.parseWorkshopURL(link)
            dismiss()
            Task {
                try? await Task.sleep(for: .milliseconds(400))
                AppRouter.shared.downloadWorkshopItem(id: id)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
