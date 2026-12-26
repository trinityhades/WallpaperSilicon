import Foundation

enum DefaultWallpaperAssetSettings {
    static let defaultsKey = "WallpaperSilicon.wallpaperEngine.defaultAssetRoot"

    static var selectedRoot: URL? {
        get {
            guard let path = UserDefaults.standard.string(forKey: defaultsKey), !path.isEmpty else {
                return nil
            }
            let url = URL(fileURLWithPath: path)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                isDirectory.boolValue
            else {
                return nil
            }
            return url
        }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.path, forKey: defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: defaultsKey)
            }
        }
    }

    /// Where shared assets can be next to or above a wallpaper, such as a Steam library's
    /// `steamapps/common/wallpaper_engine/assets`. These are fixed names on purpose: listing the
    /// folders on the way up would open Desktop, Downloads and others, and macOS asks about each.
    static func sharedRoots(above wallpaper: URL) -> [URL] {
        var roots: [URL] = [], folder = wallpaper.standardizedFileURL
        while true {
            for path in ["assets", "wallpaper_engine/assets", "common/wallpaper_engine/assets"] {
                roots.append(folder.appendingPathComponent(path, isDirectory: true))
            }
            let parent = folder.deletingLastPathComponent().standardizedFileURL
            if parent.path == folder.path { return roots }
            folder = parent
        }
    }
}
