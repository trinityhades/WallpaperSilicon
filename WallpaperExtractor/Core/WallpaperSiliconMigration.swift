import CoreFoundation
import Foundation

actor WallpaperSiliconMigrationCoordinator {
    static let shared = WallpaperSiliconMigrationCoordinator()

    private let migrationKey = "legacy.wallpaperExtractor.migration.v1"
    private let legacyApplicationID = "TrinityCodes.WallpaperExtractor" as CFString

    func runIfNeeded() async {
        let store = WallpaperLibraryStore.shared
        guard (try? await store.metadataValue(for: migrationKey)) != "complete" else { return }

        migratePreference(
            legacyKey: "WallpaperExtractor.lastDesktopProject",
            currentKey: "WallpaperSilicon.lastDesktopProject")
        migratePreference(
            legacyKey: "WallpaperExtractor.displayAssignments",
            currentKey: "WallpaperSilicon.displayAssignments")
        migratePreference(
            legacyKey: "steamcmd.path",
            currentKey: "WallpaperSilicon.steamcmd.path")
        migratePreference(
            legacyKey: "steamcmd.installBase",
            currentKey: "WallpaperSilicon.steamcmd.installBase")
        migratePreference(
            legacyKey: "steamcmd.selectedAssetRoot",
            currentKey: "WallpaperSilicon.steamcmd.selectedAssetRoot")
        migratePreference(
            legacyKey: "wallpaperEngine.defaultAssetRoot",
            currentKey: "WallpaperSilicon.wallpaperEngine.defaultAssetRoot")
        migrateKeychainAccount("steam.username")
        migrateKeychainAccount("steam.password")
        migrateDisplaySettings()
        await importLegacyCachedWallpaper()
        try? await store.setMetadataValue("complete", for: migrationKey)
    }

    private func migrateKeychainAccount(_ account: String) {
        guard Keychain.load(service: "WallpaperSilicon", account: account) == nil,
              let legacyData = Keychain.load(service: "WallpaperExtractor", account: account)
        else { return }
        try? Keychain.save(service: "WallpaperSilicon", account: account, data: legacyData)
    }

    private func migratePreference(legacyKey: String, currentKey: String) {
        guard UserDefaults.standard.object(forKey: currentKey) == nil,
            let value = CFPreferencesCopyAppValue(legacyKey as CFString, legacyApplicationID)
        else { return }
        UserDefaults.standard.set(value, forKey: currentKey)
    }

    private func migrateDisplaySettings() {
        guard let domain = UserDefaults.standard.persistentDomain(forName: legacyApplicationID as String)
        else { return }
        for (key, value) in domain where key.hasPrefix("display.") {
            if UserDefaults.standard.object(forKey: key) == nil {
                UserDefaults.standard.set(value, forKey: key)
            }
        }
    }

    private func importLegacyCachedWallpaper() async {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return }
        let legacyRoot = appSupport
            .appendingPathComponent("WallpaperExtractor", isDirectory: true)
            .appendingPathComponent("LastWallpaperCache", isDirectory: true)
        guard FileManager.default.fileExists(atPath: legacyRoot.path) else { return }
        let records = await WallpaperLibraryScanner.shared.scan(roots: [legacyRoot], source: .migrated)
        for record in records {
            try? await WallpaperLibraryStore.shared.saveScanned(record)
        }
    }
}
