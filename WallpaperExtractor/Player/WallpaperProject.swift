import Foundation

nonisolated enum WallpaperProjectKind: String, Codable, Sendable {
    case scene
    case preset
    case web
    case video
    case image
    case unknown

    var displayName: String {
        switch self {
        case .scene: return "Scene"
        case .preset: return "Preset"
        case .web: return "Web"
        case .video: return "Video"
        case .image: return "Image"
        case .unknown: return "Unknown"
        }
    }
}

nonisolated struct WallpaperProject: Identifiable, Hashable, Sendable {
    let rootURL: URL
    let projectJSONURL: URL?
    let packageURL: URL?
    let title: String
    let kind: WallpaperProjectKind
    let projectFile: String?
    let previewURL: URL?
    /// The preset whose settings this wallpaper is played with.
    var presetJSONURL: URL? = nil

    var id: String {
        [
            rootURL.path,
            packageURL?.path ?? "",
            projectFile ?? "",
            kind.rawValue,
            presetJSONURL?.path ?? ""
        ].joined(separator: "::")
    }

    /// Identifies the wallpaper's saved settings. The desktop may play an extracted copy from
    /// another folder, so this does not depend on where the files are.
    var settingsKey: String {
        if let presetJSONURL { return "preset:" + presetJSONURL.deletingLastPathComponent().lastPathComponent }
        if let projectJSONURL, let data = try? Data(contentsOf: projectJSONURL),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let id = root["workshopid"].map({ "\($0)" }), !id.isEmpty, id != "0" { return id }
        return kind.rawValue + ":" + title
    }

    var playableFileURL: URL? {
        guard let projectFile, !projectFile.isEmpty else { return nil }
        return rootURL.appendingPathComponentsSafe(projectFile)
    }

    /// The Workshop item a preset changes the settings of. Presets hold no wallpaper of their own.
    var presetBaseID: String? {
        guard kind == .preset, let value = Self.json(at: projectJSONURL)?["dependency"] else { return nil }
        let id = "\(value)"
        return !id.isEmpty && id.count <= 20 && id.allSatisfy { $0.isASCII && $0.isNumber } ? id : nil
    }

    /// The base wallpaper with this preset's settings, or nil while the base is not on this Mac.
    /// Steam keeps every item next to the others.
    var presetBase: WallpaperProject? {
        guard let presetBaseID, let base = try? WallpaperProjectLoader.loadProject(
            at: rootURL.deletingLastPathComponent().appendingPathComponent(presetBaseID)),
            base.kind != .preset, base.kind != .unknown else { return nil }
        return WallpaperProject(
            rootURL: base.rootURL, projectJSONURL: base.projectJSONURL, packageURL: base.packageURL,
            title: title, kind: base.kind, projectFile: base.projectFile, previewURL: previewURL,
            presetJSONURL: projectJSONURL)
    }

    /// The Workshop item that has to be downloaded before this preset can play.
    var missingPresetBaseID: String? { presetBase == nil ? presetBaseID : nil }

    /// The author's settings from project.json, with the preset's values in place of the defaults.
    var userPropertyDefinitions: [String: [String: Any]] {
        let general = Self.json(at: projectJSONURL)?["general"] as? [String: Any]
        var definitions = (general?["properties"] as? [String: Any] ?? [:]).compactMapValues { $0 as? [String: Any] }
        for (name, value) in Self.json(at: presetJSONURL)?["preset"] as? [String: Any] ?? [:]
        where definitions[name] != nil && !(value is NSNull) {
            definitions[name]?["value"] = value
        }
        return definitions
    }

    private static func json(at url: URL?) -> [String: Any]? {
        guard let url, var data = try? Data(contentsOf: url) else { return nil }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { data = Data(data.dropFirst(3)) }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

nonisolated enum WallpaperProjectError: LocalizedError {
    case missingProjectJSON(URL)
    case unreadableProjectJSON(URL)
    case noPackageLoaded
    case noScenePackage(URL)
    case missingPlayableFile(URL)
    case unsupportedProjectType(String)
    case effectAsset(String)

    var errorDescription: String? {
        switch self {
        case .missingProjectJSON(let url):
            return "No project.json was found in \(url.lastPathComponent)."
        case .unreadableProjectJSON(let url):
            return "Unable to read project metadata at \(url.path)."
        case .noPackageLoaded:
            return "Open a Wallpaper Engine package or project before pressing Play."
        case .noScenePackage(let url):
            return "No scene package was found in \(url.lastPathComponent)."
        case .missingPlayableFile(let url):
            return "The wallpaper file is missing: \(url.lastPathComponent)."
        case .effectAsset(let title):
            return "\(title) is a Wallpaper Engine effect asset, not a standalone wallpaper. It is used by wallpapers that include this effect."
        case .unsupportedProjectType(let type):
            return "Unsupported Wallpaper Engine project type: \(type)."
        }
    }
}

nonisolated enum WallpaperProjectLoader {
    static func loadProject(at folderURL: URL) throws -> WallpaperProject {
        if folderURL.pathExtension.lowercased() == "pkg" {
            return try loadProject(forPackage: folderURL)
        }

        let projectJSONURL = folderURL.appendingPathComponent("project.json")
        guard FileManager.default.fileExists(atPath: projectJSONURL.path) else {
            throw WallpaperProjectError.missingProjectJSON(folderURL)
        }
        guard let data = try? Data(contentsOf: projectJSONURL),
            let metadata = try? JSONDecoder().decode(ProjectMetadata.self, from: data)
        else {
            throw WallpaperProjectError.unreadableProjectJSON(projectJSONURL)
        }

        if metadata.category?.lowercased() == "asset",
            (metadata.file ?? "").replacingOccurrences(of: "\\", with: "/").lowercased().hasSuffix("/effect.json") {
            throw WallpaperProjectError.effectAsset(metadata.title ?? folderURL.lastPathComponent)
        }

        // Detect legacy "preset"-style projects (many workshop items place
        // visual-only metadata under a top-level "preset" object). If the
        // JSON contains a `preset` key and we couldn't infer a normal
        // project type, treat it as a `preset` project so the player can
        // construct a visual from the preset data.
        var kind = inferKind(from: metadata)
        if kind == .unknown {
            if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               root["preset"] != nil {
                kind = .preset
            }
        }
        let previewURL = metadata.preview.map { folderURL.appendingPathComponentsSafe($0) }
        let packageURL =
            kind == .scene ? findScenePackage(in: folderURL, projectFile: metadata.file) : nil

        if kind == .scene, packageURL == nil,
            !FileManager.default.fileExists(
                atPath: folderURL.appendingPathComponentsSafe(metadata.file ?? "scene.json").path) {
            throw WallpaperProjectError.noScenePackage(folderURL)
        }

        if kind == .web || kind == .video || kind == .image {
            guard let file = metadata.file, !file.isEmpty else {
                throw WallpaperProjectError.unsupportedProjectType(metadata.type ?? "missing file")
            }
            let playableURL = folderURL.appendingPathComponentsSafe(file)
            guard FileManager.default.fileExists(atPath: playableURL.path) else {
                throw WallpaperProjectError.missingPlayableFile(playableURL)
            }
        }

        return WallpaperProject(
            rootURL: folderURL,
            projectJSONURL: projectJSONURL,
            packageURL: packageURL,
            title: metadata.title ?? folderURL.lastPathComponent,
            kind: kind,
            projectFile: metadata.file,
            previewURL: previewURL
        )
    }

    static func loadProject(forPackage packageURL: URL) throws -> WallpaperProject {
        let folderURL = packageURL.deletingLastPathComponent()
        let projectJSONURL = folderURL.appendingPathComponent("project.json")
        if FileManager.default.fileExists(atPath: projectJSONURL.path) {
            do {
                var project = try loadProject(at: folderURL)
                if project.kind == .scene, project.packageURL == nil {
                    project = WallpaperProject(
                        rootURL: project.rootURL,
                        projectJSONURL: project.projectJSONURL,
                        packageURL: packageURL,
                        title: project.title,
                        kind: project.kind,
                        projectFile: project.projectFile,
                        previewURL: project.previewURL)
                }
                return project
            } catch WallpaperProjectError.noScenePackage {
                return makeAdHocSceneProject(packageURL: packageURL)
            }
        }
        return makeAdHocSceneProject(packageURL: packageURL)
    }

    private static func makeAdHocSceneProject(packageURL: URL) -> WallpaperProject {
        WallpaperProject(
            rootURL: packageURL.deletingLastPathComponent(),
            projectJSONURL: nil,
            packageURL: packageURL,
            title: packageURL.deletingPathExtension().lastPathComponent,
            kind: .scene,
            projectFile: "scene.json",
            previewURL: nil)
    }

    private static func inferKind(from metadata: ProjectMetadata) -> WallpaperProjectKind {
        let rawType = (metadata.type ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let fileExtension = ((metadata.file ?? "") as NSString).pathExtension.lowercased()

        if rawType == "web" || fileExtension == "html" || fileExtension == "htm" {
            return .web
        }
        if rawType == "video" || videoExtensions.contains(fileExtension) {
            return .video
        }
        if rawType == "scene" || fileExtension == "json" || fileExtension == "pkg" {
            return .scene
        }
        if imageExtensions.contains(fileExtension) {
            return .image
        }
        if rawType.isEmpty {
            return .unknown
        }
        return .unknown
    }

    private static func findScenePackage(in folderURL: URL, projectFile: String?) -> URL? {
        if let projectFile, (projectFile as NSString).pathExtension.lowercased() == "pkg" {
            let explicitPackage = folderURL.appendingPathComponentsSafe(projectFile)
            if FileManager.default.fileExists(atPath: explicitPackage.path) {
                return explicitPackage
            }
        }

        let preferred = folderURL.appendingPathComponent("scene.pkg")
        if FileManager.default.fileExists(atPath: preferred.path) {
            return preferred
        }

        guard
            let items = try? FileManager.default.contentsOfDirectory(
                at: folderURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else {
            return nil
        }
        return items.first { $0.pathExtension.lowercased() == "pkg" }
    }

    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm", "avi"]
    static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "tiff", "bmp", "heic", "webp"
    ]
}
