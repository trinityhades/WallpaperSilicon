import AppKit
import Foundation

struct ProjectMetadata: Decodable {
    let file: String?
    let preview: String?
    let tags: [String]?
    let title: String?
    let type: String?
}

struct WorkshopItem: Identifiable {
    let id = UUID()
    let folderURL: URL
    let metadata: ProjectMetadata
    let previewImage: NSImage?
    let previewURL: URL?
    let pkgFiles: [URL]
    let downloadDate: Date?

    var typeTag: String {
        let rawType = (metadata.type ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let fileExtension = ((metadata.file ?? "") as NSString).pathExtension.lowercased()

        if rawType == "web" || fileExtension == "html" || fileExtension == "htm" {
            return "Web"
        }
        if rawType == "video" || WallpaperProjectLoader.videoExtensions.contains(fileExtension) {
            return "Video"
        }
        if rawType == "scene" || fileExtension == "json" || fileExtension == "pkg" {
            return "Scene"
        }
        // Treat images, presets and unknown types as generic "Project"
        return "Project"
    }

    var isAnimatedPreview: Bool {
        guard let url = previewURL else { return false }
        return url.pathExtension.lowercased() == "gif"
    }
}

extension SteamCMDManager {
    func scanDownloadedWorkshopItems() -> [WorkshopItem] {
        var results: [WorkshopItem] = []
        let fm = FileManager.default

        // Build candidate base paths: user-selected workshop folder, Steam workshop cache,
        // and our effective app install base.
        var basePaths: [URL] = []
        if let selected = self.selectedAssetRoot {
            basePaths.append(selected)
        }
        let home = fm.homeDirectoryForCurrentUser
        let steamBase =
            home
            .appendingPathComponent("Library")
            .appendingPathComponent("Application Support")
            .appendingPathComponent("Steam")
            .appendingPathComponent("steamapps")
            .appendingPathComponent("workshop")
            .appendingPathComponent("content")
            .appendingPathComponent(workshopAppID)
        basePaths.append(steamBase)
        basePaths.append(effectiveAppInstallBase.appendingPathComponent(workshopAppID))

        var seen = Set<String>()
        for base in basePaths {
            guard fm.fileExists(atPath: base.path) else { continue }
            guard
                let dirs = try? fm.contentsOfDirectory(
                    at: base, includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles])
            else { continue }

            for dir in dirs {
                var isDir: ObjCBool = false
                if !fm.fileExists(atPath: dir.path, isDirectory: &isDir) || !isDir.boolValue {
                    continue
                }
                let normalized = dir.standardizedFileURL.path
                if seen.contains(normalized) { continue }
                seen.insert(normalized)

                let projectJSON = dir.appendingPathComponent("project.json")
                guard let data = try? Data(contentsOf: projectJSON) else { continue }
                guard let meta = try? JSONDecoder().decode(ProjectMetadata.self, from: data) else {
                    continue
                }
                // Load preview image if present
                var previewImage: NSImage? = nil
                var previewURL: URL? = nil
                if let previewName = meta.preview {
                    let url = dir.appendingPathComponent(previewName)
                    previewURL = url
                    if let imgData = try? Data(contentsOf: url), let img = NSImage(data: imgData) {
                        previewImage = img
                    }
                }
                // Find PKG files directly under folder (non-recursive)
                var pkgFiles: [URL] = []
                if let items = try? fm.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                {
                    for file in items where file.pathExtension.lowercased() == "pkg" {
                        pkgFiles.append(file)
                    }
                }
                // Determine download/modified date for sorting
                var downloadDate: Date? = nil
                if let attrs = try? fm.attributesOfItem(atPath: dir.path) {
                    downloadDate =
                        (attrs[.modificationDate] as? Date) ?? (attrs[.creationDate] as? Date)
                }
                results.append(
                    WorkshopItem(
                        folderURL: dir, metadata: meta, previewImage: previewImage,
                        previewURL: previewURL, pkgFiles: pkgFiles,
                        downloadDate: downloadDate))
            }
        }

        return results
    }

    func deleteWorkshopItem(at url: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        // Try to move to Trash first for safety
        if let trashURL = try? fm.url(
            for: .trashDirectory, in: .userDomainMask, appropriateFor: url, create: false)
        {
            let dest = trashURL.appendingPathComponent(url.lastPathComponent)
            do {
                try fm.moveItem(at: url, to: dest)
                return
            } catch {
                // Fallback to removeItem
            }
        }
        try fm.removeItem(at: url)
    }
}
