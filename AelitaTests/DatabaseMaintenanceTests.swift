import Foundation
import GRDB
import Testing
@testable import Aelita

private let albumArtistBackfill = "v12_background_backfill_album_artists"
private let artworkVacuum = "v17_background_vacuum_after_artwork_dedup"

/// Replaces whatever migrations a fresh database was seeded with, so a test controls exactly
/// what is pending.
private func setMigrations(
    _ library: TestLibrary,
    _ rows: [(id: String, resumable: Bool, progress: String?)]
) throws {
    try library.queue.write { db in
        try db.execute(sql: "DELETE FROM background_migrations")
        for row in rows {
            try db.execute(
                sql: "INSERT INTO background_migrations (identifier, progress, resumable) VALUES (?, ?, ?)",
                arguments: [row.id, row.progress, row.resumable]
            )
        }
    }
}

private func migrationState(_ library: TestLibrary, _ id: String) throws -> (completed: Bool, progress: String?)? {
    try library.queue.read { db -> (completed: Bool, progress: String?)? in
        let sql = "SELECT completed_at, progress FROM background_migrations WHERE identifier = ?"
        guard let row = try Row.fetchOne(db, sql: sql, arguments: [id]) else { return nil }
        let completedAt: Date? = row["completed_at"]
        let progress: String? = row["progress"]
        return (completedAt != nil, progress)
    }
}

private func pendingMigrationCount(_ library: TestLibrary) throws -> Int {
    try library.queue.read { db in
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM background_migrations WHERE completed_at IS NULL") ?? 0
    }
}

private func trackCount(_ library: TestLibrary) throws -> Int {
    try library.queue.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tracks") ?? -1 }
}

private func albumArtistLinks(_ library: TestLibrary) throws -> [String] {
    try library.queue.read { db in
        try String.fetchAll(
            db,
            sql: """
                SELECT t.title || ':' || ar.name
                FROM track_artists ta
                JOIN tracks t ON t.id = ta.track_id
                JOIN artists ar ON ar.id = ta.artist_id
                WHERE ta.role = 'album_artist'
                ORDER BY t.title
                """
        )
    }
}

extension SharedState {
    @Suite("Background migrations and maintenance")
    struct DatabaseMaintenanceTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        // MARK: Which migrations run

        @Test("a library with no tracks skips every pending migration and marks it done")
        func emptyLibrarySkips() async throws {
            let library = try TestLibrary()
            try setMigrations(library, [(albumArtistBackfill, true, nil), (artworkVacuum, true, nil), ("other", true, nil)])

            let didWork = await library.manager.runPendingBackgroundMigrations()

            #expect(!didWork)
            #expect(try pendingMigrationCount(library) == 0)
        }

        @Test("with nothing pending nothing runs")
        func nothingPending() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1")
            try setMigrations(library, [])

            #expect(await library.manager.runPendingBackgroundMigrations() == false)
        }

        @Test("completed migrations are not run again")
        func completedNotRerun() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1")
            try setMigrations(library, [(albumArtistBackfill, true, nil)])
            library.manager.completeBackgroundMigration(albumArtistBackfill)

            #expect(await library.manager.runPendingBackgroundMigrations() == false)
            #expect(try albumArtistLinks(library).isEmpty)
        }

        @Test("an unknown migration is left pending")
        func unknownMigration() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1")
            try setMigrations(library, [("v99_from_the_future", true, nil)])

            let didWork = await library.manager.runPendingBackgroundMigrations()

            #expect(didWork)
            #expect(try migrationState(library, "v99_from_the_future")?.completed == false)
        }

        // MARK: Album-artist backfill

        @Test("the backfill links the album artist, falling back to the track artist")
        func backfillLinks() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1", artist: "Solo")
            try library.addTrack("T2", artist: "Solo", albumArtist: "Boss")
            try library.addTrack("T3", artist: "Unknown Artist")
            try setMigrations(library, [(albumArtistBackfill, true, nil)])

            let didWork = await library.manager.runPendingBackgroundMigrations()

            #expect(didWork)
            #expect(try albumArtistLinks(library) == ["T1:Solo", "T2:Boss"])
            #expect(try migrationState(library, albumArtistBackfill)?.completed == true)
            #expect(try migrationState(library, albumArtistBackfill)?.progress == nil)
        }

        @Test("the backfill resumes from its saved offset")
        func backfillResumes() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1", artist: "Solo")
            try library.addTrack("T2", artist: "Solo")
            try library.addTrack("T3", artist: "Solo")
            try setMigrations(library, [(albumArtistBackfill, true, #"{"offset":2}"#)])

            await library.manager.runPendingBackgroundMigrations()

            // The first two tracks were handled by the interrupted run, so only the third is new.
            #expect(try albumArtistLinks(library) == ["T3:Solo"])
            #expect(try migrationState(library, albumArtistBackfill)?.completed == true)
        }

        @Test("the backfill ignores progress it cannot read")
        func backfillBadProgress() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1", artist: "Solo")
            try setMigrations(library, [(albumArtistBackfill, true, "not json")])

            await library.manager.runPendingBackgroundMigrations()

            #expect(try albumArtistLinks(library) == ["T1:Solo"])
        }

        @Test("the backfill never duplicates a link that is already there")
        func backfillIsIdempotent() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1", artist: "Solo")
            try setMigrations(library, [(albumArtistBackfill, true, nil)])
            await library.manager.runPendingBackgroundMigrations()

            try setMigrations(library, [(albumArtistBackfill, true, nil)])
            await library.manager.runPendingBackgroundMigrations()

            #expect(try albumArtistLinks(library) == ["T1:Solo"])
        }

        // MARK: Vacuum

        @Test("the post-deduplication vacuum completes its migration")
        func vacuumMigration() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1")
            try setMigrations(library, [(artworkVacuum, true, nil)])

            let didWork = await library.manager.runPendingBackgroundMigrations()

            #expect(didWork)
            #expect(try migrationState(library, artworkVacuum)?.completed == true)
        }

        // MARK: Migration state

        @Test("progress is saved against its migration and cleared on completion")
        func progressAndCompletion() throws {
            let library = try TestLibrary()
            try setMigrations(library, [("one", true, nil), ("two", true, nil)])

            library.manager.updateMigrationProgress("one", progress: #"{"offset":10}"#)
            #expect(try migrationState(library, "one")?.progress == #"{"offset":10}"#)
            #expect(try migrationState(library, "two")?.progress == nil)

            library.manager.completeBackgroundMigration("one")
            let state = try migrationState(library, "one")
            let done = try #require(state)
            #expect(done.completed)
            #expect(done.progress == nil)
            #expect(try migrationState(library, "two")?.completed == false)
        }

        @Test("updating a migration that does not exist changes nothing")
        func unknownMigrationUpdates() throws {
            let library = try TestLibrary()
            try setMigrations(library, [("one", true, nil)])

            library.manager.updateMigrationProgress("ghost", progress: "x")
            library.manager.completeBackgroundMigration("ghost")

            #expect(try migrationState(library, "ghost") == nil)
            #expect(try migrationState(library, "one")?.completed == false)
        }

        @Test("the pending migration decides whether it can be resumed, and none means yes")
        func resumable() throws {
            let library = try TestLibrary()

            try setMigrations(library, [])
            #expect(library.manager.isActiveBackgroundMigrationResumable())

            try setMigrations(library, [("heavy", false, nil)])
            #expect(!library.manager.isActiveBackgroundMigrationResumable())

            library.manager.completeBackgroundMigration("heavy")
            #expect(library.manager.isActiveBackgroundMigrationResumable())

            try setMigrations(library, [("light", true, nil)])
            #expect(library.manager.isActiveBackgroundMigrationResumable())
        }

        // MARK: Reset and maintenance

        @Test("resetting empties the library and leaves nothing for the background migrations to do")
        func reset() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1")
            try library.addTrack("T2")
            #expect(library.manager.getAllFolders().count == 1)

            try library.manager.resetDatabase()

            let remaining = try trackCount(library)
            #expect(remaining == 0)
            #expect(library.manager.getAllFolders().isEmpty)
            #expect(try pendingMigrationCount(library) == 0)
            #expect(await library.manager.runPendingBackgroundMigrations() == false)
        }

        @Test("a cover stored after a reset doesn't reuse an earlier cache identity")
        func resetChangesArtworkIdentity() throws {
            let library = try TestLibrary()
            func store(_ data: Data) throws -> ArtworkReference {
                try library.queue.write { db in _ = try ArtworkStore.intern(data, in: db) }
                return try #require(library.manager.artworkReference(for: data))
            }

            let before = try store(Data([1]))
            try library.manager.resetDatabase()
            let after = try store(Data([2]))

            #expect(after.id == before.id)
            #expect(after.identity != before.identity)
        }

        @Test("vacuum, analyze and checkpoint leave the data alone")
        func maintenance() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1")
            try library.addTrack("T2")

            try await library.manager.vacuumDatabase()
            try await library.manager.analyzeDatabase()
            library.manager.checkpoint()

            let count = try trackCount(library)
            #expect(count == 2)
        }

        @Test("an in-memory database has no file size")
        func databaseSize() throws {
            let library = try TestLibrary()
            #expect(library.manager.getDatabaseSize() == nil)
        }
    }
}

// MARK: - Small helpers defined next to the database manager

@Suite("Database helpers")
struct DatabaseHelperTests {
    @Test("arrays split into chunks, the last one holding the remainder")
    func chunked() {
        #expect([1, 2, 3, 4, 5].chunked(into: 2) == [[1, 2], [3, 4], [5]])
        #expect([1, 2, 3, 4].chunked(into: 2) == [[1, 2], [3, 4]])
        #expect([1, 2, 3].chunked(into: 10) == [[1, 2, 3]])
        #expect([Int]().chunked(into: 3).isEmpty)
    }

    @Test("duplicates are removed keeping the first of each")
    func removingDuplicates() {
        #expect([3, 1, 3, 2, 1].removingDuplicates() == [3, 1, 2])
        #expect(["a", "A", "a"].removingDuplicates() == ["a", "A"])
        #expect([Int]().removingDuplicates().isEmpty)
    }

    @Test("blank strings have no value, others are returned untouched")
    func nilIfEmpty() {
        #expect("".nilIfEmpty == nil)
        #expect("  \n\t".nilIfEmpty == nil)
        #expect(" kept ".nilIfEmpty == " kept ")
    }

    @Test("database errors describe themselves")
    func errorDescriptions() {
        #expect(DatabaseError.invalidTrackId.localizedDescription == "Invalid track ID")
        #expect(DatabaseError.invalidFolderId.localizedDescription == "Invalid folder ID")
        #expect(DatabaseError.updateFailed.localizedDescription == "Failed to update database")
        #expect(DatabaseError.migrationFailed("v3").localizedDescription == "Migration failed: v3")
        #expect(DatabaseError.scanFailed("disk").localizedDescription == "Scan failed: disk")
    }
}
