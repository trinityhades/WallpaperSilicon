import AppKit
import Combine
import CoreGraphics
import SwiftUI

private struct Saved: Codable {
    let rootPath: String
    let packagePath: String?
    let projectFile: String?
    var cachedFolderPath: String?
    var wasActive: Bool

    private enum CodingKeys: String, CodingKey {
        case rootPath
        case packagePath
        case projectFile
        case cachedFolderPath
        case wasActive
    }

    init(
        rootPath: String,
        packagePath: String?,
        projectFile: String?,
        cachedFolderPath: String?,
        wasActive: Bool
    ) {
        self.rootPath = rootPath
        self.packagePath = packagePath
        self.projectFile = projectFile
        self.cachedFolderPath = cachedFolderPath
        self.wasActive = wasActive
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        rootPath = try container.decode(String.self, forKey: .rootPath)
        packagePath = try container.decodeIfPresent(String.self, forKey: .packagePath)
        projectFile = try container.decodeIfPresent(String.self, forKey: .projectFile)
        cachedFolderPath = try container.decodeIfPresent(String.self, forKey: .cachedFolderPath)
        wasActive = try container.decodeIfPresent(Bool.self, forKey: .wasActive) ?? true
    }
}

@MainActor
final class WallpaperDesktopPlayer: ObservableObject {
    static let shared = WallpaperDesktopPlayer()

    private static let lastProjectDefaultsKey = "WallpaperSilicon.lastDesktopProject"
    private static let lastProjectCacheFolder = "Wallpaper Silicon/Compiled/LastWallpaper"

    @Published private(set) var isActive = false
    @Published private(set) var activeProject: WallpaperProject?
    let sceneScriptRuntime = SceneScriptRuntime()

    private var controllers: [NSWindowController] = []
    private var observers: [NSObjectProtocol] = []
    /// The displays the current windows were made for.
    private var builtLayout: [String: CGRect] = [:]

    private init() {
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.rebuildIfDisplaysChanged()
                }
            }
        )
        // Switching desktops needs nothing: the windows join every space, and rebuilding them
        // would restart the scene and its sound.
    }

    func start(project: WallpaperProject) {
        start(project: project, restoreState: nil)
    }

    private func start(project: WallpaperProject, restoreState: Saved?) {
        // Scene shaders consume both live pointer position and button state.
        // Restore the pre-Metal renderer behavior for cursor ripple and other
        // click/drag-driven effects on desktop wallpaper windows.
        SceneMouseTracker.shared.start(requireClickInteraction: true)
        activeProject = project
        closeAllWindows()

        // Build per-screen project assignments. If the user has assigned a specific
        // project path to a display, attempt to load it; otherwise fall back to
        // the provided `project` for that screen.
        var assignments: [(screen: NSScreen, project: WallpaperProject)] = []
        for screen in NSScreen.screens {
            let screenID = WallpaperDisplayAssignments.shared.id(for: screen)
            if let path = WallpaperDisplayAssignments.shared.projectPath(for: screen) {
                let url = URL(fileURLWithPath: path)
                do {
                    let assignedProject = try loadProjectPreferringPersistentCache(at: url)
                    assignments.append((screen: screen, project: assignedProject))
                    print("[WallpaperDesktopPlayer] Loaded assigned project for screen id=\(screenID): \(path) -> projectID=\(assignedProject.id)")
                    continue
                } catch {
                    // Fall through to use the default project on error
                    print("[WallpaperDesktopPlayer] Failed to load assigned project for screen id=\(screenID): \(error)")
                }
            }
            assignments.append((screen: screen, project: project))
            print("[WallpaperDesktopPlayer] No assignment for screen id=\(screenID); using default project id=\(project.id)")
        }

        // Ensure audio is only played once for identical projects shown on
        // multiple displays: mute subsequent instances of the same project.
        var seenProjectIDs = Set<String>()
        for (screen, assignedProject) in assignments {
            let shouldMute = seenProjectIDs.contains(assignedProject.id)
            if !seenProjectIDs.contains(assignedProject.id) {
                seenProjectIDs.insert(assignedProject.id)
            }

            let screenID = WallpaperDisplayAssignments.shared.id(for: screen)
            print("[WallpaperDesktopPlayer] Creating window for screen id=\(screenID) projectID=\(assignedProject.id) muted=\(shouldMute)")

            let contentView = WallpaperProjectPlayerView(
                project: assignedProject,
                showChrome: false,
                isSilentCopy: shouldMute,
                scriptRuntime: sceneScriptRuntime,
                displayID: WallpaperDisplayAssignments.shared.id(for: screen)
            )
            let hostingView = NSHostingView(rootView: contentView)
            let window = NSWindow(
                contentRect: screen.frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false,
                screen: screen
            )
            window.contentView = hostingView
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            window.ignoresMouseEvents = true
            window.acceptsMouseMovedEvents = true
            window.isMovable = false
            window.isMovableByWindowBackground = false
            window.hidesOnDeactivate = false
            window.hasShadow = false
            window.backgroundColor = .black
            window.isOpaque = true
            let desktopIconLevel = CGWindowLevelForKey(.desktopIconWindow)
            window.level = NSWindow.Level(Int(desktopIconLevel) - 1)
            window.setFrame(screen.frame, display: true)

            let controller = NSWindowController(window: window)
            controllers.append(controller)
            controller.showWindow(nil)
            window.orderBack(nil)
        }

        isActive = !controllers.isEmpty
        builtLayout = Self.currentLayout()

        if let restoreState {
            persistSavedProject(restoreState)
        } else {
            persistLastProject(project)
        }
        persistLibraryPlayback(project: project, isActive: isActive)
    }

    func stop() {
        activeProject = nil
        closeAllWindows()
        isActive = false
        clearLastProject()
        Task {
            try? await WallpaperLibraryStore.shared.savePlaybackSnapshot(
                PlaybackSnapshot(
                    isActive: false,
                    defaultWallpaperID: nil,
                    displayWallpaperIDs: [:],
                    displayPlaylistIDs: [:],
                    savedAt: Date()))
        }
    }

    /// Persist the last-started desktop wallpaper so the app can restore it on next launch.
    private func persistLastProject(_ project: WallpaperProject) {
        // Initial save (cachedFolderPath will be filled later if we create a persistent cache)
        var saved = Saved(
            rootPath: project.rootURL.path,
            packagePath: project.packageURL?.path,
            projectFile: project.projectFile,
            cachedFolderPath: nil,
            wasActive: true
        )
        persistSavedProject(saved)

        // If this project references a package, ensure a persistent extracted cache exists
        guard let packageURL = project.packageURL else { return }

        Task.detached { [weak self] in
            guard let self else { return }
            do {
                let cacheFolder = try await self.ensurePersistentCache(
                    for: project, packageURL: packageURL)
                saved.cachedFolderPath = cacheFolder.path
                await self.persistSavedProject(saved)
            } catch {
                // Extraction/caching failed; leave saved metadata as-is
                print("[WallpaperDesktopPlayer] persistent cache creation failed: \(error)")
            }
        }
    }

    /// Attempt to restore the last-saved desktop wallpaper. No-op on failure.
    func restoreLastActiveProject() async {
        if let snapshot = try? await WallpaperLibraryStore.shared.playbackSnapshot(),
            snapshot.isActive,
            let wallpaperID = snapshot.defaultWallpaperID,
            let record = try? await WallpaperLibraryStore.shared.wallpaper(id: wallpaperID),
            let project = try? record.loadProject()
        {
            start(project: project)
            return
        }

        guard let data = UserDefaults.standard.data(forKey: Self.lastProjectDefaultsKey),
            let saved = try? JSONDecoder().decode(Saved.self, from: data)
        else { return }
        guard saved.wasActive else { return }

        // Prefer a persistent cache folder if one exists (extracted copy from last run)
        if let cached = saved.cachedFolderPath,
            FileManager.default.fileExists(atPath: cached)
        {
            let cachedURL = URL(fileURLWithPath: cached)
            do {
                let project = try WallpaperProjectLoader.loadProject(at: cachedURL)
                start(project: project, restoreState: saved)
                return
            } catch {
                // fallthrough to other restore strategies
            }
        }

        // Next, try loading by package if present and exists, otherwise try the saved root folder.
        if let packagePath = saved.packagePath, FileManager.default.fileExists(atPath: packagePath)
        {
            let pkgURL = URL(fileURLWithPath: packagePath)
            do {
                let project = try loadProjectPreferringPersistentCache(at: pkgURL)
                start(project: project, restoreState: saved)
                return
            } catch {
                // fallthrough to attempt folder-based restore
            }
        }

        if FileManager.default.fileExists(atPath: saved.rootPath) {
            let folderURL = URL(fileURLWithPath: saved.rootPath)
            do {
                let project = try loadProjectPreferringPersistentCache(at: folderURL)
                start(project: project, restoreState: saved)
                return
            } catch {
                return
            }
        }
    }

    // MARK: - Persistent cache helpers

    private func applicationSupportRoot() throws -> URL {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { throw NSError(domain: "WallpaperDesktopPlayer", code: 1, userInfo: nil) }
        let root = appSupport.appendingPathComponent(Self.lastProjectCacheFolder, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func cacheFolder(for project: WallpaperProject) throws -> URL {
        let signatureBase: String
        if let packageURL = project.packageURL,
            let attrs = try? FileManager.default.attributesOfItem(atPath: packageURL.path)
        {
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            signatureBase = "pkg:" + packageURL.path + ":\(size):\(Int(modified * 1000))"
        } else if let projectJSON = project.projectJSONURL,
            FileManager.default.fileExists(atPath: projectJSON.path)
        {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: projectJSON.path) {
                let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                signatureBase =
                    "folder:" + project.rootURL.path + ":\(size):\(Int(modified * 1000))"
            } else {
                signatureBase = "folder:" + project.rootURL.path
            }
        } else {
            signatureBase = project.rootURL.path
        }

        let encoded = Data(signatureBase.utf8).base64EncodedString()
        let safe =
            encoded
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")

        let root = try applicationSupportRoot()
        return root.appendingPathComponent(safe, isDirectory: true)
    }

    /// Ensure a persistent extracted cache exists for the given package project and return its folder.
    private func ensurePersistentCache(for project: WallpaperProject, packageURL: URL) async throws
        -> URL
    {
        let fm = FileManager.default
        let dest = try cacheFolder(for: project)
        if fm.fileExists(atPath: dest.path) {
            return dest
        }

        try fm.createDirectory(at: dest, withIntermediateDirectories: true)

        // Use a dedicated PackageExtractor instance to export all assets to the persistent cache.
        let extractor = PackageExtractor()
        try await extractor.extractPackage(from: packageURL)
        try extractor.exportAll(to: dest)

        // If the project.json is available alongside the package, copy it into the cache root.
        let parent = packageURL.deletingLastPathComponent()
        let projectJSON = parent.appendingPathComponent("project.json")
        if FileManager.default.fileExists(atPath: projectJSON.path) {
            let target = dest.appendingPathComponent("project.json")
            if !FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.copyItem(at: projectJSON, to: target)
            }
        }

        return dest
    }

    private func loadProjectPreferringPersistentCache(at url: URL) throws -> WallpaperProject {
        let project = try WallpaperProjectLoader.loadProject(at: url)
        guard let packageURL = project.packageURL else {
            return project
        }

        let cachedFolder = try cacheFolder(for: project)
        guard FileManager.default.fileExists(atPath: cachedFolder.path) else {
            return project
        }

        do {
            return try WallpaperProjectLoader.loadProject(at: cachedFolder)
        } catch {
            print("[WallpaperDesktopPlayer] Failed to load persistent cache for \(packageURL.path): \(error)")
            return project
        }
    }

    private func persistSavedProject(_ saved: Saved) {
        guard let data = try? JSONEncoder().encode(saved) else { return }
        UserDefaults.standard.set(data, forKey: Self.lastProjectDefaultsKey)
    }

    private func clearLastProject() {
        UserDefaults.standard.removeObject(forKey: Self.lastProjectDefaultsKey)
    }

    private func persistLibraryPlayback(project: WallpaperProject, isActive: Bool) {
        Task {
            let source: WallpaperSourceKind = project.packageURL == nil ? .localProject : .package
            guard let record = try? await WallpaperLibraryScanner.shared.record(
                for: project.packageURL ?? project.rootURL,
                source: source)
            else { return }
            try? await WallpaperLibraryStore.shared.addIfMissing(record)
            try? await WallpaperLibraryStore.shared.savePlaybackSnapshot(
                PlaybackSnapshot(
                    isActive: isActive,
                    defaultWallpaperID: record.id,
                    displayWallpaperIDs: [:],
                    displayPlaylistIDs: [:],
                    savedAt: Date()))
            await MainActor.run { WallpaperLibraryModel.shared.load() }
        }
    }

    private static func currentLayout() -> [String: CGRect] {
        Dictionary(
            NSScreen.screens.map { (WallpaperDisplayAssignments.shared.id(for: $0), $0.frame) },
            uniquingKeysWith: { first, _ in first })
    }

    /// macOS also sends the display notification for the Dock, brightness and waking up.
    private func rebuildIfDisplaysChanged() {
        guard let activeProject, Self.currentLayout() != builtLayout else { return }
        start(project: activeProject)
    }

    private func closeAllWindows() {
        controllers.forEach { controller in
            controller.window?.orderOut(nil)
            controller.close()
        }
        controllers.removeAll()
    }
}
