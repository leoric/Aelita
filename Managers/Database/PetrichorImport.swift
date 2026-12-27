//
// PetrichorImport
//
// Brings a Petrichor library into Aelita. Aelita's schema grew out of Petrichor's, so the
// whole database is taken over and upgraded by the usual migrations. That keeps folders,
// tracks, playlists, ratings, play counts, favorites, pins, radio stations and merges.
//
// The import happens in two steps. `stage` and `finish` prepare an upgraded copy while the
// app runs, and `applyPending` puts it in place at the next launch, before anything has
// read the old library. Petrichor's own files are only ever read.
//

import Foundation
import GRDB

enum PetrichorImport {
    static let pendingFilename = "petrichor-import-pending.db"
    static let backupFilename = "library-before-import.db"
    private static let stagingFilename = "petrichor-import-staging.db"

    /// Identifiers that v13 absorbed; pre-release Petrichor databases may still list them.
    private static let mergedMigrations = [
        "v13_add_discover_indices", "v14_add_internet_radio", "v15_pin_default_categories"
    ]

    enum Failure: LocalizedError {
        case noLibrary
        case newerLibrary

        var errorDescription: String? {
            switch self {
            case .noLibrary:
                return String(localized: "No Petrichor library was found in the selected folder.")
            case .newerLibrary:
                return String(localized: "This library was made by a version of Petrichor that Aelita can't read yet.")
            }
        }
    }

    static func databaseURL(in folder: URL) -> URL? {
        ["petrichor.db", "petrichor-debug.db"]
            .map { folder.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Copies the Petrichor database and upgrades the copy to Aelita's schema.
    /// - Returns: The upgraded copy, to be passed to `finish`.
    static func stage(from source: URL, into appDirectory: URL) throws -> URL {
        let fileManager = FileManager.default
        let workDirectory = fileManager.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: workDirectory) }

        // The write-ahead log holds whatever hasn't reached the main file yet.
        let copy = workDirectory.appendingPathComponent("library.db")
        try fileManager.copyItem(at: source, to: copy)
        let log = URL(fileURLWithPath: source.path + "-wal")
        if fileManager.fileExists(atPath: log.path) {
            try fileManager.copyItem(at: log, to: URL(fileURLWithPath: copy.path + "-wal"))
        }

        let queue = try DatabaseQueue(path: copy.path)
        try validate(queue)
        try DatabaseMigrator.migrate(queue)
        try makeSelfContained(queue)

        let staged = appDirectory.appendingPathComponent(stagingFilename)
        removeDatabase(at: staged)
        try fileManager.moveItem(at: copy, to: staged)
        return staged
    }

    static func folderPaths(in staged: URL) throws -> [String] {
        let queue = try DatabaseQueue(path: staged.path)
        defer { try? queue.close() }
        return try queue.read { db in
            try String.fetchAll(db, sql: "SELECT path FROM folders ORDER BY path")
        }
    }

    /// Stores Aelita's own folder bookmarks and queues the copy for the next launch.
    /// Petrichor's bookmarks only work inside Petrichor's sandbox, so all of them are replaced.
    static func finish(staged: URL, bookmarks: [String: Data], appDirectory: URL) throws {
        let queue = try DatabaseQueue(path: staged.path)
        try queue.write { db in
            try db.execute(sql: "UPDATE folders SET bookmark_data = NULL")
            for (path, bookmark) in bookmarks {
                try db.execute(
                    sql: "UPDATE folders SET bookmark_data = ? WHERE path = ?",
                    arguments: [bookmark, path]
                )
            }
        }
        try queue.close()

        let pending = appDirectory.appendingPathComponent(pendingFilename)
        removeDatabase(at: pending)
        try FileManager.default.moveItem(at: staged, to: pending)
    }

    static func discardPending(in appDirectory: URL) {
        removeDatabase(at: appDirectory.appendingPathComponent(pendingFilename))
        removeDatabase(at: appDirectory.appendingPathComponent(stagingFilename))
    }

    /// Replaces the library at `databaseURL` with a queued import, keeping the old one as a
    /// backup. Must run before the library is opened.
    /// - Returns: Whether an import was applied.
    static func applyPending(to databaseURL: URL, appDirectory: URL) throws -> Bool {
        let fileManager = FileManager.default
        let pending = appDirectory.appendingPathComponent(pendingFilename)
        guard fileManager.fileExists(atPath: pending.path) else { return false }

        let backup = appDirectory.appendingPathComponent(backupFilename)
        let hasLibrary = fileManager.fileExists(atPath: databaseURL.path)
        if hasLibrary {
            // Folds the write-ahead log in, so that the backup is one complete file.
            try makeSelfContained(DatabaseQueue(path: databaseURL.path))
            removeDatabase(at: backup)
            try fileManager.moveItem(at: databaseURL, to: backup)
        }

        do {
            removeDatabase(at: databaseURL)
            try fileManager.moveItem(at: pending, to: databaseURL)
        } catch {
            if hasLibrary {
                try? fileManager.moveItem(at: backup, to: databaseURL)
            }
            throw error
        }
        return true
    }

    /// Forgets saved state that refers to tracks of the replaced library by ID.
    static func clearReplacedLibraryState(appDirectory: URL, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: LibraryManager.discoverCacheKey)
        defaults.removeObject(forKey: "LastScanDate")
        try? FileManager.default.removeItem(at: appDirectory.appendingPathComponent("playback-session.plist"))
    }

    private static func validate(_ queue: DatabaseQueue) throws {
        try queue.read { db in
            guard try db.tableExists("tracks"), try db.tableExists("folders") else {
                throw Failure.noLibrary
            }
            guard try db.tableExists("grdb_migrations") else { return }

            let known = Set(DatabaseMigrator.setupMigrator().migrations + mergedMigrations)
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations")
            guard known.isSuperset(of: applied) else { throw Failure.newerLibrary }
        }
    }

    private static func makeSelfContained(_ queue: DatabaseQueue) throws {
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA journal_mode = DELETE")
        }
        try queue.close()
    }

    private static func removeDatabase(at url: URL) {
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }
}
