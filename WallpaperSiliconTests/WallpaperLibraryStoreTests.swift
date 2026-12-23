import XCTest
@testable import WallpaperSilicon

final class WallpaperLibraryStoreTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    private func record(title: String = "Chuva", source: WallpaperSourceKind = .steamWorkshop) -> WallpaperRecord {
        WallpaperRecord(
            id: "workshop:1", source: source, rootPath: "/tmp/1", packagePath: nil, title: title, author: nil,
            kind: .video, previewPath: nil, workshopID: "1", contentHash: "a", compatibility: .ready,
            compatibilityMessage: nil, isFavorite: false, dateAdded: Date(), lastPlayedAt: nil)
    }

    /// Starting playback used to replace the entry, losing all of these.
    func testPlayingKeepsFavoriteHistoryAndSource() async throws {
        let store = WallpaperLibraryStore(databaseURL: folder.appendingPathComponent("library.sqlite3"))
        try await store.upsert(record())
        try await store.setFavorite(id: "workshop:1", isFavorite: true)
        try await store.markPlayed(id: "workshop:1")

        try await store.addIfMissing(record(source: .localProject))

        let saved = try await store.wallpaper(id: "workshop:1")
        XCTAssertEqual(saved?.isFavorite, true)
        XCTAssertNotNil(saved?.lastPlayedAt)
        XCTAssertEqual(saved?.source, .steamWorkshop)
    }

    func testRescanUpdatesDetailsAndKeepsWhatTheUserAdded() async throws {
        let store = WallpaperLibraryStore(databaseURL: folder.appendingPathComponent("library.sqlite3"))
        try await store.upsert(record())
        try await store.setFavorite(id: "workshop:1", isFavorite: true)
        try await store.markPlayed(id: "workshop:1")
        let before = try await store.wallpaper(id: "workshop:1")

        try await store.saveScanned(record(title: "Chuva (updated)"))

        let after = try await store.wallpaper(id: "workshop:1")
        XCTAssertEqual(after?.title, "Chuva (updated)")
        XCTAssertEqual(after?.isFavorite, true)
        XCTAssertEqual(after?.dateAdded, before?.dateAdded)
        XCTAssertEqual(after?.lastPlayedAt, before?.lastPlayedAt)
    }

    func testAddsAWallpaperTheLibraryHasNotSeen() async throws {
        let store = WallpaperLibraryStore(databaseURL: folder.appendingPathComponent("library.sqlite3"))
        try await store.addIfMissing(record())
        let saved = try await store.wallpaper(id: "workshop:1")
        XCTAssertEqual(saved?.title, "Chuva")
    }
}
