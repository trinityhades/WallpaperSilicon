import SwiftUI

/// ⌘K: run a command or put a wallpaper on the desktop by typing part of its name.
struct CommandPalette: View {
    struct Item: Identifiable {
        let id: String
        let title: String
        let symbol: String
        var detail = ""
        let action: @MainActor () -> Void
    }

    @EnvironmentObject private var library: WallpaperLibraryModel
    @EnvironmentObject private var router: AppRouter
    @Environment(\.openSettings) private var openSettings
    @State private var query = ""
    @State private var highlighted = 0
    @FocusState private var isFocused: Bool

    private var commands: [Item] {
        [
            Item(id: "library", title: "Go to Library", symbol: "photo.on.rectangle") { router.show(.library) },
            Item(id: "discover", title: "Go to Discover", symbol: "globe") { router.show(.discover) },
            Item(id: "playlists", title: "Go to Playlists", symbol: "rectangle.stack") { router.show(.playlists) },
            Item(id: "inspector", title: "Go to Package Inspector", symbol: "shippingbox") { router.show(.advanced) },
            Item(id: "sync", title: "Sync Steam Subscriptions", symbol: "arrow.triangle.2.circlepath") {
                router.syncSubscriptions()
            },
            Item(id: "link", title: "Add from Workshop Link…", symbol: "link") { router.sheet = .addByLink },
            Item(id: "import", title: "Import Wallpaper…", symbol: "folder", detail: "⌘O") {
                router.importWallpaper()
            },
            Item(id: "display", title: "Display & Playback…", symbol: "slider.horizontal.3") {
                router.sheet = .displaySettings
            },
            Item(id: "settings", title: "Settings…", symbol: "gearshape", detail: "⌘,") { openSettings() },
        ]
    }

    private var results: [Item] {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return commands }
        let wallpapers = library.wallpapers
            .filter { $0.title.localizedCaseInsensitiveContains(text) }
            .prefix(8)
            .map { record in
                Item(id: record.id, title: record.title, symbol: record.kind.systemImage,
                    detail: "Set as Wallpaper") { router.apply(record) }
            }
        return commands.filter { $0.title.localizedCaseInsensitiveContains(text) } + wallpapers
    }

    var body: some View {
        let results = results
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search commands and wallpapers", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($isFocused)
                    .onSubmit { run(results) }
                    .onKeyPress(.downArrow) { move(1, in: results) }
                    .onKeyPress(.upArrow) { move(-1, in: results) }
                    .onExitCommand { router.showsCommandPalette = false }
            }
            .padding(14)
            Divider()
            if results.isEmpty {
                Text("Nothing matches “\(query)”.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                                row(item, isHighlighted: index == highlighted)
                                    .id(index)
                                    .onHover { if $0 { highlighted = index } }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 340)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: highlighted) { proxy.scrollTo(highlighted) }
                }
            }
        }
        .frame(width: 560)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.separator) }
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
        .onAppear { isFocused = true }
        .onChange(of: query) { highlighted = 0 }
    }

    private func row(_ item: Item, isHighlighted: Bool) -> some View {
        Button { run([item]) } label: {
            HStack(spacing: 10) {
                Image(systemName: item.symbol).frame(width: 20)
                Text(item.title).lineLimit(1)
                Spacer()
                Text(item.detail).font(.caption).opacity(0.7)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .foregroundStyle(isHighlighted ? Color.white : Color.primary)
            .background(isHighlighted ? Color.brandPrimary : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func move(_ offset: Int, in results: [Item]) -> KeyPress.Result {
        guard !results.isEmpty else { return .ignored }
        highlighted = min(max(0, highlighted + offset), results.count - 1)
        return .handled
    }

    private func run(_ results: [Item]) {
        let index = results.count == 1 ? 0 : highlighted
        guard results.indices.contains(index) else { return }
        router.showsCommandPalette = false
        results[index].action()
    }
}
