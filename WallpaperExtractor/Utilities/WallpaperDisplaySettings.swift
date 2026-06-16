import Foundation

final class WallpaperDisplaySettings {
    static let shared = WallpaperDisplaySettings()

    private init() {}

    private func key(for displayID: String, settingKey: String) -> String {
        return "display.\(displayID).\(settingKey)"
    }

    func bool(forKey settingKey: String, displayID: String) -> Bool? {
        let k = key(for: displayID, settingKey: settingKey)
        guard let obj = UserDefaults.standard.object(forKey: k) else { return nil }
        return (obj as? NSNumber)?.boolValue ?? false
    }

    func double(forKey settingKey: String, displayID: String) -> Double? {
        let k = key(for: displayID, settingKey: settingKey)
        guard let obj = UserDefaults.standard.object(forKey: k) else { return nil }
        if let num = obj as? NSNumber { return num.doubleValue }
        if let str = obj as? String, let d = Double(str) { return d }
        return nil
    }

    func string(forKey settingKey: String, displayID: String) -> String? {
        let k = key(for: displayID, settingKey: settingKey)
        return UserDefaults.standard.string(forKey: k)
    }

    func setBool(_ value: Bool, forKey settingKey: String, displayID: String) {
        let k = key(for: displayID, settingKey: settingKey)
        UserDefaults.standard.set(value, forKey: k)
    }

    func setDouble(_ value: Double, forKey settingKey: String, displayID: String) {
        let k = key(for: displayID, settingKey: settingKey)
        UserDefaults.standard.set(value, forKey: k)
    }

    func setString(_ value: String, forKey settingKey: String, displayID: String) {
        let k = key(for: displayID, settingKey: settingKey)
        UserDefaults.standard.set(value, forKey: k)
    }

    func remove(forKey settingKey: String, displayID: String) {
        let k = key(for: displayID, settingKey: settingKey)
        UserDefaults.standard.removeObject(forKey: k)
    }

    func removeAll(for displayID: String) {
        let prefix = "display.\(displayID)."
        for (k, _) in UserDefaults.standard.dictionaryRepresentation() {
            if k.hasPrefix(prefix) {
                UserDefaults.standard.removeObject(forKey: k)
            }
        }
    }
}
