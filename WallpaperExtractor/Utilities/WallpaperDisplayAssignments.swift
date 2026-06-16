import AppKit
import Foundation

final class WallpaperDisplayAssignments {
    static let shared = WallpaperDisplayAssignments()

    private let defaultsKey = "WallpaperExtractor.displayAssignments"

    private init() {}

    private func identifier(for screen: NSScreen) -> String {
        if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return "display:\(num.uint32Value)"
        }

        // Fallback to a frame-based identifier if no screen number
        let f = screen.frame
        return "frame:\(Int(f.origin.x)):\(Int(f.origin.y)):\(Int(f.width))x\(Int(f.height))"
    }

    func projectPath(for screen: NSScreen) -> String? {
        guard let dict = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] else {
            return nil
        }
        return dict[identifier(for: screen)]
    }

    func setProjectPath(_ path: String?, for screen: NSScreen) {
        var dict = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
        let id = identifier(for: screen)
        if let path, !path.isEmpty {
            dict[id] = path
        } else {
            dict.removeValue(forKey: id)
        }
        UserDefaults.standard.set(dict, forKey: defaultsKey)
        print("[WallpaperDisplayAssignments] setProjectPath for id=\(id) -> \(String(describing: path))")
        print("[WallpaperDisplayAssignments] now assignments=\(dict)")
    }

    func allAssignments() -> [String: String] {
        return UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
    }

    func clearAll() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }

    func id(for screen: NSScreen) -> String {
        return identifier(for: screen)
    }
}
