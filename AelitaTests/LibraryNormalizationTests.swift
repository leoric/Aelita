import Foundation
import GRDB
import Testing
@testable import Aelita

// Normalization turns the flat tags of a scanned file into artists, albums and genres. The rules
// decide which tracks end up grouped together, so they are exercised against the real schema.

// MARK: - Fixture helpers

private extension TestLibrary {
    /// Synchronous database access. Inside an `async` test, calling `queue.read`/`queue.write`
    /// directly picks GRDB's async overloads, which need `await` and `Sendable` closures.
    func dbRead<T>(_ body: (Database) throws -> T) throws -> T { try queue.read(body) }
    func dbWrite<T>(_ body: (Database) throws -> T) throws -> T { try queue.write(body) }

    func scalar(_ sql: String, _ arguments: StatementArguments = StatementArguments()) throws -> Int {
        try dbRead { db in try Int.fetchOne(db, sql: sql, arguments: arguments) ?? 0 }
    }

    func strings(_ sql: String, _ arguments: StatementArguments = StatementArguments()) throws -> [String] {
        try dbRead { db in try String.fetchAll(db, sql: sql, arguments: arguments) }
    }

    /// Stores a track the way a scan would and returns it with its database id.
    @discardableResult
    func insertFullTrack(
        _ title: String,
        artist: String = "Unknown Artist",
        album: String = "Unknown Album",
        albumArtist: String? = nil,
        composer: String = "Unknown Composer",
        genre: String = "Unknown Genre",
        year: String = "Unknown Year",
        compilation: Bool = false,
        albumId: Int64? = nil,
        directory: String = "/Music/Dir",
        trackNumber: Int? = nil,
        discNumber: Int? = nil
    ) throws -> FullTrack {
        var track = FullTrack(url: URL(fileURLWithPath: "\(directory)/\(title)-\(UUID().uuidString).mp3"))
        track.title = title
        track.artist = artist
        track.album = album
        track.albumArtist = albumArtist
        track.composer = composer
        track.genre = genre
        track.year = year
        track.compilation = compilation
        track.albumId = albumId
        track.trackNumber = trackNumber
        track.discNumber = discNumber
        track.folderId = folderId
        track.dateAdded = Date()
        track.dateModified = Date()
        try dbWrite { db in
            try track.insert(db)
            if track.trackId == nil { track.trackId = db.lastInsertedRowID }
        }
        return track
    }

    @discardableResult
    func artistId(_ name: String, cache: ScanLookupCache? = nil) throws -> Int64? {
        try dbWrite { db in try manager.findOrCreateArtist(name, in: db, cache: cache).id }
    }

    func albumId(_ title: String, artist: String? = nil, cache: ScanLookupCache? = nil) throws -> Int64? {
        try dbWrite { db in try manager.findOrCreateAlbum(title, albumArtist: artist, in: db, cache: cache).id }
    }

    /// "role:name:position" for each credit of a track.
    func credits(of track: FullTrack) throws -> [String] {
        try strings(
            """
            SELECT ta.role || ':' || a.name || ':' || ta.position
            FROM track_artists ta JOIN artists a ON a.id = ta.artist_id
            WHERE ta.track_id = ? ORDER BY ta.role, ta.position
            """,
            [track.trackId]
        )
    }

    /// "role:name" for each credit of a track, ignoring position.
    func creditNames(of track: FullTrack) throws -> [String] {
        try strings(
            """
            SELECT ta.role || ':' || a.name
            FROM track_artists ta JOIN artists a ON a.id = ta.artist_id
            WHERE ta.track_id = ? ORDER BY ta.role, a.name
            """,
            [track.trackId]
        )
    }

    func albumArtists(of album: Int64, role: String) throws -> [String] {
        try strings(
            """
            SELECT a.name FROM album_artists aa JOIN artists a ON a.id = aa.artist_id
            WHERE aa.album_id = ? AND aa.role = ? ORDER BY aa.position
            """,
            [album, role]
        )
    }
}

extension SharedState {
    // MARK: - Artists

    @Suite("Artist normalization")
    struct ArtistNormalizationTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        @Test("an artist is created once and found again by any spelling that normalizes the same")
        func findOrCreate() throws {
            let library = try TestLibrary()

            let first = try library.artistId("The Band")
            let again = try library.artistId("the  band")

            #expect(first != nil)
            #expect(first == again)
            #expect(try library.scalar("SELECT COUNT(*) FROM artists") == 1)
        }

        @Test("a name the user merged away resolves to its canonical artist")
        func aliasResolves() throws {
            let library = try TestLibrary()
            let canonical = try library.artistId("Canonical Name")
            try library.dbWrite { db in
                try db.execute(
                    sql: """
                        INSERT INTO artist_aliases (normalized_alias, display_name, canonical_artist_id, created_at)
                        VALUES (?, 'Old Name', ?, ?)
                        """,
                    arguments: [ArtistParser.normalizeArtistName("Old Name"), canonical, Date()]
                )
            }

            #expect(try library.artistId("Old Name") == canonical)
            #expect(try library.scalar("SELECT COUNT(*) FROM artists") == 1)
        }

        @Test("a scan cache answers without touching the database")
        func cacheHit() throws {
            let library = try TestLibrary()
            let cache = ScanLookupCache()

            let first = try library.artistId("Cached", cache: cache)
            try library.dbWrite { db in try db.execute(sql: "DELETE FROM artists") }
            let second = try library.artistId("Cached", cache: cache)

            #expect(first == second)
            #expect(try library.scalar("SELECT COUNT(*) FROM artists") == 0)
        }

        @Test("artists, composers and album artists are stored with their role and position")
        func creditsByRole() throws {
            let library = try TestLibrary()
            let track = try library.insertFullTrack("Song", artist: "A; B", albumArtist: "AA", composer: "C")

            try library.dbWrite { db in try library.manager.processTrackArtists(track, in: db) }

            // The order of several artists in one tag is not guaranteed (see the known-issue test below),
            // so check who is credited and that they occupy positions 0 and 1.
            #expect(try library.creditNames(of: track) == ["album_artist:AA", "artist:A", "artist:B", "composer:C"])
            let artistRows = "FROM track_artists WHERE track_id = ? AND role = 'artist'"
            #expect(try library.scalar("SELECT COUNT(DISTINCT position) \(artistRows)", [track.trackId]) == 2)
            #expect(try library.scalar("SELECT MAX(position) \(artistRows)", [track.trackId]) == 1)
        }

        @Test("with no album artist tag, the track artist stands in for it")
        func albumArtistFallback() throws {
            let library = try TestLibrary()
            let track = try library.insertFullTrack("Song", artist: "Solo")

            try library.dbWrite { db in try library.manager.processTrackArtists(track, in: db) }

            #expect(try library.credits(of: track) == ["album_artist:Solo:0", "artist:Solo:0"])
        }

        @Test("placeholder artists and composers create nothing")
        func placeholdersAreSkipped() throws {
            let library = try TestLibrary()
            let track = try library.insertFullTrack("Song")

            try library.dbWrite { db in try library.manager.processTrackArtists(track, in: db) }

            #expect(try library.credits(of: track).isEmpty)
            #expect(try library.scalar("SELECT COUNT(*) FROM artists") == 0)
        }

        @Test("one person in several roles is one artist row")
        func sameArtistInTwoRoles() throws {
            let library = try TestLibrary()
            let track = try library.insertFullTrack("Song", artist: "Prince", composer: "Prince")

            try library.dbWrite { db in try library.manager.processTrackArtists(track, in: db) }

            #expect(try library.scalar("SELECT COUNT(*) FROM artists") == 1)
            #expect(try library.scalar("SELECT COUNT(*) FROM track_artists WHERE track_id = ?", [track.trackId]) == 3)
        }

        @Test("artists keep the order they have in the tag")
        func tagOrderIsPreserved() {
            withKnownIssue(
                "ArtistParser.deduplicateArtists rebuilds the list from Dictionary.values, so the order varies per run",
                isIntermittent: true
            ) {
                let parsed = ArtistParser.parse("Lead; Guest; Third", role: TrackArtist.Role.artist)
                #expect(parsed == ["Lead", "Guest", "Third"])
            }
        }

        @Test("a track with no id gets no credits")
        func unstoredTrack() throws {
            let library = try TestLibrary()
            var track = FullTrack(url: URL(fileURLWithPath: "/Music/x.mp3"))
            track.artist = "Someone"

            try library.dbWrite { db in try library.manager.processTrackArtists(track, in: db) }

            #expect(try library.scalar("SELECT COUNT(*) FROM track_artists") == 0)
        }

        @Test("the album artist field is the tag when present, else the artist, else nothing")
        func albumArtistField() throws {
            let library = try TestLibrary()
            var track = FullTrack(url: URL(fileURLWithPath: "/Music/x.mp3"))

            track.artist = "Artist"
            #expect(library.manager.resolvedAlbumArtistField(for: track) == "Artist")
            track.albumArtist = "Boss"
            #expect(library.manager.resolvedAlbumArtistField(for: track) == "Boss")
            track.albumArtist = ""
            #expect(library.manager.resolvedAlbumArtistField(for: track) == "Artist")
            track.artist = "Unknown Artist"
            #expect(library.manager.resolvedAlbumArtistField(for: track) == nil)
            track.artist = ""
            #expect(library.manager.resolvedAlbumArtistField(for: track) == nil)
        }

        @Test("an artist takes an image when it has none and keeps the one it has")
        func artistArtwork() throws {
            let library = try TestLibrary()
            let artist = try #require(try library.artistId("Artist"))
            let first = Data([1, 1, 1])
            let second = Data([2, 2, 2])

            try library.dbWrite { db in try library.manager.updateArtistArtwork(artist, artworkData: nil, in: db) }
            try library.dbWrite { db in try library.manager.updateArtistArtwork(artist, artworkData: Data(), in: db) }
            #expect(try library.scalar("SELECT COUNT(*) FROM artwork") == 0)

            try library.dbWrite { db in try library.manager.updateArtistArtwork(artist, artworkData: first, in: db) }
            let stored = try library.scalar("SELECT artwork_id FROM artists WHERE id = ?", [artist])
            #expect(stored != 0)

            try library.dbWrite { db in try library.manager.updateArtistArtwork(artist, artworkData: second, in: db) }
            #expect(try library.scalar("SELECT artwork_id FROM artists WHERE id = ?", [artist]) == stored)
        }
    }

    // MARK: - Albums

    @Suite("Album normalization")
    struct AlbumNormalizationTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        @Test("an album with no artist is created without an artist link")
        func albumWithoutArtist() throws {
            let library = try TestLibrary()
            let album = try library.albumId("Loose")

            #expect(album != nil)
            #expect(try library.scalar("SELECT COUNT(*) FROM album_artists") == 0)
        }

        @Test("an album with an artist is linked to it as primary at position zero")
        func albumWithArtist() throws {
            let library = try TestLibrary()
            let album = try #require(try library.albumId("Record", artist: "The Band"))

            #expect(try library.albumArtists(of: album, role: "primary") == ["The Band"])
            #expect(try library.scalar("SELECT position FROM album_artists WHERE album_id = ?", [album]) == 0)
        }

        @Test("the same title by the same artist is one album, however it is cased")
        func sameAlbumIsReused() throws {
            let library = try TestLibrary()
            let first = try library.albumId("Greatest Hits", artist: "Alpha")
            let again = try library.albumId("GREATEST HITS", artist: "alpha")

            #expect(first == again)
            #expect(try library.scalar("SELECT COUNT(*) FROM albums") == 1)
        }

        @Test("the same title by a different artist is a different album")
        func sameTitleDifferentArtist() throws {
            let library = try TestLibrary()
            let first = try library.albumId("Greatest Hits", artist: "Alpha")
            let second = try library.albumId("Greatest Hits", artist: "Beta")

            #expect(first != second)
            #expect(try library.scalar("SELECT COUNT(*) FROM albums") == 2)
        }

        @Test("an album with no artist is reused, but never takes over another artist's album")
        func unownedAlbumRules() throws {
            let library = try TestLibrary()
            let loose = try library.albumId("Loose")
            #expect(try library.albumId("Loose") == loose)

            let owned = try library.albumId("Owned", artist: "Alpha")
            let claimed = try library.albumId("Owned")
            #expect(claimed != owned)
            #expect(try library.scalar("SELECT COUNT(*) FROM albums") == 3)
        }

        @Test("'Unknown Artist' counts as no artist")
        func unknownArtistIsNoArtist() throws {
            let library = try TestLibrary()
            let first = try library.albumId("Mystery", artist: "Unknown Artist")
            let second = try library.albumId("Mystery")

            #expect(first == second)
            #expect(try library.scalar("SELECT COUNT(*) FROM album_artists") == 0)
        }

        @Test("a title the user merged away resolves to the album it was merged into")
        func aliasResolves() throws {
            let library = try TestLibrary()
            let real = try #require(try library.albumId("Real Title", artist: "Alpha"))
            let key = ScanLookupCache.albumKey(Album.normalizeTitle("Old Title"), ArtistParser.normalizeArtistName("Alpha"))
            try library.dbWrite { db in
                try db.execute(
                    sql: "INSERT INTO album_aliases (normalized_key, display_title, canonical_album_id, created_at) VALUES (?, 'Old Title', ?, ?)",
                    arguments: [key, real, Date()]
                )
            }

            #expect(try library.albumId("Old Title", artist: "Alpha") == real)
            #expect(try library.scalar("SELECT COUNT(*) FROM albums") == 1)
        }

        // MARK: Tracks and albums

        @discardableResult
        private func process(_ library: TestLibrary, _ track: FullTrack) throws -> FullTrack {
            var track = track
            try library.dbWrite { db in try library.manager.processTrackAlbum(&track, in: db) }
            return track
        }

        /// Stores a track with a release type tag and files it under its album, as a scan would.
        private func file(_ library: TestLibrary, _ title: String, releaseType: String?) throws -> Int64? {
            var track = try library.insertFullTrack(title, artist: "Alpha", album: "Foo")
            track.extendedMetadata?.releaseType = releaseType
            try library.dbWrite { db in
                try library.manager.processTrackAlbum(&track, in: db)
                try track.update(db)
            }
            return track.albumId
        }

        @Test("a single and an album sharing a title and artist stay separate")
        func releaseTypesSeparateAlbums() throws {
            let library = try TestLibrary()
            let single = try file(library, "Foo", releaseType: "single")
            let album = try file(library, "Foo", releaseType: nil)

            #expect(single != album)
            #expect(try file(library, "B-side", releaseType: "single") == single)
            #expect(try file(library, "Deep Cut", releaseType: "album") == album)
        }

        @Test("an already mixed album is split, keeping its id for the album tracks")
        func splitsMixedAlbum() throws {
            let library = try TestLibrary()
            let mixed = try #require(try library.albumId("Foo", artist: "Alpha"))
            for (title, tag) in [("Foo", "single"), ("Intro", "album")] {
                var track = try library.insertFullTrack(title, artist: "Alpha", album: "Foo", albumId: mixed)
                track.extendedMetadata?.releaseType = tag
                try library.dbWrite { db in try track.update(db) }
            }

            try library.dbWrite { db in try DatabaseManager.splitMixedReleaseAlbums(in: db) }

            #expect(try library.scalar("SELECT COUNT(*) FROM albums") == 2)
            #expect(try library.scalar("SELECT COUNT(*) FROM album_artists") == 2)
            #expect(try library.strings("SELECT title FROM tracks WHERE album_id = ?", [mixed]) == ["Intro"])
        }

        @Test("a track with no album, or the placeholder, is not given one")
        func noAlbum() throws {
            let library = try TestLibrary()
            let unknown = try process(library, library.insertFullTrack("A"))
            let empty = try process(library, library.insertFullTrack("B", album: ""))

            #expect(unknown.albumId == nil)
            #expect(empty.albumId == nil)
            #expect(try library.scalar("SELECT COUNT(*) FROM albums") == 0)
        }

        @Test("the album artist tag decides which artist owns the album")
        func albumArtistTagWins() throws {
            let library = try TestLibrary()
            let track = try process(library, library.insertFullTrack("A", artist: "Solo", album: "LP", albumArtist: "Boss"))
            let album = try #require(track.albumId)

            #expect(try library.albumArtists(of: album, role: "primary") == ["Boss"])
        }

        @Test("a compilation with no album artist is filed under Various Artists")
        func compilationIsVariousArtists() throws {
            let library = try TestLibrary()
            let first = try process(library, library.insertFullTrack("A", artist: "Alice", album: "Now", compilation: true))
            let second = try process(library, library.insertFullTrack("B", artist: "Bob", album: "Now", compilation: true))

            #expect(first.albumId == second.albumId)
            let album = try #require(first.albumId)
            #expect(try library.albumArtists(of: album, role: "primary") == ["Various Artists"])
        }

        @Test("without an album artist one listed artist owns the album and the others are featured")
        func listedArtistsShareAnAlbum() throws {
            let library = try TestLibrary()
            let track = try process(library, library.insertFullTrack("A", artist: "Lead; Guest", album: "Duo"))
            let album = try #require(track.albumId)

            // Which of them is primary follows the parser's output order, which is not stable yet.
            let primary = try library.albumArtists(of: album, role: "primary")
            let featured = try library.albumArtists(of: album, role: "featured")
            #expect(primary.count == 1)
            #expect(featured.count == 1)
            #expect(Set(primary + featured) == ["Lead", "Guest"])
        }

        @Test("two tracks of one album land in the same album row")
        func tracksShareAnAlbum() throws {
            let library = try TestLibrary()
            let first = try process(library, library.insertFullTrack("A", artist: "Band", album: "LP"))
            let second = try process(library, library.insertFullTrack("B", artist: "Band", album: "LP"))

            #expect(first.albumId != nil)
            #expect(first.albumId == second.albumId)
            #expect(try library.scalar("SELECT COUNT(*) FROM albums") == 1)
        }

        @Test("the album takes its year from the first track that has a plausible one and then keeps it")
        func albumYear() throws {
            let library = try TestLibrary()
            let early = try process(library, library.insertFullTrack("A", artist: "Band", album: "LP", year: "1850"))
            let album = try #require(early.albumId)
            #expect(try library.dbRead { db in try Album.fetchOne(db, key: album)?.releaseYear } == nil)

            try process(library, library.insertFullTrack("B", artist: "Band", album: "LP", year: "1999"))
            #expect(try library.dbRead { db in try Album.fetchOne(db, key: album)?.releaseYear } == 1999)

            try process(library, library.insertFullTrack("C", artist: "Band", album: "LP", year: "2005"))
            #expect(try library.dbRead { db in try Album.fetchOne(db, key: album)?.releaseYear } == 1999)
        }

        // MARK: Album artwork

        @Test("album artwork is set once, and replaced only when asked, without orphaning the old cover's tracks")
        func albumArtwork() throws {
            let library = try TestLibrary()
            let album = try library.addAlbum("Cover", totalTracks: 2)
            let relying = try library.insertFullTrack("Relies", albumId: album)
            let overriding = try library.insertFullTrack("Overrides", albumId: album)
            let manager = library.manager
            let first = Data([1, 2, 3])
            let second = Data([4, 5, 6])

            func currentCover() throws -> Int {
                try library.scalar("SELECT COALESCE(artwork_id, 0) FROM albums WHERE id = ?", [album])
            }

            // Nothing to store.
            try library.dbWrite { db in try manager.updateAlbumArtwork(album, artworkData: nil, in: db) }
            try library.dbWrite { db in try manager.updateAlbumArtwork(album, artworkData: Data(), in: db) }
            #expect(try currentCover() == 0)

            // First cover is stored.
            try library.dbWrite { db in try manager.updateAlbumArtwork(album, artworkData: first, in: db) }
            let firstId = try currentCover()
            #expect(firstId != 0)

            // The same cover again, or a different one without permission to replace, changes nothing.
            try library.dbWrite { db in try manager.updateAlbumArtwork(album, artworkData: first, replacingExisting: true, in: db) }
            try library.dbWrite { db in try manager.updateAlbumArtwork(album, artworkData: second, in: db) }
            #expect(try currentCover() == firstId)
            #expect(try library.scalar("SELECT COUNT(*) FROM artwork") == 1)

            // One track already carries the new image as its own.
            let secondId = try library.dbWrite { db in try ArtworkStore.intern(second, in: db) }
            try library.dbWrite { db in
                try db.execute(sql: "UPDATE tracks SET track_artwork_id = ? WHERE id = ?", arguments: [secondId, overriding.trackId])
            }

            try library.dbWrite { db in try manager.updateAlbumArtwork(album, artworkData: second, replacingExisting: true, in: db) }

            #expect(try currentCover() == Int(secondId))
            // The track that relied on the old cover keeps it as its own, so it survives.
            #expect(try library.scalar("SELECT track_artwork_id FROM tracks WHERE id = ?", [relying.trackId]) == firstId)
            #expect(try library.scalar("SELECT COUNT(*) FROM artwork WHERE id = ?", [firstId]) == 1)
            // The track that held the new image as an override no longer needs one.
            #expect(try library.scalar("SELECT COUNT(*) FROM tracks WHERE id = ? AND track_artwork_id IS NULL", [overriding.trackId]) == 1)
        }

        @Test("replacing a cover nothing else uses removes the old image")
        func replacedCoverIsReleased() throws {
            let library = try TestLibrary()
            let album = try library.addAlbum("Cover", totalTracks: 0)
            let manager = library.manager

            try library.dbWrite { db in try manager.updateAlbumArtwork(album, artworkData: Data([1]), in: db) }
            try library.dbWrite { db in try manager.updateAlbumArtwork(album, artworkData: Data([2]), replacingExisting: true, in: db) }

            #expect(try library.scalar("SELECT COUNT(*) FROM artwork") == 1)
            #expect(try library.scalar("SELECT COUNT(*) FROM artwork WHERE data = ?", [Data([2])]) == 1)
        }
    }

    // MARK: - Genres

    @Suite("Genre normalization")
    struct GenreNormalizationTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        private func genres(_ library: TestLibrary) throws -> [String] {
            try library.strings("SELECT name FROM genres ORDER BY name")
        }

        @Test("genres split on semicolons and slashes and are trimmed")
        func splitting() throws {
            let library = try TestLibrary()
            let track = try library.insertFullTrack("A", genre: "Rock; Pop/ Jazz ;")

            try library.dbWrite { db in try library.manager.processTrackGenres(track, in: db) }

            #expect(try genres(library) == ["Jazz", "Pop", "Rock"], "genre rows")
            #expect(try library.scalar("SELECT COUNT(*) FROM track_genres WHERE track_id = ?", [track.trackId]) == 3, "links")
        }

        @Test("a genre used by several tracks is one row")
        func sharedGenres() throws {
            let library = try TestLibrary()
            let first = try library.insertFullTrack("A", genre: "Rock; Pop")
            let second = try library.insertFullTrack("B", genre: "Rock")

            try library.dbWrite { db in try library.manager.processTrackGenres(first, in: db) }
            try library.dbWrite { db in try library.manager.processTrackGenres(second, in: db) }

            #expect(try genres(library) == ["Pop", "Rock"], "genre rows")
            #expect(try library.scalar("SELECT COUNT(*) FROM track_genres") == 3, "links")
        }

        @Test("no genre, or the placeholder, creates nothing")
        func placeholders() throws {
            let library = try TestLibrary()
            let unknown = try library.insertFullTrack("A")
            let empty = try library.insertFullTrack("B", genre: "")
            let blank = try library.insertFullTrack("C", genre: " ; / ")

            for track in [unknown, empty, blank] {
                try library.dbWrite { db in try library.manager.processTrackGenres(track, in: db) }
            }

            #expect(try genres(library).isEmpty)
        }

        @Test("a scan cache lets repeated genres skip the lookup")
        func cache() throws {
            let library = try TestLibrary()
            let cache = ScanLookupCache()
            let first = try library.insertFullTrack("A", genre: "Rock")
            let second = try library.insertFullTrack("B", genre: "Rock")

            try library.dbWrite { db in try library.manager.processTrackGenres(first, in: db, cache: cache) }
            try library.dbWrite { db in try library.manager.processTrackGenres(second, in: db, cache: cache) }

            #expect(try genres(library) == ["Rock"])
            #expect(cache.genres["Rock"] != nil)
        }
    }

    // MARK: - Statistics and queries

    @Suite("Library statistics and queries")
    struct LibraryQueryTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        @Test("artist and album counts leave out duplicates")
        func statsIgnoreDuplicates() throws {
            let library = try TestLibrary()
            let album = try library.addAlbum("LP", totalTracks: 99)
            let keeper = try library.insertFullTrack("One", artist: "Band", album: "LP", albumId: album)
            let duplicate = try library.insertFullTrack("One", artist: "Band", album: "LP", albumId: album)
            try library.dbWrite { db in
                try library.manager.processTrackArtists(keeper, in: db)
                try library.manager.processTrackArtists(duplicate, in: db)
                try db.execute(sql: "UPDATE tracks SET is_duplicate = 1 WHERE id = ?", arguments: [duplicate.trackId])
            }

            try library.dbWrite { db in try library.manager.updateEntityStats(in: db) }

            #expect(try library.scalar("SELECT total_tracks FROM artists WHERE name = 'Band'") == 1)
            #expect(try library.scalar("SELECT total_tracks FROM albums WHERE id = ?", [album]) == 1)
        }

        @Test("unchanged counts are not written again")
        func unchangedStatsAreLeftAlone() throws {
            let library = try TestLibrary()
            try library.addAlbum("LP", totalTracks: nil)
            try library.dbWrite { db in try library.manager.updateEntityStats(in: db) }

            let changes = try library.dbWrite { db -> Int in
                let before = db.totalChangesCount
                try library.manager.updateEntityStats(in: db)
                return db.totalChangesCount - before
            }

            #expect(changes == 0)
        }

        @Test("cached release types follow album changes")
        func releaseTypeCacheIsInvalidated() throws {
            let library = try TestLibrary()
            let album = try library.addAlbum("LP", totalTracks: nil)
            #expect(library.manager.getReleaseTypes()[album] == .album)

            try library.dbWrite { db in
                try db.execute(sql: "UPDATE albums SET album_type = ? WHERE id = ?", arguments: [ReleaseType.ep.rawValue, album])
            }

            #expect(library.manager.getReleaseTypes()[album] == .ep)
        }
    }

    // MARK: - Compilations

    @Suite("Compilation album normalization")
    struct CompilationNormalizationTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        /// Two albums called "Hits": `first` holds two tracks, `second` one.
        private struct Setup {
            let library: TestLibrary
            let first: Int64
            let second: Int64
            let tracks: [FullTrack]
        }

        private func makeSetup(
            compilation: Bool = true,
            artists: [String] = ["Alice", "Bob", "Carol"],
            directories: [String] = ["/Music/Comp", "/Music/Comp", "/Music/Comp"]
        ) throws -> Setup {
            let library = try TestLibrary()
            let first = try library.addAlbum("Hits", totalTracks: 2)
            let second = try library.addAlbum("Hits", totalTracks: 1)
            func track(_ title: String, _ index: Int, in album: Int64) throws -> FullTrack {
                try library.insertFullTrack(
                    title, artist: artists[index], album: "Hits", compilation: compilation,
                    albumId: album, directory: directories[index]
                )
            }
            let tracks = [
                try track("One", 0, in: first),
                try track("Two", 1, in: first),
                try track("Three", 2, in: second)
            ]
            return Setup(library: library, first: first, second: second, tracks: tracks)
        }

        private func albumOf(_ library: TestLibrary, _ track: FullTrack) throws -> Int {
            try library.scalar("SELECT COALESCE(album_id, 0) FROM tracks WHERE id = ?", [track.trackId])
        }

        @Test("compilation tracks of one folder and title are gathered under the album with most tracks")
        func gathersCompilation() async throws {
            let setup = try makeSetup()

            try await setup.library.manager.normalizeCompilationAlbums()

            for track in setup.tracks {
                #expect(try albumOf(setup.library, track) == Int(setup.first))
            }
            #expect(try setup.library.albumArtists(of: setup.first, role: "primary") == ["Various Artists"])
            #expect(try setup.library.albumArtists(of: setup.first, role: "featured") == ["Alice", "Bob", "Carol"])
        }

        @Test("a compilation by one artist is gathered without a Various Artists entry, ties going to the older album")
        func singleArtistCompilation() async throws {
            let library = try TestLibrary()
            let first = try library.addAlbum("Hits", totalTracks: 1)
            let second = try library.addAlbum("Hits", totalTracks: 1)
            func track(_ title: String, in album: Int64) throws -> FullTrack {
                try library.insertFullTrack(
                    title, artist: "Alice", album: "Hits", compilation: true, albumId: album, directory: "/Music/C"
                )
            }
            let one = try track("One", in: first)
            let two = try track("Two", in: second)

            try await library.manager.normalizeCompilationAlbums()

            #expect(try albumOf(library, one) == Int(first))
            #expect(try albumOf(library, two) == Int(first))
            #expect(try library.albumArtists(of: first, role: "primary") == ["Alice"])
            #expect(try library.scalar("SELECT COUNT(*) FROM album_artists WHERE album_id = ?", [first]) == 1)
        }

        @Test("albums that merely share a title and folder are left alone unless flagged as compilations")
        func ordinaryAlbumsAreUntouched() async throws {
            let setup = try makeSetup(compilation: false)

            try await setup.library.manager.normalizeCompilationAlbums()

            #expect(try albumOf(setup.library, setup.tracks[2]) == Int(setup.second))
        }

        @Test("every album in the group must be flagged, not just some")
        func partiallyFlaggedIsUntouched() async throws {
            let setup = try makeSetup()
            try setup.library.dbWrite { db in
                try db.execute(sql: "UPDATE tracks SET compilation = 0 WHERE id = ?", arguments: [setup.tracks[2].trackId])
            }

            try await setup.library.manager.normalizeCompilationAlbums()

            #expect(try albumOf(setup.library, setup.tracks[2]) == Int(setup.second))
        }

        @Test("tracks in different folders are not grouped")
        func differentFoldersAreUntouched() async throws {
            let setup = try makeSetup(directories: ["/Music/One", "/Music/One", "/Music/Two"])

            try await setup.library.manager.normalizeCompilationAlbums()

            #expect(try albumOf(setup.library, setup.tracks[2]) == Int(setup.second))
        }

        @Test("duplicates do not take part")
        func duplicatesAreIgnored() async throws {
            let setup = try makeSetup()
            try setup.library.dbWrite { db in
                try db.execute(sql: "UPDATE tracks SET is_duplicate = 1 WHERE id = ?", arguments: [setup.tracks[2].trackId])
            }

            try await setup.library.manager.normalizeCompilationAlbums()

            #expect(try albumOf(setup.library, setup.tracks[2]) == Int(setup.second))
        }
    }
}
