import GRDB
import XCTest
@testable import Aelita

/// Runs the service against a database built by the app's real migrations.
final class MetadataSyncServiceTests: TemporaryDirectoryTestCase {
    private struct Stored: Equatable {
        var rating: Int
        var playCount: Int
        var isFavorite: Bool
        var isPending: Bool
    }

    private var queue: DatabaseQueue!
    private var service: MetadataSyncService!
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUpWithError() throws {
        try super.setUpWithError()
        // A private suite, so the tests never touch the app's settings.
        suiteName = "AelitaTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        queue = try DatabaseQueue(path: directory.appendingPathComponent("test.db").path)
        try Aelita.DatabaseMigrator.migrate(queue)
        service = MetadataSyncService(dbQueue: queue, defaults: defaults)
    }

    override func tearDown() async throws {
        await service?.finishScheduledWrites()
        try await super.tearDown()
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        service = nil
        queue = nil
        try super.tearDownWithError()
    }

    /// Makes a change and waits until its file write has been attempted.
    private func change(_ change: StatsChange, trackId: Int64) async throws {
        try await service.change(change, trackId: trackId)
        await service.finishScheduledWrites()
    }

    private func setWriting(_ enabled: Bool) {
        defaults.set(enabled, forKey: MetadataSyncService.writeKey)
    }

    private func setPolicy(_ policy: ConflictPolicy) {
        defaults.set(policy.rawValue, forKey: MetadataSyncService.policyKey)
    }

    private func addTrack(_ url: URL) throws -> Int64 {
        try queue.write { db in
            let now = Date()
            try db.execute(
                sql: "INSERT INTO folders (name, path, date_added, date_updated) VALUES (?, ?, ?, ?)",
                arguments: ["test", url.path + "-folder", now, now]
            )
            try db.execute(
                sql: "INSERT INTO tracks (folder_id, path, filename, date_added) VALUES (?, ?, ?, ?)",
                arguments: [db.lastInsertedRowID, url.path, url.lastPathComponent, now]
            )
            return db.lastInsertedRowID
        }
    }

    private func stored(_ id: Int64) throws -> Stored {
        try queue.read { db in
            let row = try XCTUnwrap(Row.fetchOne(
                db,
                sql: "SELECT rating, play_count, is_favorite FROM tracks WHERE id = ?",
                arguments: [id]
            ))
            let pending = try Bool.fetchOne(
                db,
                sql: "SELECT pending FROM track_file_sync WHERE track_id = ?",
                arguments: [id]
            )
            return Stored(
                rating: row["rating"] ?? 0,
                playCount: row["play_count"],
                isFavorite: row["is_favorite"],
                isPending: pending ?? false
            )
        }
    }

    /// A track whose file already carries statistics, imported into the library.
    private func importedTrack(_ fixture: Fixture) async throws -> (url: URL, id: Int64) {
        let url = try makeFile(fixture)
        try TagWriter.applyStats(TrackStats(rating: 3, playCount: 10, isFavorite: true), to: url)
        let id = try addTrack(url)
        await service.reconcile(urls: [url])
        return (url, id)
    }

    func testImportsFromFile() async throws {
        for fixture in Fixture.allCases {
            let track = try await importedTrack(fixture)
            XCTAssertEqual(
                try stored(track.id),
                Stored(rating: 3, playCount: 10, isFavorite: true, isPending: false),
                "\(fixture)"
            )
        }
    }

    func testAppChangesReachFile() async throws {
        for fixture in Fixture.allCases {
            let track = try await importedTrack(fixture)
            try await change(.rating(5), trackId: track.id)
            try await change(.played(Date()), trackId: track.id)
            try await change(.favorite(false), trackId: track.id)
            await service.flushPending()

            let file = try TagWriter.loadStats(from: track.url)
            XCTAssertEqual(file.rating, 5, "\(fixture)")
            XCTAssertEqual(file.playCount, 11, "\(fixture)")
            XCTAssertEqual(file.isFavorite, false, "\(fixture)")
            XCTAssertNotNil(file.lastPlayed, "\(fixture)")
            XCTAssertFalse(try stored(track.id).isPending, "\(fixture)")
            try assertAudioIntact(track.url, fixture)
        }
    }

    func testExternalChangesReachLibrary() async throws {
        let track = try await importedTrack(.flac)
        try TagWriter.applyStats(TrackStats(rating: 2, playCount: 13, isFavorite: false), to: track.url)
        await service.reconcile(urls: [track.url])

        XCTAssertEqual(try stored(track.id), Stored(rating: 2, playCount: 13, isFavorite: false, isPending: false))
    }

    func testChangesMadeWithWritingOffStayPending() async throws {
        let track = try await importedTrack(.m4a)
        setWriting(false)
        try await change(.rating(4), trackId: track.id)
        await service.reconcile(urls: [track.url])

        XCTAssertEqual(try stored(track.id), Stored(rating: 4, playCount: 10, isFavorite: true, isPending: true))
        XCTAssertEqual(try TagWriter.loadStats(from: track.url).rating, 3)

        setWriting(true)
        await service.flushPending()
        XCTAssertEqual(try TagWriter.loadStats(from: track.url).rating, 4)
        XCTAssertFalse(try stored(track.id).isPending)
    }

    func testConflictKeepsLibraryAndAddsPlays() async throws {
        let track = try await importedTrack(.mp3)
        setWriting(false)
        try await change(.rating(4), trackId: track.id)
        try await change(.played(Date()), trackId: track.id)
        try TagWriter.applyStats(TrackStats(rating: 1, playCount: 12), to: track.url)

        setWriting(true)
        await service.flushPending()

        XCTAssertEqual(try stored(track.id), Stored(rating: 4, playCount: 13, isFavorite: true, isPending: false))
        let file = try TagWriter.loadStats(from: track.url)
        XCTAssertEqual(file.rating, 4)
        XCTAssertEqual(file.playCount, 13)
    }

    func testConflictCanKeepFile() async throws {
        let track = try await importedTrack(.flac)
        setPolicy(.file)
        setWriting(false)
        try await change(.rating(5), trackId: track.id)
        try TagWriter.applyStats(TrackStats(rating: 1), to: track.url)

        setWriting(true)
        await service.flushPending()

        XCTAssertEqual(try stored(track.id).rating, 1)
        XCTAssertEqual(try TagWriter.loadStats(from: track.url).rating, 1)
    }

    func testFileWithOutdatedValueIsBroughtUpToDate() async throws {
        for fixture in Fixture.allCases {
            let track = try await importedTrack(fixture)
            // Another tool resets the play count; plays are never lost, so the library keeps 10.
            try TagWriter.applyStats(TrackStats(playCount: 4), to: track.url)
            await service.reconcile(urls: [track.url])

            XCTAssertEqual(try stored(track.id).playCount, 10, "\(fixture)")
            XCTAssertEqual(try TagWriter.loadStats(from: track.url).playCount, 10, "\(fixture)")
            XCTAssertFalse(try stored(track.id).isPending, "\(fixture)")
        }
    }

    func testClearedRatingStaysCleared() async throws {
        for fixture in Fixture.allCases {
            let track = try await importedTrack(fixture)
            try await change(.rating(0), trackId: track.id)
            await service.flushPending()
            await service.reconcile(urls: [track.url])

            XCTAssertEqual(try stored(track.id).rating, 0, "\(fixture)")
            XCTAssertNil(try TagWriter.loadStats(from: track.url).rating, "\(fixture)")
        }
    }

    func testUnreachableFileIsWrittenLater() async throws {
        let track = try await importedTrack(.flac)
        let away = track.url.appendingPathExtension("away")
        try FileManager.default.moveItem(at: track.url, to: away)

        try await change(.rating(2), trackId: track.id)
        await service.flushPending()
        XCTAssertEqual(try stored(track.id), Stored(rating: 2, playCount: 10, isFavorite: true, isPending: true))

        try FileManager.default.moveItem(at: away, to: track.url)
        await service.flushPending()
        XCTAssertEqual(try TagWriter.loadStats(from: track.url).rating, 2)
        XCTAssertFalse(try stored(track.id).isPending)
    }

    func testReconcilesManyFilesAtOnce() async throws {
        var tracks: [(url: URL, id: Int64)] = []
        for (index, fixture) in Fixture.allCases.enumerated() {
            let url = try makeFile(fixture)
            try TagWriter.applyStats(TrackStats(rating: 3, playCount: 10 + index, isFavorite: true), to: url)
            tracks.append((url, try addTrack(url)))
        }
        await service.reconcile(urls: tracks.map(\.url))

        for (index, track) in tracks.enumerated() {
            XCTAssertEqual(
                try stored(track.id),
                Stored(rating: 3, playCount: 10 + index, isFavorite: true, isPending: false)
            )
        }
    }

    func testUnchangedFilesAreLeftAloneWhenReconcilingManyAtOnce() async throws {
        var tracks: [(url: URL, id: Int64)] = []
        for fixture in Fixture.allCases {
            tracks.append(try await importedTrack(fixture))
        }
        // One file changes elsewhere; the rest stay as they are.
        try TagWriter.applyStats(TrackStats(playCount: 25), to: tracks[0].url)
        await service.reconcile(urls: tracks.map(\.url))

        XCTAssertEqual(try stored(tracks[0].id).playCount, 25)
        for track in tracks.dropFirst() {
            XCTAssertEqual(try stored(track.id), Stored(rating: 3, playCount: 10, isFavorite: true, isPending: false))
        }
    }

    func testFlushPendingWritesManyFiles() async throws {
        var tracks: [(url: URL, id: Int64)] = []
        for fixture in Fixture.allCases {
            tracks.append(try await importedTrack(fixture))
        }
        setWriting(false)
        for track in tracks {
            try await change(.rating(5), trackId: track.id)
        }

        setWriting(true)
        await service.flushPending()

        for track in tracks {
            XCTAssertEqual(try TagWriter.loadStats(from: track.url).rating, 5)
            XCTAssertFalse(try stored(track.id).isPending)
        }
    }

    func testForceWriteRestoresOutdatedFiles() async throws {
        for fixture in Fixture.allCases {
            let track = try await importedTrack(fixture)
            // Changed elsewhere and not rescanned yet.
            try TagWriter.applyStats(TrackStats(rating: 1, playCount: 4), to: track.url)

            // Writing statistics by hand works with automatic writing turned off.
            setWriting(false)
            setPolicy(.file)
            _ = try await service.forceWriteStats()

            let file = try TagWriter.loadStats(from: track.url)
            XCTAssertEqual(file.rating, 3, "\(fixture)")
            XCTAssertEqual(file.playCount, 10, "\(fixture)")
            XCTAssertFalse(try stored(track.id).isPending, "\(fixture)")
            try assertAudioIntact(track.url, fixture)
        }
    }

    func testForceWriteCopiesFavorites() async throws {
        let track = try await importedTrack(.flac)
        try await change(.favorite(true), trackId: track.id)
        // Changed in the file since the last sync; copying puts the library's value back.
        try TagWriter.applyStats(TrackStats(isFavorite: false), to: track.url)

        _ = try await service.forceWriteStats()

        XCTAssertEqual(try TagWriter.loadStats(from: track.url).isFavorite, true)
        XCTAssertTrue(try stored(track.id).isFavorite)
    }

    func testForceWriteKeepsHigherPlayCountAndLaterDate() async throws {
        let track = try await importedTrack(.flac)
        let later = Date(timeIntervalSince1970: 1_700_000_000)
        try TagWriter.applyStats(TrackStats(playCount: 20, lastPlayed: later), to: track.url)

        _ = try await service.forceWriteStats()

        let file = try TagWriter.loadStats(from: track.url)
        XCTAssertEqual(file.playCount, 20)
        XCTAssertEqual(file.lastPlayed, later)
        XCTAssertEqual(try stored(track.id).playCount, 20)
    }
}
