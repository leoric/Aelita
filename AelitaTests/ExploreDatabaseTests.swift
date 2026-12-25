import Foundation
import GRDB
import Testing
@testable import Aelita

// These run the app's real migrations and queries on an in-memory database. Explr, the app that
// reads the `explr_library` view and creates the Explore folders, is not involved: its side is
// simulated by plain SQL and by tracks inserted at the paths Explr would give them.

private extension TestLibrary {
    /// A track at an exact path, with the columns Explore and the `explr_library` view look at.
    @discardableResult
    func addExploreTrack(
        path: String,
        title: String = "Song",
        folderId: Int64? = nil,
        dateAdded: Date = Date(),
        isDuplicate: Bool = false,
        extendedMetadata: String? = nil,
        rating: Int? = nil,
        isFavorite: Bool = false
    ) throws -> Int64 {
        try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO tracks (
                        folder_id, path, filename, title, artist, album, composer, genre, year,
                        duration, format, date_added, is_duplicate, extended_metadata, rating, is_favorite
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    folderId ?? self.folderId, path, (path as NSString).lastPathComponent, title, "Artist", "Album",
                    "Composer", "Rock", "2000", 180.0, "mp3", dateAdded, isDuplicate, extendedMetadata, rating, isFavorite
                ]
            )
            return db.lastInsertedRowID
        }
    }

    func addWatchedFolder(path: String) throws -> Int64 {
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO folders (name, path, track_count, date_added, date_updated) VALUES (?, ?, 0, ?, ?)",
                arguments: [(path as NSString).lastPathComponent, path, Date(), Date()]
            )
            return db.lastInsertedRowID
        }
    }
}

@Suite("The explr_library view")
struct ExplrLibraryViewTests {
    @Test("has exactly the version 1 columns, in order")
    func columns() throws {
        let library = try TestLibrary()
        let names = try library.queue.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('explr_library') ORDER BY cid")
        }
        #expect(names == [
            "track_id", "title", "artist", "album_artist", "album", "path", "duration",
            "recording_mbid", "rating", "is_favorite"
        ])
    }

    @Test("passes rating and favorite through, lower-cases the recording ID and leaves out duplicates")
    func rows() throws {
        let library = try TestLibrary()
        var extended = ExtendedMetadata()
        extended.musicBrainzTrackId = "AbC-123"
        // the JSON is what the app really stores, so the view is tested against the real key
        try library.addExploreTrack(path: "/Music/a.mp3", title: "Rated", extendedMetadata: extended.toJSON(), rating: 4)
        try library.addExploreTrack(path: "/Music/b.mp3", title: "Loved", isFavorite: true)
        try library.addExploreTrack(path: "/Music/c.mp3", title: "Plain")
        try library.addExploreTrack(path: "/Music/d.mp3", title: "Duplicate", isDuplicate: true, rating: 5)

        let rows = try library.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM explr_library ORDER BY title")
        }
        #expect(rows.map { $0["title"] as String } == ["Loved", "Plain", "Rated"])

        let loved = rows[0], plain = rows[1], rated = rows[2]
        #expect((rated["recording_mbid"] as String?) == "abc-123")
        #expect((rated["rating"] as Int?) == 4)
        #expect((rated["is_favorite"] as Int) == 0)
        #expect((rated["path"] as String) == "/Music/a.mp3")
        #expect((rated["duration"] as Double) == 180)

        #expect((loved["recording_mbid"] as String?) == nil)
        #expect((loved["rating"] as Int?) == nil)
        #expect((loved["is_favorite"] as Int) == 1)

        #expect((plain["is_favorite"] as Int) == 0)
    }
}

extension SharedState {
    @Suite("Explore folders in the database")
    struct ExploreFolderQueryTests {
        private let day: TimeInterval = 86_400
        private let start = Date(timeIntervalSince1970: 1_700_000_000)

        private func seed(_ library: TestLibrary) throws {
            // two weeks of Weekly Exploration: the newer one has 2 tracks and a duplicate that is hidden
            try library.addExploreTrack(path: "/Music/Weekly-Exploration-2026-Week46/Artist/Album/a.mp3", title: "a", dateAdded: start + day)
            try library.addExploreTrack(path: "/Music/Weekly-Exploration-2026-Week47/Artist/Album/b.mp3", title: "b", dateAdded: start + 8 * day)
            try library.addExploreTrack(path: "/Music/Weekly-Exploration-2026-Week47/c.mp3", title: "c", dateAdded: start + 8 * day)
            try library.addExploreTrack(path: "/Music/Weekly-Exploration-2026-Week47/dup.mp3", title: "dup", dateAdded: start + 8 * day, isDuplicate: true)
            try library.addExploreTrack(path: "/Music/Daily-Jams-2026-Day10/d.mp3", title: "d", dateAdded: start + 9 * day)
            // not at the root of a watched folder, or not a name Explr uses
            try library.addExploreTrack(path: "/Music/Other/Weekly-Exploration-2026-Week48/e.mp3", title: "e", dateAdded: start + 20 * day)
            try library.addExploreTrack(path: "/Music/Rock/f.mp3", title: "f", dateAdded: start + 21 * day)
            try library.addExploreTrack(path: "/Music/Weekly/g.mp3", title: "g", dateAdded: start + 22 * day)
        }

        @Test("finds the newest folder of each kind, by when its tracks were added")
        func newestPerKind() throws {
            let library = try TestLibrary()
            try seed(library)

            let folders = library.manager.exploreFolders()

            #expect(folders.map(\.kind) == [.weeklyExploration, .dailyJams])
            #expect(folders[0].path == "/Music/Weekly-Exploration-2026-Week47")
            #expect(folders[0].folderName == "Weekly-Exploration-2026-Week47")
            #expect(folders[0].trackCount == 2)
            #expect(folders[1].path == "/Music/Daily-Jams-2026-Day10")
            #expect(folders[1].trackCount == 1)
        }

        @Test("the name does not decide which is newest")
        func ageNotName() throws {
            let library = try TestLibrary()
            // "Week9" sorts after "Week10" as text, but week 10 was downloaded later
            try library.addExploreTrack(path: "/Music/Weekly-Jams-2026-Week9/a.mp3", dateAdded: start)
            try library.addExploreTrack(path: "/Music/Weekly-Jams-2026-Week10/b.mp3", dateAdded: start + 7 * day)

            #expect(library.manager.exploreFolders().first?.folderName == "Weekly-Jams-2026-Week10")
        }

        @Test("every watched folder is searched")
        func severalWatchedFolders() throws {
            let library = try TestLibrary()
            try seed(library)
            let other = try library.addWatchedFolder(path: "/Volumes/Tunes")
            try library.addExploreTrack(path: "/Volumes/Tunes/Weekly-Exploration-2026-Week50/x.mp3", folderId: other, dateAdded: start + 30 * day)

            let weekly = library.manager.exploreFolders().first { $0.kind == .weeklyExploration }

            #expect(weekly?.path == "/Volumes/Tunes/Weekly-Exploration-2026-Week50")
        }

        @Test("a library without such folders has none")
        func none() throws {
            let library = try TestLibrary()
            try library.addExploreTrack(path: "/Music/Rock/a.mp3")
            #expect(library.manager.exploreFolders().isEmpty)
        }

        @Test("lists every track below a folder, sub-folders included, and nothing from similar names")
        func tracksBelowFolder() throws {
            let library = try TestLibrary()
            try seed(library)
            try library.addExploreTrack(path: "/Music/Weekly-Exploration-2026-Week47-extra/x.mp3", title: "x")

            let tracks = HideDuplicatesSetting.with(true) {
                library.manager.getTracksBelowFolderPath("/Music/Weekly-Exploration-2026-Week47")
            }

            #expect(Set(tracks.map(\.title)) == ["b", "c"])
        }

        @Test("a folder path with SQL wildcards matches only itself")
        func wildcardsInThePath() throws {
            let library = try TestLibrary()
            try library.addExploreTrack(path: "/Music/100%_Hits/a.mp3", title: "percent")
            try library.addExploreTrack(path: "/Music/100abHits/b.mp3", title: "plain")

            #expect(library.manager.getTracksBelowFolderPath("/Music/100%_Hits").map(\.title) == ["percent"])
        }
    }
}
