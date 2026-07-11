import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct WallpaperLibraryView: View {
    @EnvironmentObject private var library: WallpaperLibraryModel
    @State private var search = ""
    @State private var kindFilter: WallpaperProjectKind?
    @State private var showingImporter = false
    @State private var actionError: String?
    @State private var showingError = false

    private var filteredWallpapers: [WallpaperRecord] {
        library.wallpapers.filter { record in
            let matchesSearch = search.isEmpty
                || record.title.localizedCaseInsensitiveContains(search)
                || (record.author?.localizedCaseInsensitiveContains(search) ?? false)
            let matchesKind = kindFilter == nil || record.kind == kindFilter
            return matchesSearch && matchesKind
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.folder, .data],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else {
                if case .failure(let error) = result { present(error) }
                return
            }
            Task {
                do {
                    try await library.importWallpaper(
                        at: url,
                        source: url.pathExtension.lowercased() == "pkg" ? .package : .localProject)
                } catch {
                    present(error)
                }
            }
        }
        .alert("Wallpaper Error", isPresented: $showingError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "Unknown error")
        }
    }

    private var header: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Your Wallpapers")
                        .font(.largeTitle.bold())
                    Text("Preview, personalize, and set wallpapers on each display.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if library.isLoading { ProgressView().controlSize(.small) }
                Button {
                    library.load()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                Button {
                    showingImporter = true
                } label: {
                    Label("Import", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }

            HStack(spacing: 10) {
                TextField("Search wallpapers", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 360)
                Picker("Type", selection: $kindFilter) {
                    Text("All Types").tag(WallpaperProjectKind?.none)
                    Text("Scene").tag(WallpaperProjectKind?.some(.scene))
                    Text("Video").tag(WallpaperProjectKind?.some(.video))
                    Text("Web").tag(WallpaperProjectKind?.some(.web))
                    Text("Image").tag(WallpaperProjectKind?.some(.image))
                }
                .frame(width: 150)
                Spacer()
                Text("\(filteredWallpapers.count) wallpaper\(filteredWallpapers.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
    }

    @ViewBuilder
    private var content: some View {
        if let error = library.errorMessage, library.wallpapers.isEmpty {
            ContentUnavailableView(
                "Library Unavailable",
                systemImage: "exclamationmark.triangle",
                description: Text(error))
        } else if filteredWallpapers.isEmpty {
            ContentUnavailableView {
                Label(search.isEmpty ? "Build Your Library" : "No Results", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text(search.isEmpty
                    ? "Import a project or open Discover to sync your Steam Workshop wallpapers."
                    : "Try another title, author, or wallpaper type.")
            } actions: {
                if search.isEmpty {
                    Button("Import Wallpaper") { showingImporter = true }
                        .buttonStyle(.borderedProminent)
                }
            }
        } else {
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 250, maximum: 360), spacing: 18)],
                    spacing: 18
                ) {
                    ForEach(filteredWallpapers) { record in
                        WallpaperLibraryCard(record: record) { error in
                            present(error)
                        }
                    }
                }
                .padding(20)
            }
        }
    }

    private func present(_ error: Error) {
        actionError = error.localizedDescription
        showingError = true
    }
}

private struct WallpaperLibraryCard: View {
    let record: WallpaperRecord
    let onError: (Error) -> Void
    @EnvironmentObject private var library: WallpaperLibraryModel
    @State private var showingPreview = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .topTrailing) {
                WallpaperThumbnailView(url: record.previewURL)
                    .frame(height: 155)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                HStack(spacing: 6) {
                    compatibilityBadge
                    Button {
                        library.setFavorite(record, value: !record.isFavorite)
                    } label: {
                        Image(systemName: record.isFavorite ? "heart.fill" : "heart")
                            .symbolRenderingMode(.hierarchical)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(record.isFavorite ? "Remove from Favorites" : "Add to Favorites")
                }
                .padding(8)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(record.title)
                    .font(.headline)
                    .lineLimit(1)
                Text([record.author, record.kind.displayName].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack {
                Button("Preview") { showingPreview = true }
                Spacer()
                Button("Set Wallpaper") { setWallpaper() }
                    .buttonStyle(.borderedProminent)
                    .disabled(record.compatibility == .failed)
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.separator.opacity(0.45), lineWidth: 1)
        }
        .contextMenu {
            Button(record.isFavorite ? "Remove from Favorites" : "Add to Favorites") {
                library.setFavorite(record, value: !record.isFavorite)
            }
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([record.rootURL])
            }
        }
        .sheet(isPresented: $showingPreview) {
            if let project = try? record.loadProject() {
                WallpaperProjectPlayerView(project: project)
                    .frame(minWidth: 800, minHeight: 520)
            } else {
                ContentUnavailableView(
                    "Preview Unavailable", systemImage: "exclamationmark.triangle",
                    description: Text("The project could not be loaded."))
                    .frame(width: 520, height: 320)
            }
        }
    }

    private var compatibilityBadge: some View {
        Text(record.compatibility.title)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(compatibilityColor.opacity(0.88), in: Capsule())
            .foregroundStyle(.white)
            .help(record.compatibilityMessage ?? record.compatibility.title)
    }

    private var compatibilityColor: Color {
        switch record.compatibility {
        case .ready: return .green
        case .degraded: return .orange
        case .failed: return .red
        }
    }

    private func setWallpaper() {
        do {
            let project = try record.loadProject()
            WallpaperDesktopPlayer.shared.start(project: project)
            library.markPlayed(record)
        } catch {
            onError(error)
        }
    }
}

private struct WallpaperThumbnailView: View {
    let url: URL?
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [.brandPrimary.opacity(0.35), .brandAccent.opacity(0.24), .black.opacity(0.35)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing)
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.system(size: 38))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .clipped()
        .task(id: url) {
            guard let url else { return }
            image = await WallpaperThumbnailLoader.shared.thumbnail(for: url)
        }
    }
}

private actor WallpaperThumbnailLoader {
    static let shared = WallpaperThumbnailLoader()
    private let cache = NSCache<NSURL, NSImage>()

    func thumbnail(for url: URL) -> NSImage? {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let cgImage = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 720,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: false,
                ] as CFDictionary)
        else { return nil }
        let image = NSImage(cgImage: cgImage, size: .zero)
        cache.setObject(image, forKey: url as NSURL, cost: cgImage.bytesPerRow * cgImage.height)
        cache.totalCostLimit = 96 * 1_024 * 1_024
        return image
    }
}
