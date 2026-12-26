import AppKit
import Combine
import CryptoKit
import Foundation
import SQLite3

nonisolated enum WallpaperSourceKind: String, Codable, CaseIterable, Sendable {
    case steamWorkshop
    case localProject
    case package
    case migrated
}

nonisolated enum WallpaperCompatibility: String, Codable, CaseIterable, Sendable {
    case ready
    case degraded
    case failed

    var title: String {
        switch self {
        case .ready: return "Ready"
        case .degraded: return "Limited"
        case .failed: return "Unavailable"
        }
    }
}

/// The Workshop's age ratings, in Steam's order.
nonisolated enum WallpaperAgeRating: String, Codable, CaseIterable, Sendable {
    case everyone = "Everyone"
    case questionable = "Questionable"
    case mature = "Mature"

    init?(projectValue: String?) {
        guard let value = projectValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            let match = Self.allCases.first(where: { $0.rawValue.lowercased() == value }) else { return nil }
        self = match
    }
}

/// Which age ratings the library shows. Nothing chosen shows everything.
nonisolated struct AgeRatingFilter: Equatable, Sendable {
    /// Nil stands for wallpapers without a rating.
    var chosen: Set<WallpaperAgeRating?> = []

    /// What the library opens with.
    static let standard = AgeRatingFilter(chosen: [.everyone])

    static func name(of rating: WallpaperAgeRating?) -> String { rating?.rawValue ?? "Not Rated" }

    var isActive: Bool { !chosen.isEmpty }

    /// The chosen ratings in a fixed order.
    var names: [String] {
        (WallpaperAgeRating.allCases.map(Optional.some) + [nil]).filter(chosen.contains).map(Self.name)
    }

    func matches(_ rating: WallpaperAgeRating?) -> Bool { chosen.isEmpty || chosen.contains(rating) }
}

nonisolated struct WallpaperRecord: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var source: WallpaperSourceKind
    var rootPath: String
    var packagePath: String?
    var title: String
    var author: String?
    var kind: WallpaperProjectKind
    var previewPath: String?
    var workshopID: String?
    var contentHash: String
    var compatibility: WallpaperCompatibility
    var compatibilityMessage: String?
    var isFavorite: Bool
    var dateAdded: Date
    var lastPlayedAt: Date?
    /// Nil when the author gave none.
    var ageRating: WallpaperAgeRating? = nil

    var rootURL: URL { URL(fileURLWithPath: rootPath) }
    var previewURL: URL? { previewPath.map(URL.init(fileURLWithPath:)) }
    var bookmarkKey: String { "WallpaperSilicon.external.\(id)" }

    func loadProject() throws -> WallpaperProject {
        let bookmarkedURL = BookmarkStore.resolve(forKey: bookmarkKey)
        let didAccess = bookmarkedURL?.startAccessingSecurityScopedResource() ?? false
        defer { if didAccess { bookmarkedURL?.stopAccessingSecurityScopedResource() } }
        if let packagePath {
            let packageURL = bookmarkedURL?.pathExtension.lowercased() == "pkg"
                ? bookmarkedURL! : URL(fileURLWithPath: packagePath)
            return try WallpaperProjectLoader.loadProject(forPackage: packageURL)
        }
        return try WallpaperProjectLoader.loadProject(at: bookmarkedURL ?? rootURL)
    }
}

nonisolated enum PlaylistOrder: String, Codable, CaseIterable, Sendable {
    case sequential
    case shuffled
}

nonisolated enum PlaylistTarget: Codable, Hashable, Sendable {
    case allDisplays
    case display(String)
}

nonisolated struct PlaylistRecord: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var wallpaperIDs: [String]
    var order: PlaylistOrder
    var target: PlaylistTarget
    var intervalSeconds: TimeInterval
    var currentIndex: Int
    var lastAdvancedAt: Date?

    init(
        id: UUID = UUID(),
        name: String,
        wallpaperIDs: [String] = [],
        order: PlaylistOrder = .sequential,
        target: PlaylistTarget = .allDisplays,
        intervalSeconds: TimeInterval = 30 * 60,
        currentIndex: Int = 0,
        lastAdvancedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.wallpaperIDs = wallpaperIDs
        self.order = order
        self.target = target
        self.intervalSeconds = intervalSeconds
        self.currentIndex = currentIndex
        self.lastAdvancedAt = lastAdvancedAt
    }
}

nonisolated struct PlaybackSnapshot: Codable, Hashable, Sendable {
    var isActive: Bool
    var defaultWallpaperID: String?
    var displayWallpaperIDs: [String: String]
    var displayPlaylistIDs: [String: UUID]
    var savedAt: Date
}

nonisolated struct CompiledSceneManifest: Codable, Hashable, Sendable {
    var wallpaperID: String
    var contentHash: String
    var compilerVersion: String
    var applicationVersion: String
    var gpuRegistryID: UInt64
    var artifactPath: String
    var compatibility: WallpaperCompatibility
    var diagnostics: [String]
    var compiledAt: Date
}

nonisolated struct WallpaperLibrarySnapshot: Sendable {
    var wallpapers: [WallpaperRecord]
    var playlists: [PlaylistRecord]
}

nonisolated enum WallpaperLibraryError: LocalizedError {
    case database(String)
    case invalidProject(URL)

    var errorDescription: String? {
        switch self {
        case .database(let message): return "Wallpaper library error: \(message)"
        case .invalidProject(let url): return "No playable wallpaper was found in \(url.lastPathComponent)."
        }
    }
}

actor WallpaperLibraryStore {
    static let shared = WallpaperLibraryStore()

    nonisolated static let applicationSupportFolderName = "Wallpaper Silicon"
    nonisolated static let databaseFileName = "Library.sqlite3"

    private nonisolated(unsafe) var database: OpaquePointer?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let databaseURL: URL?

    /// Tests pass a file of their own; the app uses its Application Support folder.
    init(databaseURL: URL? = nil) {
        self.databaseURL = databaseURL
    }

    deinit {
        if let database {
            sqlite3_close(database)
        }
    }

    func bootstrap() throws {
        try openIfNeeded()
        try execute("""
            CREATE TABLE IF NOT EXISTS wallpapers (
                id TEXT PRIMARY KEY NOT NULL,
                payload BLOB NOT NULL,
                title TEXT NOT NULL,
                kind TEXT NOT NULL,
                favorite INTEGER NOT NULL DEFAULT 0,
                date_added REAL NOT NULL,
                last_played REAL
            );
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS playlists (
                id TEXT PRIMARY KEY NOT NULL,
                payload BLOB NOT NULL,
                name TEXT NOT NULL,
                modified_at REAL NOT NULL
            );
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS playback_snapshot (
                singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
                payload BLOB NOT NULL
            );
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS metadata (
                key TEXT PRIMARY KEY NOT NULL,
                value TEXT NOT NULL
            );
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS compiled_scene_manifests (
                wallpaper_id TEXT PRIMARY KEY NOT NULL,
                content_hash TEXT NOT NULL,
                payload BLOB NOT NULL,
                compiled_at REAL NOT NULL
            );
            """)
        try execute("CREATE INDEX IF NOT EXISTS wallpapers_title ON wallpapers(title COLLATE NOCASE);")
        try execute("CREATE INDEX IF NOT EXISTS wallpapers_recent ON wallpapers(last_played DESC);")
    }

    func snapshot() throws -> WallpaperLibrarySnapshot {
        try bootstrap()
        return WallpaperLibrarySnapshot(wallpapers: try wallpapers(), playlists: try playlists())
    }

    func wallpapers() throws -> [WallpaperRecord] {
        try openIfNeeded()
        let sql = "SELECT payload FROM wallpapers ORDER BY favorite DESC, last_played DESC, title COLLATE NOCASE"
        return try queryPayloads(sql, as: WallpaperRecord.self)
    }

    func playlists() throws -> [PlaylistRecord] {
        try openIfNeeded()
        return try queryPayloads(
            "SELECT payload FROM playlists ORDER BY name COLLATE NOCASE",
            as: PlaylistRecord.self)
    }

    func upsert(_ record: WallpaperRecord) throws {
        try bootstrap()
        let payload = try encoder.encode(record)
        let sql = """
            INSERT INTO wallpapers(id, payload, title, kind, favorite, date_added, last_played)
            VALUES(?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                payload=excluded.payload,
                title=excluded.title,
                kind=excluded.kind,
                favorite=excluded.favorite,
                last_played=excluded.last_played
            """
        try withStatement(sql) { statement in
            bind(record.id, at: 1, to: statement)
            bind(payload, at: 2, to: statement)
            bind(record.title, at: 3, to: statement)
            bind(record.kind.rawValue, at: 4, to: statement)
            sqlite3_bind_int(statement, 5, record.isFavorite ? 1 : 0)
            sqlite3_bind_double(statement, 6, record.dateAdded.timeIntervalSince1970)
            if let lastPlayedAt = record.lastPlayedAt {
                sqlite3_bind_double(statement, 7, lastPlayedAt.timeIntervalSince1970)
            } else {
                sqlite3_bind_null(statement, 7)
            }
            try stepDone(statement)
        }
    }

    /// Saves what a scan found and keeps what the user added: the favorite, the dates.
    func saveScanned(_ record: WallpaperRecord) throws {
        var record = record
        if let existing = try wallpaper(id: record.id) {
            record.isFavorite = existing.isFavorite
            record.dateAdded = existing.dateAdded
            record.lastPlayedAt = existing.lastPlayedAt
        }
        try upsert(record)
    }

    /// Playing a wallpaper must not rewrite an entry the library already has.
    func addIfMissing(_ record: WallpaperRecord) throws {
        try bootstrap()
        if try wallpaper(id: record.id) == nil { try upsert(record) }
    }

    func removeWallpaper(id: String) throws {
        try withStatement("DELETE FROM wallpapers WHERE id = ?") { statement in
            bind(id, at: 1, to: statement)
            try stepDone(statement)
        }
        var existing = try playlists()
        for index in existing.indices where existing[index].wallpaperIDs.contains(id) {
            existing[index].wallpaperIDs.removeAll { $0 == id }
            try save(existing[index])
        }
    }

    func setFavorite(id: String, isFavorite: Bool) throws {
        guard var record = try wallpaper(id: id) else { return }
        record.isFavorite = isFavorite
        try upsert(record)
    }

    func markPlayed(id: String) throws {
        guard var record = try wallpaper(id: id) else { return }
        record.lastPlayedAt = Date()
        try upsert(record)
    }

    func wallpaper(id: String) throws -> WallpaperRecord? {
        let values = try queryPayloads(
            "SELECT payload FROM wallpapers WHERE id = ?",
            binds: { statement in self.bind(id, at: 1, to: statement) },
            as: WallpaperRecord.self)
        return values.first
    }

    func save(_ playlist: PlaylistRecord) throws {
        try bootstrap()
        let payload = try encoder.encode(playlist)
        let sql = """
            INSERT INTO playlists(id, payload, name, modified_at) VALUES(?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET payload=excluded.payload, name=excluded.name,
                modified_at=excluded.modified_at
            """
        try withStatement(sql) { statement in
            bind(playlist.id.uuidString, at: 1, to: statement)
            bind(payload, at: 2, to: statement)
            bind(playlist.name, at: 3, to: statement)
            sqlite3_bind_double(statement, 4, Date().timeIntervalSince1970)
            try stepDone(statement)
        }
    }

    func deletePlaylist(id: UUID) throws {
        try withStatement("DELETE FROM playlists WHERE id = ?") { statement in
            bind(id.uuidString, at: 1, to: statement)
            try stepDone(statement)
        }
    }

    func savePlaybackSnapshot(_ snapshot: PlaybackSnapshot) throws {
        try bootstrap()
        let payload = try encoder.encode(snapshot)
        try withStatement(
            "INSERT INTO playback_snapshot(singleton, payload) VALUES(1, ?) ON CONFLICT(singleton) DO UPDATE SET payload=excluded.payload"
        ) { statement in
            bind(payload, at: 1, to: statement)
            try stepDone(statement)
        }
    }

    func playbackSnapshot() throws -> PlaybackSnapshot? {
        try queryPayloads(
            "SELECT payload FROM playback_snapshot WHERE singleton = 1",
            as: PlaybackSnapshot.self).first
    }

    func save(_ manifest: CompiledSceneManifest) throws {
        try bootstrap()
        let payload = try encoder.encode(manifest)
        try withStatement("""
            INSERT INTO compiled_scene_manifests(wallpaper_id, content_hash, payload, compiled_at)
            VALUES(?, ?, ?, ?)
            ON CONFLICT(wallpaper_id) DO UPDATE SET
                content_hash=excluded.content_hash,
                payload=excluded.payload,
                compiled_at=excluded.compiled_at
            """) { statement in
            bind(manifest.wallpaperID, at: 1, to: statement)
            bind(manifest.contentHash, at: 2, to: statement)
            bind(payload, at: 3, to: statement)
            sqlite3_bind_double(statement, 4, manifest.compiledAt.timeIntervalSince1970)
            try stepDone(statement)
        }
    }

    func compiledManifest(wallpaperID: String, contentHash: String) throws
        -> CompiledSceneManifest?
    {
        try queryPayloads(
            "SELECT payload FROM compiled_scene_manifests WHERE wallpaper_id = ? AND content_hash = ?",
            binds: { statement in
                self.bind(wallpaperID, at: 1, to: statement)
                self.bind(contentHash, at: 2, to: statement)
            },
            as: CompiledSceneManifest.self).first
    }

    func metadataValue(for key: String) throws -> String? {
        try openIfNeeded()
        var result: String?
        try withStatement("SELECT value FROM metadata WHERE key = ?") { statement in
            bind(key, at: 1, to: statement)
            if sqlite3_step(statement) == SQLITE_ROW,
                let pointer = sqlite3_column_text(statement, 0)
            {
                result = String(cString: pointer)
            }
        }
        return result
    }

    func setMetadataValue(_ value: String, for key: String) throws {
        try withStatement(
            "INSERT INTO metadata(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
        ) { statement in
            bind(key, at: 1, to: statement)
            bind(value, at: 2, to: statement)
            try stepDone(statement)
        }
    }

    nonisolated static func applicationSupportRoot() throws -> URL {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw WallpaperLibraryError.database("Application Support is unavailable")
        }
        let root = base.appendingPathComponent(applicationSupportFolderName, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func openIfNeeded() throws {
        guard database == nil else { return }
        let url = try databaseURL ?? Self.applicationSupportRoot().appendingPathComponent(Self.databaseFileName)
        var handle: OpaquePointer?
        guard sqlite3_open_v2(
            url.path,
            &handle,
            SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil) == SQLITE_OK
        else {
            let message = handle.flatMap { sqlite3_errmsg($0) }.map(String.init(cString:))
                ?? "Unable to open database"
            if let handle { sqlite3_close(handle) }
            throw WallpaperLibraryError.database(message)
        }
        database = handle
        try execute("PRAGMA journal_mode=WAL;")
        try execute("PRAGMA foreign_keys=ON;")
        try execute("PRAGMA busy_timeout=3000;")
    }

    private func execute(_ sql: String) throws {
        try openIfNeeded()
        var errorPointer: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &errorPointer) == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? currentError()
            sqlite3_free(errorPointer)
            throw WallpaperLibraryError.database(message)
        }
    }

    private func withStatement<T>(_ sql: String, operation: (OpaquePointer) throws -> T) throws -> T {
        try openIfNeeded()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
            let statement
        else {
            throw WallpaperLibraryError.database(currentError())
        }
        defer { sqlite3_finalize(statement) }
        return try operation(statement)
    }

    private func queryPayloads<T: Decodable>(
        _ sql: String,
        binds: ((OpaquePointer) -> Void)? = nil,
        as type: T.Type
    ) throws -> [T] {
        try withStatement(sql) { statement in
            binds?(statement)
            var values: [T] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let bytes = sqlite3_column_blob(statement, 0) else { continue }
                let count = Int(sqlite3_column_bytes(statement, 0))
                let data = Data(bytes: bytes, count: count)
                values.append(try decoder.decode(T.self, from: data))
            }
            return values
        }
    }

    private func bind(_ value: String, at index: Int32, to statement: OpaquePointer) {
        sqlite3_bind_text(statement, index, value, -1, sqliteTransient)
    }

    private func bind(_ value: Data, at index: Int32, to statement: OpaquePointer) {
        _ = value.withUnsafeBytes { buffer in
            sqlite3_bind_blob(statement, index, buffer.baseAddress, Int32(buffer.count), sqliteTransient)
        }
    }

    private func stepDone(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw WallpaperLibraryError.database(currentError())
        }
    }

    private func currentError() -> String {
        database.flatMap { sqlite3_errmsg($0) }.map(String.init(cString:)) ?? "Unknown SQLite error"
    }
}

actor WallpaperLibraryScanner {
    static let shared = WallpaperLibraryScanner()

    /// Hashes from earlier scans, dropped when a file's size or date changes. Wallpapers can be
    /// hundreds of megabytes, and the library is rescanned after every download.
    private var knownHashes: [String: String] = [:]

    private func signature(of urls: [URL]) -> String {
        urls.map { url in
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
            let date = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(url.path)|\(size)|\(date)"
        }.joined(separator: "\n")
    }

    func scan(roots: [URL], source: WallpaperSourceKind) async -> [WallpaperRecord] {
        let fileManager = FileManager.default
        var records: [WallpaperRecord] = []
        var visited = Set<String>()

        for root in roots {
            if Task.isCancelled { break }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory) else { continue }
            let candidates: [URL]
            if isDirectory.boolValue,
                fileManager.fileExists(atPath: root.appendingPathComponent("project.json").path)
            {
                candidates = [root]
            } else if isDirectory.boolValue {
                candidates = (try? fileManager.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles])) ?? []
            } else {
                candidates = [root]
            }

            for candidate in candidates {
                if Task.isCancelled { break }
                let key = candidate.standardizedFileURL.path
                guard visited.insert(key).inserted,
                    let record = makeRecord(at: candidate, source: source)
                else { continue }
                records.append(record)
            }
        }
        return records
    }

    // Keep unavailable records in storage so favorites and playlist references survive a restore.
    func availableRecords(_ records: [WallpaperRecord]) -> [WallpaperRecord] {
        records.filter { record in
            let url = BookmarkStore.resolve(forKey: record.bookmarkKey)
                ?? record.packagePath.map { URL(fileURLWithPath: $0) } ?? record.rootURL
            let didAccess = url.startAccessingSecurityScopedResource()
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
            return FileManager.default.fileExists(atPath: url.path)
                && (try? record.loadProject()) != nil
        }
    }

    func record(for url: URL, source: WallpaperSourceKind) throws -> WallpaperRecord {
        guard let record = makeRecord(at: url, source: source) else {
            throw WallpaperLibraryError.invalidProject(url)
        }
        return record
    }

    private func makeRecord(at url: URL, source: WallpaperSourceKind) -> WallpaperRecord? {
        let project: WallpaperProject
        do {
            if url.pathExtension.lowercased() == "pkg" {
                project = try WallpaperProjectLoader.loadProject(forPackage: url)
            } else {
                project = try WallpaperProjectLoader.loadProject(at: url)
            }
        } catch {
            return nil
        }

        let projectData = project.projectJSONURL.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
        let metadata = projectData.flatMap { try? JSONDecoder().decode(ProjectMetadata.self, from: $0) }
        let workshopID = project.rootURL.lastPathComponent.allSatisfy(\.isNumber)
            ? project.rootURL.lastPathComponent : nil
        let contentHash = makeContentHash(project: project, projectData: projectData)
        let compatibility: WallpaperCompatibility
        let compatibilityMessage: String?
        switch project.kind {
        case .scene, .preset:
            compatibility = .degraded
            compatibilityMessage = "Native scene rendering is available. Check the live preview for unsupported effects and renderer diagnostics."
        case .web, .video, .image:
            compatibility = .ready
            compatibilityMessage = nil
        case .unknown:
            compatibility = .failed
            compatibilityMessage = "This project does not contain a supported wallpaper entry point."
        }

        return WallpaperRecord(
            id: workshopID.map { "workshop:\($0)" } ?? "content:\(contentHash)",
            source: source,
            rootPath: project.rootURL.path,
            packagePath: project.packageURL?.path,
            title: project.title,
            author: metadata?.author,
            kind: project.kind,
            previewPath: project.previewURL?.path,
            workshopID: workshopID,
            contentHash: contentHash,
            compatibility: compatibility,
            compatibilityMessage: compatibilityMessage,
            isFavorite: false,
            dateAdded: Date(),
            lastPlayedAt: nil,
            ageRating: WallpaperAgeRating(projectValue: metadata?.contentrating))
    }

    private func makeContentHash(project: WallpaperProject, projectData: Data?) -> String {
        let key = signature(of: [project.projectJSONURL, project.packageURL, project.playableFileURL]
            .compactMap { $0 })
        if let known = knownHashes[key] { return known }
        var hasher = SHA256()
        if let projectData { hasher.update(data: projectData) }
        for url in [project.packageURL, project.playableFileURL].compactMap({ $0 }) {
            if let contents = try? Data(contentsOf: url, options: .mappedIfSafe) {
                hasher.update(data: contents)
            } else if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) {
                if let size = attributes[.size] as? NSNumber {
                    hasher.update(data: Data(size.stringValue.utf8))
                }
                if let date = attributes[.modificationDate] as? Date {
                    hasher.update(data: Data(String(date.timeIntervalSince1970).utf8))
                }
            }
        }
        let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        knownHashes[key] = hash
        return hash
    }
}

@MainActor
final class WallpaperLibraryModel: ObservableObject {
    @Published private(set) var wallpapers: [WallpaperRecord] = []
    @Published private(set) var playlists: [PlaylistRecord] = []
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?

    static let shared = WallpaperLibraryModel()

    private let store = WallpaperLibraryStore.shared
    private var loadTask: Task<Void, Never>?

    func load(roots: [URL]? = nil) {
        loadTask?.cancel()
        isLoading = true
        loadTask = Task {
            do {
                try await store.bootstrap()
                // Scanning hashes every wallpaper, so show what was saved last time first.
                if wallpapers.isEmpty {
                    let saved = try await store.snapshot()
                    let available = await WallpaperLibraryScanner.shared.availableRecords(saved.wallpapers)
                    guard !Task.isCancelled else { return }
                    wallpapers = available
                    playlists = saved.playlists
                }
                let records = await WallpaperLibraryScanner.shared.scan(roots: roots ?? [], source: .steamWorkshop)
                for record in records {
                    guard !Task.isCancelled else { return }
                    try await store.saveScanned(record)
                }
                let snapshot = try await store.snapshot()
                let available = await WallpaperLibraryScanner.shared.availableRecords(snapshot.wallpapers)
                guard !Task.isCancelled else { return }
                wallpapers = available
                playlists = snapshot.playlists
                errorMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }

    func importWallpaper(at url: URL, source: WallpaperSourceKind = .localProject) async throws {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        let record = try await WallpaperLibraryScanner.shared.record(for: url, source: source)
        BookmarkStore.save(url: url, forKey: record.bookmarkKey)
        try await store.saveScanned(record)
        load()
    }

    func synchronize(roots: [URL]) async {
        load(roots: roots)
        await loadTask?.value
    }

    func setFavorite(_ record: WallpaperRecord, value: Bool) {
        Task {
            try? await store.setFavorite(id: record.id, isFavorite: value)
            load()
        }
    }

    func markPlayed(_ record: WallpaperRecord) {
        Task {
            try? await store.markPlayed(id: record.id)
            load()
        }
    }

    func save(_ playlist: PlaylistRecord) {
        Task {
            do {
                try await store.save(playlist)
                load()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func deletePlaylist(_ playlist: PlaylistRecord) {
        Task {
            try? await store.deletePlaylist(id: playlist.id)
            load()
        }
    }
}

private nonisolated(unsafe) let sqliteTransient = unsafeBitCast(
    -1, to: sqlite3_destructor_type.self)
