//
// DatabaseManager class
//
// This class handles all the Database operations done by the app, note that this file only
// contains core methods, the domain-specific logic is spread across extension files within this
// directory where each file is prefixed with `DM`.
//

import Foundation
import GRDB

class DatabaseManager: ObservableObject {
    // MARK: - Properties
    @Published var isScanning: Bool = false
    /// Folder refreshes currently in flight. `isScanning` stays true until the last one ends.
    var activeFolderRefreshes = 0
    @Published var scanStatusMessage: String = ""

    /// A `DatabasePool` in the app, a `DatabaseQueue` in tests. Only writes are serialized: a
    /// `read` sees the last committed state and does not wait for a write in progress.
    let dbQueue: any DatabaseWriter
    let fileSync: MetadataSyncService
    let releaseTypeCache = ReleaseTypeCache()
    private let dbPath: String
    private var lastStatusUpdateTime: Date = .distantPast
    private let statusUpdateInterval: TimeInterval = 0.5

    // MARK: - Initialization

    /// Opens the library so that reads run concurrently with each other and with the one writer.
    static func makePool(path: String) throws -> DatabasePool {
        var config = Configuration()
        config.busyMode = .timeout(5)
        // Runs for the writer and for every read-only connection, so each SQL function the
        // app uses has to be added here. The pool turns on WAL itself.
        config.prepareDatabase { db in
            let regexp = DatabaseFunction("regexp", argumentCount: 2, pure: true) { values in
                guard let pattern = String.fromDatabaseValue(values[0]),
                      let value = String.fromDatabaseValue(values[1]) else {
                    return false
                }
                return SmartPlaylistRegex.matches(value, pattern: pattern)
            }
            db.add(function: regexp)
            DatabaseManager.registerSearchFunction(in: db)
        }
        return try DatabasePool(path: path, configuration: config)
    }

    /// The folder in Application Support that holds the database, created if needed.
    static func appDirectory() throws -> URL {
        let appSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        // Use bundle identifier as the folder name
        let bundleID = Bundle.main.bundleIdentifier ?? About.bundleIdentifier
        let directory = appSupport.appendingPathComponent(bundleID, isDirectory: true)

        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true,
                                                attributes: nil)
        return directory
    }

    init() throws {
        // Create database in app support directory
        let appDirectory = try Self.appDirectory()
        let bundleID = appDirectory.lastPathComponent

        // Pre-rename filenames, kept so existing libraries still open.
        let dbFilename = bundleID.hasSuffix(".debug") ? "aelita-debug.db" : "aelita.db"
        dbPath = appDirectory.appendingPathComponent(dbFilename).path

        // A queued Petrichor import has to be in place before the library is opened.
        do {
            if try PetrichorImport.applyPending(to: URL(fileURLWithPath: dbPath), appDirectory: appDirectory) {
                PetrichorImport.clearReplacedLibraryState(appDirectory: appDirectory)
                Logger.info("Imported the Petrichor library")
            }
        } catch {
            Logger.error("Failed to apply the Petrichor import: \(error)")
        }

        dbQueue = try Self.makePool(path: dbPath)
        fileSync = MetadataSyncService(dbQueue: dbQueue)

        // Use migration system for both new and existing databases
        try DatabaseMigrator.migrate(dbQueue)
        dbQueue.add(transactionObserver: releaseTypeCache)
        prunePlayHistory()
    }

    /// Wraps an existing connection (for example an in-memory queue) and brings its schema up to date.
    /// Used by tests so they never touch the user's real library database.
    init(dbQueue: any DatabaseWriter) throws {
        self.dbQueue = dbQueue
        self.fileSync = MetadataSyncService(dbQueue: dbQueue)
        self.dbPath = dbQueue.path
        try DatabaseMigrator.migrate(dbQueue)
        dbQueue.add(transactionObserver: releaseTypeCache)
    }

    // MARK: - Database Maintenance

    func checkpoint() {
        do {
            // A barrier waits for running reads, which would otherwise block the truncation.
            try dbQueue.barrierWriteWithoutTransaction { db in
                try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            }
            Logger.info("WAL checkpoint completed")
        } catch {
            Logger.error("WAL checkpoint failed: \(error)")
        }
    }

    // MARK: - Helper Methods

    internal func updateScanStatus(_ message: String) {
        let now = Date()
        guard now.timeIntervalSince(lastStatusUpdateTime) >= statusUpdateInterval else { return }
        lastStatusUpdateTime = now

        Task { @MainActor in
            self.scanStatusMessage = message
        }
    }

    /// Clean up database file and recreate schema
    /// Warning: This will delete all data!
    func resetDatabase() throws {
        Task { @MainActor in
            self.isScanning = false
            self.scanStatusMessage = ""
        }

        // Erase the database
        try dbQueue.erase()
        // Erasing replaces the content without notifying transaction observers.
        releaseTypeCache.invalidate()
        ArtworkReference.invalidateIdentities()

        // Re-run migrations on the fresh database
        try DatabaseMigrator.migrate(dbQueue)

        // Re-running migrations re-seeds the one-time background "optimization" jobs
        // as pending, but this fresh DB is at the latest schema and anything scanned
        // later is already ingested in optimized form. Mark them complete so a
        // reset -> add-folders flow skips a pointless "Optimizing Library..." pass.
        try dbQueue.write { db in
            try db.execute(
                sql: "UPDATE background_migrations SET completed_at = ?, progress = NULL WHERE completed_at IS NULL",
                arguments: [Date()]
            )
        }

        Logger.info("Database reset completed")
    }

    /// Get database file size in bytes
    func getDatabaseSize() -> Int64? {
        let fileManager = FileManager.default
        do {
            let attributes = try fileManager.attributesOfItem(atPath: dbPath)
            return attributes[.size] as? Int64
        } catch {
            Logger.error("Failed to get database size: \(error)")
            return nil
        }
    }

    /// Vacuum the database to reclaim space
    func vacuumDatabase() async throws {
        try await dbQueue.writeWithoutTransaction { db in
            try db.execute(sql: "VACUUM")
        }
        Logger.info("Database vacuum completed")
    }

    /// Analyze the database to update statistics
    func analyzeDatabase() async throws {
        try await dbQueue.writeWithoutTransaction { db in
            try db.execute(sql: "ANALYZE")
        }
        Logger.info("Database analyze completed")
    }
}

// MARK: - Local Enums

enum TrackProcessResult {
    case new(FullTrack, TrackMetadata)
    case update(FullTrack, TrackMetadata)
    case skipped
}

enum DatabaseError: Error {
    case invalidTrackId
    case invalidFolderId
    case updateFailed
    case migrationFailed(String)
    case scanFailed(String)

    var localizedDescription: String {
        switch self {
        case .invalidTrackId:
            return "Invalid track ID"
        case .invalidFolderId:
            return "Invalid folder ID"
        case .updateFailed:
            return "Failed to update database"
        case .migrationFailed(let message):
            return "Migration failed: \(message)"
        case .scanFailed(let message):
            return "Scan failed: \(message)"
        }
    }
}

// MARK: - Array Extension

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map {
            Array(self[$0 ..< Swift.min($0 + size, count)])
        }
    }
}

extension Array where Element: Hashable {
    func removingDuplicates() -> [Element] {
        var seen = Set<Element>()
        return self.filter { element in
            guard !seen.contains(element) else { return false }
            seen.insert(element)
            return true
        }
    }
}

// MARK: - String Extension

extension String {
    var nilIfEmpty: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}
