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
}
