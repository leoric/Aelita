import Foundation
import GRDB
import Testing
@testable import Aelita

// Ingest is where files become library rows. A mistake here either loses the user's play counts and
// edits on a rescan or fills the library with junk, so this runs real fixture files through the real
// scanner, and checks duplicate detection and deferred artwork loading around it.

// MARK: - Fixture helpers

private extension TestLibrary {
    /// Synchronous database access. Inside an `async` test, calling `queue.read`/`queue.write`
    /// directly picks GRDB's async overloads, which need `await` and `Sendable` closures.
    func dbRead<T>(_ body: (Database) throws -> T) throws -> T { try queue.read(body) }
    func dbWrite<T>(_ body: (Database) throws -> T) throws -> T { try queue.write(body) }

    func scalar(_ sql: String, _ arguments: StatementArguments = StatementArguments()) throws -> Int {
        try dbRead { db in try Int.fetchOne(db, sql: sql, arguments: arguments) ?? 0 }
    }

    func string(_ sql: String, _ arguments: StatementArguments = StatementArguments()) throws -> String? {
        try dbRead { db in try String.fetchOne(db, sql: sql, arguments: arguments) }
    }

    /// The tracks as the scanner's "already known" lookup holds them.
    func knownTracksByPath() throws -> [String: Track] {
        try dbRead { db in
            Dictionary(try Track.fetchAll(db).map { ($0.url.path, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }

    @discardableResult
    func insertFullTrack(
        _ title: String,
        artist: String = "Artist",
        album: String = "Album",
        year: String = "2000",
        duration: Double = 200,
        fileExtension: String = "mp3",
        bitrate: Int? = nil
    ) throws -> FullTrack {
        var track = FullTrack(url: URL(fileURLWithPath: "/Music/Dir/\(title)-\(UUID().uuidString).\(fileExtension)"))
        track.title = title
        track.artist = artist
        track.album = album
        track.year = year
        track.duration = duration
        track.bitrate = bitrate
        track.folderId = folderId
        track.dateAdded = Date()
        track.dateModified = Date()
        try dbWrite { db in
            try track.insert(db)
            if track.trackId == nil { track.trackId = db.lastInsertedRowID }
        }
        return track
    }
}

/// A fresh scratch directory, removed when the test ends.
private struct ScratchDirectory {
    let url: URL

    init() throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AelitaIngest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }

    @discardableResult
    func write(_ data: Data, named name: String) throws -> URL {
        let file = url.appendingPathComponent(name)
        try data.write(to: file)
        return file
    }
}

extension SharedState {
    // MARK: - Scanning files

    @Suite("Track ingest")
    struct TrackIngestTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        @Test("a scanned file becomes a track in the folder it came from, with the tags read from the file")
        func scanNewFile() async throws {
            let library = try TestLibrary()
            let scratch = try ScratchDirectory()
            defer { scratch.remove() }
            let url = try scratch.write(Fixture.mp3.data, named: "song.mp3")

            try await library.manager.processBatch([(url: url, folderId: library.folderId)])

            #expect(try library.scalar("SELECT COUNT(*) FROM tracks") == 1)
            #expect(try library.scalar("SELECT COUNT(*) FROM tracks WHERE path = ? AND folder_id = ?", [url.path, library.folderId]) == 1)
            #expect(try library.string("SELECT title FROM tracks WHERE path = ?", [url.path]) == "Old")
            #expect(try library.string("SELECT filename FROM tracks WHERE path = ?", [url.path]) == "song.mp3")
        }

        @Test("every supported fixture format is ingested")
        func scanSeveralFormats() async throws {
            let library = try TestLibrary()
            let scratch = try ScratchDirectory()
            defer { scratch.remove() }
            var batch: [(url: URL, folderId: Int64)] = []
            for fixture in [Fixture.flac, .m4a, .mp3, .opus] {
                let url = try scratch.write(fixture.data, named: "track.\(fixture.rawValue)")
                batch.append((url: url, folderId: library.folderId))
            }

            try await library.manager.processBatch(batch)

            #expect(try library.scalar("SELECT COUNT(*) FROM tracks") == 4)
            for item in batch {
                #expect(try library.scalar("SELECT COUNT(*) FROM tracks WHERE path = ?", [item.url.path]) == 1, "\(item.url.lastPathComponent)")
            }
        }

        @Test("a batch larger than one processing chunk is ingested completely")
        func scanMoreThanOneChunk() async throws {
            let library = try TestLibrary()
            let scratch = try ScratchDirectory()
            defer { scratch.remove() }
            let data = Fixture.mp3.data
            var batch: [(url: URL, folderId: Int64)] = []
            for index in 0..<105 {
                let url = try scratch.write(data, named: String(format: "track-%03d.mp3", index))
                batch.append((url: url, folderId: library.folderId))
            }

            try await library.manager.processBatch(batch)

            #expect(try library.scalar("SELECT COUNT(*) FROM tracks") == 105)
        }

        @Test("an unreadable file does not stop the rest of the batch")
        func junkDoesNotAbort() async throws {
            let library = try TestLibrary()
            let scratch = try ScratchDirectory()
            defer { scratch.remove() }
            let junk = try scratch.write(Data((0..<512).map { UInt8($0 % 251) }), named: "a-junk.mp3")
            let good = try scratch.write(Fixture.mp3.data, named: "b-good.mp3")

            try await library.manager.processBatch([
                (url: junk, folderId: library.folderId),
                (url: good, folderId: library.folderId)
            ])

            #expect(try library.scalar("SELECT COUNT(*) FROM tracks WHERE path = ?", [good.path]) == 1)
        }

        @Test("rescanning an unchanged file adds nothing and leaves the track as it was")
        func rescanUnchanged() async throws {
            let library = try TestLibrary()
            let scratch = try ScratchDirectory()
            defer { scratch.remove() }
            let url = try scratch.write(Fixture.mp3.data, named: "song.mp3")
            try await library.manager.processBatch([(url: url, folderId: library.folderId)])
            try library.dbWrite { db in try db.execute(sql: "UPDATE tracks SET play_count = 4, title = 'Edited in app'") }

            try await library.manager.processBatch(
                [(url: url, folderId: library.folderId)],
                existingTracksByPath: try library.knownTracksByPath()
            )

            #expect(try library.scalar("SELECT COUNT(*) FROM tracks") == 1)
            #expect(try library.scalar("SELECT play_count FROM tracks") == 4)
            #expect(try library.string("SELECT title FROM tracks") == "Edited in app")
        }

        @Test("a hard refresh rereads the tags but keeps play count, favorite and the trim set in the app")
        func hardRefreshKeepsUserData() async throws {
            let library = try TestLibrary()
            let scratch = try ScratchDirectory()
            defer { scratch.remove() }
            let url = try scratch.write(Fixture.mp3.data, named: "song.mp3")
            try await library.manager.processBatch([(url: url, folderId: library.folderId)])
            try library.dbWrite { db in
                try db.execute(sql: """
                    UPDATE tracks SET play_count = 7, is_favorite = 1, title = 'Edited in app',
                        start_ms = 1000, end_ms = 5000, trim_edited = 1
                    """)
            }

            try await library.manager.processBatch(
                [(url: url, folderId: library.folderId)],
                hardRefresh: true,
                existingTracksByPath: try library.knownTracksByPath()
            )

            #expect(try library.scalar("SELECT COUNT(*) FROM tracks") == 1)
            #expect(try library.string("SELECT title FROM tracks") == "Old")
            #expect(try library.scalar("SELECT play_count FROM tracks") == 7)
            #expect(try library.scalar("SELECT is_favorite FROM tracks") == 1)
            #expect(try library.scalar("SELECT start_ms FROM tracks") == 1000)
            #expect(try library.scalar("SELECT end_ms FROM tracks") == 5000)
        }

        @Test("a changed file is reread on a normal rescan and its play count survives")
        func modifiedFileIsUpdated() async throws {
            let library = try TestLibrary()
            let scratch = try ScratchDirectory()
            defer { scratch.remove() }
            let url = try scratch.write(Fixture.mp3.data, named: "song.mp3")
            try await library.manager.processBatch([(url: url, folderId: library.folderId)])
            try library.dbWrite { db in try db.execute(sql: "UPDATE tracks SET play_count = 3") }

            // Retag the file ("Old" -> "New", same length) and push its modification time forward.
            var data = Fixture.mp3.data
            let range = try #require(data.range(of: Data("Old".utf8)))
            data.replaceSubrange(range, with: Data("New".utf8))
            try data.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)], ofItemAtPath: url.path)

            try await library.manager.processBatch(
                [(url: url, folderId: library.folderId)],
                existingTracksByPath: try library.knownTracksByPath()
            )

            #expect(try library.scalar("SELECT COUNT(*) FROM tracks") == 1)
            #expect(try library.string("SELECT title FROM tracks") == "New")
            #expect(try library.scalar("SELECT play_count FROM tracks") == 3)
        }
    }

    // MARK: - Duplicates

    @Suite("Duplicate detection")
    struct DuplicateDetectionTests {
        @Test("of tracks that match on title, artist, album, year and duration, the best quality one stays primary")
        func marksLowerQualityAsDuplicate() async throws {
            let library = try TestLibrary()
            let lossy = try library.insertFullTrack("Song", fileExtension: "mp3", bitrate: 128)
            let lossless = try library.insertFullTrack("Song", fileExtension: "flac")
            let unique = try library.insertFullTrack("Different")

            await library.manager.detectAndMarkDuplicates()

            let primaryId = try #require(lossless.trackId)
            #expect(try library.scalar("SELECT is_duplicate FROM tracks WHERE id = ?", [primaryId]) == 0)
            #expect(try library.scalar("SELECT COUNT(*) FROM tracks WHERE id = ? AND primary_track_id IS NULL", [primaryId]) == 1)
            #expect(try library.scalar("SELECT is_duplicate FROM tracks WHERE id = ?", [lossy.trackId]) == 1)
            #expect(try library.scalar("SELECT primary_track_id FROM tracks WHERE id = ?", [lossy.trackId]) == Int(primaryId))
            #expect(try library.scalar("SELECT is_duplicate FROM tracks WHERE id = ?", [unique.trackId]) == 0)

            let primaryGroup = try library.string("SELECT duplicate_group_id FROM tracks WHERE id = ?", [primaryId])
            let lossyGroup = try library.string("SELECT duplicate_group_id FROM tracks WHERE id = ?", [lossy.trackId])
            #expect(primaryGroup != nil)
            #expect(primaryGroup == lossyGroup)
            #expect(try library.string("SELECT duplicate_group_id FROM tracks WHERE id = ?", [unique.trackId]) == nil)
        }

        @Test("titles and artists match regardless of case and surrounding spaces, and durations within about two seconds")
        func matchingIsForgiving() async throws {
            let library = try TestLibrary()
            try library.insertFullTrack("Song", artist: "Artist", duration: 200, fileExtension: "mp3", bitrate: 128)
            try library.insertFullTrack("  SONG ", artist: "artist", duration: 200.4, fileExtension: "flac")

            await library.manager.detectAndMarkDuplicates()

            #expect(try library.scalar("SELECT COUNT(*) FROM tracks WHERE is_duplicate = 1") == 1)
        }

        @Test("tracks that differ in year or by more than a few seconds are not duplicates")
        func differentTracksAreNotDuplicates() async throws {
            let library = try TestLibrary()
            try library.insertFullTrack("Song", year: "1999")
            try library.insertFullTrack("Song", year: "2005")
            try library.insertFullTrack("Song", year: "1999", duration: 260)

            await library.manager.detectAndMarkDuplicates()

            #expect(try library.scalar("SELECT COUNT(*) FROM tracks WHERE is_duplicate = 1") == 0)
        }

        @Test("running it again recomputes the groups from scratch")
        func rerunRecomputes() async throws {
            let library = try TestLibrary()
            let keeper = try library.insertFullTrack("Song", fileExtension: "flac")
            let other = try library.insertFullTrack("Song", fileExtension: "mp3", bitrate: 128)

            await library.manager.detectAndMarkDuplicates()
            await library.manager.detectAndMarkDuplicates()
            #expect(try library.scalar("SELECT COUNT(*) FROM tracks WHERE is_duplicate = 1") == 1)

            try library.dbWrite { db in try db.execute(sql: "DELETE FROM tracks WHERE id = ?", arguments: [other.trackId]) }
            await library.manager.detectAndMarkDuplicates()

            #expect(try library.scalar("SELECT COUNT(*) FROM tracks WHERE is_duplicate = 1") == 0)
            #expect(try library.string("SELECT duplicate_group_id FROM tracks WHERE id = ?", [keeper.trackId]) == nil)
        }

    }

    // MARK: - Deferred artwork

    @Suite("Lazy artwork loader")
    struct LazyArtworkLoaderTests {
        @Test("a folder with no artwork reports nothing, and that it was checked")
        func unmappedFolder() async throws {
            let loader = LazyArtworkLoader(artworkPaths: [:])
            let result = await loader.getArtwork(for: URL(fileURLWithPath: "/nowhere", isDirectory: true))
            #expect(result.data == nil)
            #expect(result.didInspect)
        }

        @Test("an artwork file that cannot be read is reported as not inspected, so it is retried later")
        func unreadableFile() async throws {
            let scratch = try ScratchDirectory()
            defer { scratch.remove() }
            let missing = scratch.url.appendingPathComponent("cover.jpg")
            let loader = LazyArtworkLoader(artworkPaths: [scratch.url: missing])

            let result = await loader.getArtwork(for: scratch.url)

            #expect(result.data == nil)
            #expect(!result.didInspect)
        }

        @Test("a readable file is loaded once and then served from memory")
        func readableFile() async throws {
            let scratch = try ScratchDirectory()
            defer { scratch.remove() }
            let bytes = Data([1, 2, 3, 4])
            let cover = try scratch.write(bytes, named: "cover.jpg")
            let loader = LazyArtworkLoader(artworkPaths: [scratch.url: cover])

            let first = await loader.getArtwork(for: scratch.url)
            try FileManager.default.removeItem(at: cover)
            let second = await loader.getArtwork(for: scratch.url)

            #expect(first.data == bytes)
            #expect(first.didInspect)
            #expect(second.data == bytes)
            #expect(second.didInspect)
        }

        @Test("an oversized file is skipped but counts as inspected")
        func oversizedFile() async throws {
            let scratch = try ScratchDirectory()
            defer { scratch.remove() }
            let cover = try scratch.write(Data(count: AlbumArtFormat.maxArtworkSize + 1), named: "huge.jpg")
            let loader = LazyArtworkLoader(artworkPaths: [scratch.url: cover])

            let result = await loader.getArtwork(for: scratch.url)

            #expect(result.data == nil)
            #expect(result.didInspect)
        }
    }
}
