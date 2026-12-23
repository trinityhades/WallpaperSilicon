import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The main window: sidebar, the chosen tab, and what Steam and the desktop are doing.
struct ContentView: View {
    @EnvironmentObject private var extractor: PackageExtractor
    @ObservedObject private var steam = SteamCMDManager.shared
    @ObservedObject private var library = WallpaperLibraryModel.shared
    @ObservedObject private var router = AppRouter.shared
    @AppStorage("WallpaperSilicon.onboardingCompleted") private var onboardingCompleted = false
    @State private var isDropTarget = false

    var body: some View {
        NavigationSplitView {
            AppSidebar().navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)
        } detail: {
            VStack(spacing: 0) {
                tabContent.frame(maxWidth: .infinity, maxHeight: .infinity)
                if let activity = steam.activity, router.sheet == nil {
                    SteamActivityView(activity: activity) {
                        Task { await steam.cancelCurrentOperation() }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.bar)
                    .overlay(alignment: .top) { Divider() }
                }
                NowPlayingBar()
            }
            .overlay(alignment: .bottom) { notice }
        }
        .environmentObject(library)
        .environmentObject(router)
        .animation(.snappy(duration: 0.2), value: steam.activity == nil)
        .overlay { commandPalette }
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.brandPrimary, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .background(Color.brandPrimary.opacity(0.08))
                    .overlay { Label("Drop to add to your library", systemImage: "plus").font(.title2.bold()) }
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            importWallpapers(files)
            return !files.isEmpty
        } isTargeted: { isDropTarget = $0 }
        .sheet(item: $router.sheet) { sheet in
            sheetContent(sheet)
                .environmentObject(library)
                .environmentObject(router)
                .tint(.brandPrimary)
        }
        .fileImporter(
            isPresented: $router.showsImporter, allowedContentTypes: [.folder, .data],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls): importWallpapers(urls)
            case .failure(let error): router.present(error)
            }
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { router.errorMessage != nil }, set: { if !$0 { router.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(router.errorMessage ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: .workshopItemsChanged)) { _ in
            library.load(roots: steam.workshopContentRoots)
        }
        .onChange(of: router.packageToInspect) { _, url in
            if url != nil { router.show(.advanced) }
        }
        .onOpenURL { importWallpapers([$0]) }
        .task {
            library.load(roots: steam.workshopContentRoots)
            if !onboardingCompleted { router.sheet = .onboarding }
        }
    }

    @ViewBuilder private var tabContent: some View {
        switch router.tab {
        case .library: WallpaperLibraryView()
        case .discover: DiscoverView()
        case .playlists: WallpaperPlaylistsView()
        case .advanced: PackageInspectorView()
        }
    }

    @ViewBuilder private func sheetContent(_ sheet: AppSheet) -> some View {
        switch sheet {
        case .onboarding:
            WallpaperOnboardingView { syncsSubscriptions in
                onboardingCompleted = true
                router.sheet = nil
                guard syncsSubscriptions else { return }
                Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    router.syncSubscriptions()
                }
            }
        case .connectSteam(let reason): SteamConnectSheet(reason: reason)
        case .steamWebSignIn(let syncs): SteamWebSignInSheet(syncs: syncs)
        case .addByLink: AddByLinkSheet()
        case .displaySettings: DisplaySettingsView(style: .sheet) { router.sheet = nil }
        case .about: AboutView()
        }
    }

    @ViewBuilder private var commandPalette: some View {
        if router.showsCommandPalette {
            ZStack(alignment: .top) {
                Color.black.opacity(0.2)
                    .ignoresSafeArea()
                    .onTapGesture { router.showsCommandPalette = false }
                    .accessibilityHidden(true)
                CommandPalette()
                    .environmentObject(library)
                    .environmentObject(router)
                    .padding(.top, 80)
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder private var notice: some View {
        if let notice = router.notice {
            Label(notice.message, systemImage: notice.symbol)
                .lineLimit(2)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(.separator) }
                .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                .padding(.bottom, 72)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .id(notice.id)
        }
    }

    private func importWallpapers(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        router.show(.library)
        Task {
            var added = 0
            for url in urls {
                do {
                    try await library.importWallpaper(at: url,
                        source: url.pathExtension.lowercased() == "pkg" ? .package : .localProject)
                    added += 1
                } catch {
                    router.present(error)
                }
            }
            if added > 0 { router.notify("Added \(added) wallpaper\(added == 1 ? "" : "s") to your library") }
        }
    }
}

private struct AppSidebar: View {
    @EnvironmentObject private var router: AppRouter
    @ObservedObject private var steam = SteamCMDManager.shared
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        List(selection: Binding(get: { router.tab }, set: { if let tab = $0 { router.show(tab) } })) {
            Label("Library", systemImage: "photo.on.rectangle").tag(AppTab.library)
            Label("Discover", systemImage: "globe").tag(AppTab.discover)
            Label("Playlists", systemImage: "rectangle.stack").tag(AppTab.playlists)
            Section("Tools") {
                Label("Package Inspector", systemImage: "shippingbox").tag(AppTab.advanced)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) { account }
    }

    @ViewBuilder private var account: some View {
        Group {
            if steam.isLoggedIn {
                Menu {
                    Button("Sync Subscriptions") { router.syncSubscriptions() }.disabled(steam.isDownloading)
                    Button("Steam Settings…") {
                        UserDefaults.standard.set(SettingsTab.steam.rawValue, forKey: SettingsTab.defaultsKey)
                        openSettings()
                    }
                    Divider()
                    Button("Sign Out") { Task { await steam.signOut() } }
                } label: {
                    accountLabel(title: steam.username, detail: "Connected to Steam") {
                        AccountBadge(name: steam.username)
                    }
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
            } else {
                Button { router.sheet = .connectSteam(reason: nil) } label: {
                    accountLabel(title: "Connect Steam", detail: "To download wallpapers") {
                        Image(systemName: "person.crop.circle.badge.plus")
                            .font(.title2)
                            .foregroundStyle(Color.brandPrimary)
                            .frame(width: 28, height: 28)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func accountLabel(
        title: String, detail: String, @ViewBuilder icon: () -> some View
    ) -> some View {
        HStack(spacing: 10) {
            icon()
            VStack(alignment: .leading, spacing: 0) {
                Text(title).fontWeight(.medium).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}
