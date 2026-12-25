import Foundation
import GRDB
import Testing
@testable import Aelita

// Tag edits rewrite the person's files. These drive the whole path (files, then database, then
// the lists on screen), including undo and the roll back when a file can't be written.

final class TaggedFiles {
    let library: TestLibrary
    let manager: LibraryManager
    let directory: URL

    init() throws {
        library = try TestLibrary()
        manager = library.libraryManager()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("AelitaTagEdit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// Writes the fixtures, scans them, and returns their tracks in the same order.
    func scan(_ fixtures: [Fixture]) async throws -> [Track] {
        var urls: [URL] = []
        for (index, fixture) in fixtures.enumerated() {
            let url = directory.appendingPathComponent("\(index).\(fixture.rawValue)")
            try fixture.data.write(to: url)
            urls.append(url)
        }
        try await library.manager.processBatch(urls.map { (url: $0, folderId: library.folderId) })
        let tracks = stored()
        return urls.compactMap { url in tracks.first { $0.url.lastPathComponent == url.lastPathComponent } }
    }

    func stored() -> [Track] {
        let ids = (try? library.queue.read { db in try Int64.fetchAll(db, sql: "SELECT id FROM tracks") }) ?? []
        return library.manager.getTracks(byIds: ids)
    }

    func column(_ name: String) throws -> [String] {
        try library.queue.read { db in
            try String.fetchAll(db, sql: "SELECT \(name) FROM tracks ORDER BY path")
        }
    }
}

extension SharedState {
    @Suite("Tag editing")
    struct TagEditingTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        @Test("an edit reaches the file, the database and the list on screen", arguments: [Fixture.mp3, .flac, .m4a, .opus])
        @MainActor
        func editReachesEverything(_ fixture: Fixture) async throws {
            let files = try TaggedFiles()
            let tracks = try await files.scan([fixture])
            try #require(tracks.count == 1)
            files.manager.tracks = tracks

            let result = await files.manager.applyTagEdit(
                TagEdit(title: "Fresh Title", artist: "Fresh Artist", album: "Fresh Album"),
                to: tracks
            )
            #expect(files.manager.tracks.first?.title == "Fresh Title")
            await files.manager.tagEditTail?.value

            #expect(result.succeeded)
            #expect(result.updatedCount == 1)
            #expect(try files.column("title") == ["Fresh Title"])
            #expect(try files.column("artist") == ["Fresh Artist"])
            #expect(try files.column("album") == ["Fresh Album"])
            #expect(try Data(contentsOf: tracks[0].url).range(of: Data("Fresh Title".utf8)) != nil)
            #expect(files.manager.lastTagEdit?.entries.count == 1)
        }

        @Test("undo puts the old tags back, once")
        @MainActor
        func undo() async throws {
            let files = try TaggedFiles()
            let tracks = try await files.scan([.mp3])
            files.manager.tracks = tracks
            await files.manager.applyTagEdit(TagEdit(title: "Fresh Title"), to: tracks)
            await files.manager.tagEditTail?.value

            let result = await files.manager.undoLastTagEdit()
            await files.manager.tagEditTail?.value

            #expect(result.updatedCount == 1)
            #expect(try files.column("title") == ["Old"])
            #expect(files.manager.tracks.first?.title == "Old")
            #expect(try Data(contentsOf: tracks[0].url).range(of: Data("Fresh Title".utf8)) == nil)
            #expect(files.manager.lastTagEdit == nil)
            #expect(await files.manager.undoLastTagEdit().updatedCount == 0)
        }

        @Test("when one file can't be written, the others are put back")
        @MainActor
        func allOrNothing() async throws {
            let files = try TaggedFiles()
            let tracks = try await files.scan([.mp3, .mp3])
            try #require(tracks.count == 2)
            files.manager.tracks = tracks
            try FileManager.default.removeItem(at: tracks[1].url)

            await files.manager.applyTagEdit(TagEdit(title: "Fresh Title"), to: tracks)
            await files.manager.tagEditTail?.value

            #expect(try Data(contentsOf: tracks[0].url).range(of: Data("Fresh Title".utf8)) == nil)
            #expect(try files.column("title") == ["Old", "Old"])
            #expect(files.manager.tracks.map(\.title) == ["Old", "Old"])
            #expect(files.manager.lastTagEdit == nil)
        }

        @Test("removing a tag shows the placeholder, not the old value")
        @MainActor
        func clearingATag() async throws {
            let files = try TaggedFiles()
            let tracks = try await files.scan([.mp3])
            await files.manager.applyTagEdit(TagEdit(genre: "Jazz"), to: tracks)
            await files.manager.tagEditTail?.value
            #expect(try files.column("genre") == ["Jazz"])

            await files.manager.applyTagEdit(TagEdit(genre: ""), to: files.stored())
            await files.manager.tagEditTail?.value

            #expect(try files.column("genre") == [LibraryFilterType.genres.unknownPlaceholder])
        }

        @Test("an empty edit and an unsupported format change nothing")
        @MainActor
        func nothingToDo() async throws {
            let files = try TaggedFiles()
            let tracks = try await files.scan([.mp3])
            let before = try Data(contentsOf: tracks[0].url)
            let unsupported = Track(url: files.directory.appendingPathComponent("x.unsupported"))

            let empty = await files.manager.applyTagEdit(TagEdit(), to: tracks)
            let skipped = await files.manager.applyTagEdit(TagEdit(title: "X"), to: [unsupported])

            #expect(empty.updatedCount == 0)
            #expect(skipped.updatedCount == 0)
            #expect(skipped.skippedCount == 1)
            #expect(files.manager.tagEditTail == nil)
            #expect(try Data(contentsOf: tracks[0].url) == before)
        }

        @Test("re-reading a file that has gone is reported as a failure")
        func reimportUnreadable() async throws {
            let files = try TaggedFiles()
            let tracks = try await files.scan([.mp3])
            try FileManager.default.removeItem(at: tracks[0].url)

            await #expect(throws: TagReimportError.self) {
                try await files.library.manager.reimportTracks(tracks)
            }
        }

        @Test("lyrics are stored with the track")
        func lyrics() async throws {
            let files = try TaggedFiles()
            let id = try #require(try await files.scan([.mp3]).first?.trackId)
            let full = try #require(try await files.library.manager.getFullTracks(trackIds: [id]).first)

            try await files.library.manager.updateTrackLyrics(for: full, lyrics: "la la")

            let again = try await files.library.manager.getFullTracks(trackIds: [id]).first
            #expect(again?.extendedMetadata?.lyrics == "la la")
        }

        @Test("writing all statistics puts the library's rating into the file")
        @MainActor
        func forceWriteStatistics() async throws {
            let files = try TaggedFiles()
            let tracks = try await files.scan([.mp3])
            try files.library.libExec("UPDATE tracks SET rating = 4")

            files.manager.forceWriteStatistics()
            let finished = await waitUntil { files.manager.lastStatisticsWriteOutcome != nil }

            #expect(finished)
            #expect(files.manager.lastStatisticsWriteOutcome?.hadErrors == false)
            #expect(try TagWriter.loadStats(from: tracks[0].url).rating == 4)
        }
    }
}
