import AVKit
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Looks inside a scene package: its files, a preview of each, and export.
struct PackageInspectorView: View {
    @EnvironmentObject private var extractor: PackageExtractor
    @EnvironmentObject private var router: AppRouter
    @State private var selectedNode: FileNode?
    @State private var showsExport = false

    var body: some View {
        Group {
            if extractor.fileTree.isEmpty {
                if extractor.isExtracting {
                    ProgressView(extractor.extractionMessage, value: extractor.extractionProgress)
                        .frame(maxWidth: 320)
                } else {
                    ContentUnavailableView {
                        Label("Inspect a wallpaper package", systemImage: "shippingbox")
                    } description: {
                        Text("Open a scene.pkg file to look through its images, videos and shaders, and export the ones you want.")
                    } actions: {
                        Button("Open Package…", action: openPicker)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                    }
                }
            } else {
                HSplitView {
                    fileList.frame(minWidth: 220, idealWidth: 280, maxWidth: 420, maxHeight: .infinity)
                    detail.frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Package Inspector")
        .navigationSubtitle(extractor.currentPackageURL.map {
            "\($0.deletingLastPathComponent().lastPathComponent)/\($0.lastPathComponent)" } ?? "")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button(action: openPicker) { Label("Open Package", systemImage: "folder") }
                    .help("Open a package")
                Button(action: preview) { Label("Preview", systemImage: "play.rectangle") }
                    .help("Preview this wallpaper")
                    .keyboardShortcut("p")
                    .disabled(!extractor.canPlayLoadedWallpaper)
                Button(action: apply) { Label("Set as Wallpaper", systemImage: "display") }
                    .help("Set as wallpaper")
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(!extractor.canPlayLoadedWallpaper)
                Button { showsExport = true } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .help("Export files")
                .keyboardShortcut("e")
                .disabled(extractor.entriesCount == 0)
            }
        }
        .sheet(isPresented: $showsExport) {
            ExportOptionsSheet { destination, options in
                do {
                    try extractor.export(to: destination, options: options)
                    NSWorkspace.shared.open(destination)
                } catch {
                    router.present(error)
                }
            }
            .environmentObject(extractor)
        }
        .onChange(of: extractor.currentPackageURL) { selectedNode = nil }
        .onChange(of: router.packageToInspect, initial: true) { _, url in
            guard let url else { return }
            router.packageToInspect = nil
            open(url)
        }
    }

    private var fileList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(extractor.fileTree) { root in
                    FileTreeView(node: root, selectedPath: $selectedNode, depth: 0)
                }
            }
            .padding(8)
        }
    }

    @ViewBuilder private var detail: some View {
        VStack(spacing: 0) {
            if extractor.isExtracting {
                ProgressView(extractor.extractionMessage, value: extractor.extractionProgress).padding()
            }
            if let node = selectedNode {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(node.name).fontWeight(.semibold).lineLimit(1)
                        Text(node.isDirectory
                            ? "\(node.children.count) item\(node.children.count == 1 ? "" : "s")"
                            : "\(byteCount(node.size)) · \(node.path)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button("Copy Path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(node.path, forType: .string)
                    }
                    if !node.isDirectory {
                        Button("Show in Finder") {
                            do {
                                let url = try extractor.temporaryRawFileURL(for: node.path)
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            } catch { router.present(error) }
                        }
                    }
                }
                .controlSize(.small)
                .padding(12)
                Divider()
                if node.isDirectory {
                    Spacer()
                } else {
                    PackageFilePreview(path: node.path)
                        .environmentObject(extractor)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ContentUnavailableView("Choose a file", systemImage: "doc.text.magnifyingglass",
                    description: Text("Its contents appear here."))
            }
        }
    }

    private func openPicker() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType(filenameExtension: "pkg") ?? .data]
        panel.prompt = "Open"
        panel.directoryURL = SteamCMDManager.shared.workshopContentRoots
            .first { FileManager.default.fileExists(atPath: $0.path) }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            open(url)
        }
    }

    private func open(_ url: URL) {
        Task {
            do { try await extractor.extractPackage(from: url) } catch { router.present(error) }
        }
    }

    private func preview() {
        do { WallpaperPlayerWindow.open(project: try extractor.wallpaperProjectForCurrentPackage()) }
        catch { router.present(error) }
    }

    private func apply() {
        do {
            let project = try extractor.wallpaperProjectForCurrentPackage()
            WallpaperDesktopPlayer.shared.start(project: project)
            router.notify("“\(project.title)” is on your desktop", symbol: "display")
        } catch { router.present(error) }
    }
}

private struct ExportOptionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var extractor: PackageExtractor
    @State private var destinationURL: URL? = BookmarkStore.resolve(
        forKey: "exportDestinationBookmark")
    @AppStorage("exportIncludeImages") private var includeImages: Bool = true
    @AppStorage("exportIncludeVideos") private var includeVideos: Bool = true
    @AppStorage("exportIncludeOther") private var includeOther: Bool = true
    @AppStorage("exportFlattenFolders") private var flattenFolders: Bool = false
    @AppStorage("exportTrinityPreferred") private var trinityPreferred: Bool = false
    @AppStorage("exportMipmaps") private var exportMipmaps: Bool = false
    @AppStorage("exportNonPremultiplied") private var nonPremultipliedAlpha: Bool = false
    @AppStorage("exportLinearColorSpace") private var useLinearColorSpace: Bool = false
    let onExport: (URL, PackageExtractor.ExportOptions) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("Export to") {
                        HStack {
                            Text(destinationURL?.lastPathComponent ?? "No folder chosen")
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(destinationURL?.path ?? "")
                            Button("Choose…") { pickFolder() }
                        }
                    }
                } header: {
                    Text("Export \(extractor.entriesCount) files")
                }
                Section("Include") {
                    Toggle("Images, with textures converted to PNG", isOn: $includeImages)
                    Toggle("Videos", isOn: $includeVideos)
                    Toggle("Other files", isOn: $includeOther)
                }
                Section("Folders") {
                    Toggle("Put everything in one folder", isOn: $flattenFolders)
                    Toggle(isOn: $trinityPreferred) {
                        Text("Trinity’s preferred layout")
                        Text("Groups main images, effects, masks and models into top-level folders.")
                    }
                }
                Section("Images") {
                    Toggle("Every mipmap level", isOn: $exportMipmaps)
                    Toggle("Non-premultiplied alpha", isOn: $nonPremultipliedAlpha)
                    Toggle("Linear sRGB colors", isOn: $useLinearColorSpace)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button("Reset", action: reset)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Export", action: export)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(destinationURL == nil || (!includeImages && !includeVideos && !includeOther))
            }
            .padding(14)
        }
        .frame(width: 480, height: 560)
    }

    private func reset() {
        destinationURL = nil
        BookmarkStore.remove(forKey: "exportDestinationBookmark")
        includeImages = true
        includeVideos = true
        includeOther = true
        flattenFolders = false
        trinityPreferred = false
        exportMipmaps = false
        nonPremultipliedAlpha = false
        useLinearColorSpace = false
    }

    private func export() {
        guard let destinationURL else { return }
        onExport(destinationURL, PackageExtractor.ExportOptions(
            includeImages: includeImages,
            includeVideos: includeVideos,
            includeOther: includeOther,
            flattenFolders: flattenFolders,
            trinityPreferred: trinityPreferred,
            exportMipmaps: exportMipmaps,
            nonPremultipliedAlpha: nonPremultipliedAlpha,
            useLinearColorSpace: useLinearColorSpace))
        dismiss()
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.begin { response in
            if response == .OK { destinationURL = panel.url }
            if let url = destinationURL {
                BookmarkStore.save(url: url, forKey: "exportDestinationBookmark")
            }
        }
    }
}

private struct FileTreeView: View {
    let node: FileNode
    @Binding var selectedPath: FileNode?
    let depth: Int
    @State private var isExpanded: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FileRow(node: node, selectedPath: $selectedPath, depth: depth, isExpanded: $isExpanded)
                .onTapGesture {
                    if node.isDirectory {
                        isExpanded.toggle()
                    }
                    selectedPath = node
                }

            if isExpanded && !node.children.isEmpty {
                ForEach(node.children) { child in
                    FileTreeView(node: child, selectedPath: $selectedPath, depth: depth + 1)
                }
            }
        }
    }
}

private struct FileRow: View {
    let node: FileNode
    @Binding var selectedPath: FileNode?
    let depth: Int
    @Binding var isExpanded: Bool
    @EnvironmentObject private var extractor: PackageExtractor

    var body: some View {
        HStack(spacing: 8) {
            if node.isDirectory {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
                    .frame(width: 12)
            } else {
                Spacer()
                    .frame(width: 12)
            }

            Image(systemName: node.isDirectory ? "folder.fill" : "doc")
                .foregroundStyle(node.isDirectory ? Color.brandAccent : Color.secondary)
            Text(node.name)
            Spacer()
            if !node.isDirectory {
                Text(byteCount(node.size))
                    .foregroundColor(.secondary)
                    .font(.caption)
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .padding(.leading, CGFloat(depth * 16))
        .background((selectedPath?.id == node.id) ? Color.brandPrimary.opacity(0.16) : Color.clear)
        .cornerRadius(6)
        .onDrag {
            guard !node.isDirectory else { return NSItemProvider() }
            if let url = try? extractor.temporaryRawFileURL(for: node.path) {
                if let provider = NSItemProvider(contentsOf: url) { return provider }
                return NSItemProvider(object: url as NSURL)
            }
            return NSItemProvider()
        }
    }
}

// Basic JSON syntax highlighter returning an AttributedString.
private func highlightJSON(_ json: String) throws -> AttributedString {
    let ns = json as NSString
    let fullRange = NSRange(location: 0, length: ns.length)

    let base = NSMutableAttributedString(string: json)
    let baseFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    base.addAttribute(.font, value: baseFont, range: fullRange)
    base.addAttribute(.foregroundColor, value: NSColor.textColor, range: fullRange)

    // Patterns: strings, numbers, booleans/null, punctuation
    let patterns: [(String, NSColor)] = [
        ("\\\"(\\\\\\.|[^\\\\\\\"])*\\\"(?=\\s*:)", NSColor.systemBlue),  // keys
        ("\\\"(\\\\\\.|[^\\\\\\\"])*\\\"", NSColor.systemRed),  // strings
        ("\\b(true|false|null)\\b", NSColor.systemPurple),
        ("-?\\b\\d+(?:\\.\\d+)?(?:[eE][+-]?\\d+)?\\b", NSColor.systemOrange),
        ("[\\{\\}\\[\\],:]", NSColor.secondaryLabelColor),
    ]

    for (pat, color) in patterns {
        let regex = try NSRegularExpression(pattern: pat, options: [])
        regex.enumerateMatches(in: json, options: [], range: fullRange) { match, _, _ in
            guard let r = match?.range else { return }
            base.addAttribute(.foregroundColor, value: color, range: r)
        }
    }

    return AttributedString(base)
}

private struct PackageFilePreview: View {
    let path: String
    @EnvironmentObject private var extractor: PackageExtractor
    @State private var previewContent: PackageExtractor.PreviewContent = .unsupported

    var body: some View {
        Group {
            switch previewContent {
            case .image(let image):
                ScrollView {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .padding()
                }
            case .video(let url):
                VideoPreview(url: url)
                    .padding()
            case .text(let text):
                ScrollView {
                    if let attr = try? highlightJSON(text) {
                        Text(attr)
                            .textSelection(.enabled)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .padding()
                    } else {
                        Text(text)
                            .textSelection(.enabled)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .padding()
                    }
                }
            case .unsupported:
                Text("No preview available")
                    .foregroundColor(.secondary)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .task(id: path) {
            previewContent = extractor.previewContent(for: path)
        }
    }
}

private struct VideoPreview: View {
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VideoPlayer(player: player)
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.9))
                .clipShape(RoundedRectangle(cornerRadius: 10))

            Text(url.lastPathComponent)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: url) {
            let newPlayer = AVPlayer(url: url)
            newPlayer.pause()
            player = newPlayer
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}

private func byteCount(_ bytes: Int) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter.string(fromByteCount: Int64(bytes))
}
