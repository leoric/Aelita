import Foundation
import GRDB
import Testing
@testable import Aelita

// The sidebar's category lists and the Home grids are plain SQL aggregates, so these tests build a
// small library and check names, counts, ordering, the "Unknown" buckets and the effect of the
// hide-duplicates preference.

private extension TestLibrary {
    func dbWrite<T>(_ body: (Database) throws -> T) throws -> T { try queue.write(body) }

    @discardableResult
    func insertFullTrack(
        _ title: String,
        artist: String = "Artist",
        album: String = "Album",
        albumArtist: String? = nil,
        composer: String = "Composer",
        genre: String = "Genre",
        year: String = "2000",
        duration: Double = 200,
        albumId: Int64? = nil,
        isDuplicate: Bool = false
    ) throws -> FullTrack {
        var track = FullTrack(url: URL(fileURLWithPath: "/Music/Dir/\(title)-\(UUID().uuidString).mp3"))
        track.title = title
        track.artist = artist
        track.album = album
        track.albumArtist = albumArtist
        track.composer = composer
        track.genre = genre
        track.year = year
        track.duration = duration
        track.albumId = albumId
        track.isDuplicate = isDuplicate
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
    func addArtist(_ name: String) throws -> Int64 {
        try dbWrite { db in
            try db.execute(
                sql: "INSERT INTO artists (name, normalized_name, sort_name, created_at, updated_at) VALUES (?, ?, ?, ?, ?)",
                arguments: [name, ArtistParser.normalizeArtistName(name), name, Date(), Date()]
            )
            return db.lastInsertedRowID
        }
    }

    func link(_ track: FullTrack, to artist: Int64, role: String) throws {
        try dbWrite { db in
            try db.execute(
                sql: "INSERT INTO track_artists (track_id, artist_id, role, position) VALUES (?, ?, ?, 0)",
                arguments: [track.trackId, artist, role]
            )
        }
    }

    func linkAlbum(_ album: Int64, to artist: Int64) throws {
        try dbWrite { db in
            try db.execute(
                sql: "INSERT INTO album_artists (album_id, artist_id, role, position) VALUES (?, ?, 'primary', 0)",
                arguments: [album, artist]
            )
        }
    }
}

private func summary(_ items: [LibraryFilterItem]) -> [String] { items.map { "\($0.name):\($0.count)" } }

extension SharedState {
    // MARK: - Filter items

    @Suite("Category filter items")
    struct FilterItemTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        /// Each artist-like list only counts its own role, and adds an "Unknown" row when tracks need one.
        private func roleList(
            role: String,
            configure: (inout FullTrack) -> Void,
            list: (DatabaseManager) -> [LibraryFilterItem]
        ) throws -> (shown: [String], hidden: [String]) {
            let library = try TestLibrary()
            let beta = try library.addArtist("beta")
            let alpha = try library.addArtist("alpha")
            let other = try library.addArtist("other")

            let first = try library.insertFullTrack("One")
            let second = try library.insertFullTrack("Two")
            let copy = try library.insertFullTrack("Two copy", isDuplicate: true)
            let alphaTrack = try library.insertFullTrack("Three")
            let otherRole = try library.insertFullTrack("Four")
            for track in [first, second, copy] { try library.link(track, to: beta, role: role) }
            try library.link(alphaTrack, to: alpha, role: role)
            try library.link(otherRole, to: other, role: role == "artist" ? "composer" : "artist")

            var placeholder = try library.insertFullTrack("Placeholder")
            configure(&placeholder)
            try library.dbWrite { db in try placeholder.update(db) }

            let shown = HideDuplicatesSetting.with(false) { summary(list(library.manager)) }
            let hidden = HideDuplicatesSetting.with(true) { summary(list(library.manager)) }
            return (shown, hidden)
        }

        @Test("artists are counted by their artist credits, with an Unknown Artist row, in sort order")
        func artistItems() throws {
            let result = try roleList(
                role: "artist",
                configure: { $0.artist = "Unknown Artist" },
                list: { $0.getArtistFilterItems() }
            )

            #expect(result.shown == ["alpha:1", "beta:3", "Unknown Artist:1"])
            #expect(result.hidden == ["alpha:1", "beta:2", "Unknown Artist:1"])
        }

        @Test("album artists are counted by their album-artist credits, with an Unknown Album Artist row")
        func albumArtistItems() throws {
            let result = try roleList(
                role: "album_artist",
                configure: { $0.albumArtist = "Unknown Album Artist" },
                list: { $0.getAlbumArtistFilterItems() }
            )

            #expect(result.shown == ["alpha:1", "beta:3", "Unknown Album Artist:1"])
            #expect(result.hidden == ["alpha:1", "beta:2", "Unknown Album Artist:1"])
        }

        @Test("composers are counted by their composer credits, with an Unknown Composer row")
        func composerItems() throws {
            let result = try roleList(
                role: "composer",
                configure: { $0.composer = "Unknown Composer" },
                list: { $0.getComposerFilterItems() }
            )

            #expect(result.shown == ["alpha:1", "beta:3", "Unknown Composer:1"])
            #expect(result.hidden == ["alpha:1", "beta:2", "Unknown Composer:1"])
        }

        @Test("genres are counted per genre, with empty and unknown genres in one Unknown Genre row")
        func genreItems() throws {
            let library = try TestLibrary()
            for (title, genre, duplicate) in [
                ("A", "Rock", false), ("B", "Rock", false), ("C", "Jazz", false),
                ("D", "", false), ("E", "Unknown Genre", false), ("F", "Rock", true), ("G", "", true)
            ] {
                try library.insertFullTrack(title, genre: genre, isDuplicate: duplicate)
            }

            #expect(summary(HideDuplicatesSetting.with(false) { library.manager.getGenreFilterItems() })
                == ["Jazz:1", "Rock:3", "Unknown Genre:3"])
            #expect(summary(HideDuplicatesSetting.with(true) { library.manager.getGenreFilterItems() })
                == ["Jazz:1", "Rock:2", "Unknown Genre:2"])
        }

        @Test("decades group years by ten, newest first, with the unknown-year tracks in an Unknown Decade row")
        func decadeItems() throws {
            let library = try TestLibrary()
            for (index, year) in ["1985", "1989", "1991", "Unknown Year", ""].enumerated() {
                try library.insertFullTrack("T\(index)", year: year)
            }
            try library.insertFullTrack("Copy", year: "1985", isDuplicate: true)

            #expect(summary(HideDuplicatesSetting.with(false) { library.manager.getDecadeFilterItems() })
                == ["Unknown Decade:2", "1990s:1", "1980s:3"])
            #expect(summary(HideDuplicatesSetting.with(true) { library.manager.getDecadeFilterItems() })
                == ["Unknown Decade:2", "1990s:1", "1980s:2"])
        }

        @Test("years are counted one by one, newest first, with the unknown-year tracks in an Unknown Year row")
        func yearItems() throws {
            let library = try TestLibrary()
            for (index, year) in ["1985", "1985", "1991", "Unknown Year", ""].enumerated() {
                try library.insertFullTrack("T\(index)", year: year)
            }

            #expect(summary(HideDuplicatesSetting.with(false) { library.manager.getYearFilterItems() })
                == ["Unknown Year:2", "1991:1", "1985:2"])
        }

        @Test("an empty library has empty lists")
        func emptyLibrary() throws {
            let manager = try TestLibrary().manager
            #expect(manager.getArtistFilterItems().isEmpty)
            #expect(manager.getAlbumArtistFilterItems().isEmpty)
            #expect(manager.getComposerFilterItems().isEmpty)
            #expect(manager.getGenreFilterItems().isEmpty)
            #expect(manager.getDecadeFilterItems().isEmpty)
            #expect(manager.getYearFilterItems().isEmpty)
        }
    }

    // MARK: - Home entities

    @Suite("Home entities")
    struct EntityTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        @Test("artist entities carry a live track count for the role, in sort order, and skip artists with no tracks")
        func artistEntities() throws {
            let library = try TestLibrary()
            let beta = try library.addArtist("beta")
            let alpha = try library.addArtist("alpha")
            try library.addArtist("idle")
            let composer = try library.addArtist("composer")
            let first = try library.insertFullTrack("One")
            let second = try library.insertFullTrack("Two")
            let copy = try library.insertFullTrack("Copy", isDuplicate: true)
            for track in [first, second, copy] { try library.link(track, to: beta, role: "artist") }
            try library.link(first, to: alpha, role: "artist")
            try library.link(first, to: composer, role: "composer")

            let shown = HideDuplicatesSetting.with(false) { library.manager.getArtistEntities() }
            let hidden = HideDuplicatesSetting.with(true) { library.manager.getArtistEntities() }
            let composers = HideDuplicatesSetting.with(false) { library.manager.getArtistEntities(role: "composer") }

            #expect(shown.map(\.name) == ["alpha", "beta"])
            #expect(shown.map(\.trackCount) == [1, 3])
            #expect(hidden.map(\.trackCount) == [1, 2])
            #expect(composers.map(\.name) == ["composer"])
        }

        @Test("an artist's picture is shown when it was fetched, or when fetching is off")
        func artistEntityArtwork() throws {
            let library = try TestLibrary()
            let fetched = try library.addArtist("fetched")
            let embedded = try library.addArtist("embedded")
            let cover = Data([7, 7])
            try library.dbWrite { db in
                let artwork = try ArtworkStore.intern(cover, in: db)
                try db.execute(
                    sql: "UPDATE artists SET artwork_id = ?, image_source = 'musicbrainz' WHERE id = ?",
                    arguments: [artwork, fetched]
                )
                try db.execute(sql: "UPDATE artists SET artwork_id = ? WHERE id = ?", arguments: [artwork, embedded])
            }
            for artist in [fetched, embedded] {
                try library.link(try library.insertFullTrack("Song \(artist)"), to: artist, role: "artist")
            }

            let entities = HideDuplicatesSetting.with(false) { library.manager.getArtistEntities() }
            let byName = Dictionary(uniqueKeysWithValues: entities.map { ($0.name, $0.artworkReference?.loadData()) })

            #expect(byName["fetched"] == cover)
            #expect(byName["embedded"] == (ArtistBioManager.shared.isArtistInfoFetchEnabled ? nil : cover))
        }

        @Test("album entities count live tracks, take the artist from the album first, and skip empty albums")
        func albumEntities() throws {
            let library = try TestLibrary()
            let primary = try library.addArtist("Primary")
            let withArtist = try library.addAlbum("A with artist", totalTracks: 99)
            let tagged = try library.addAlbum("B tagged", totalTracks: 1)
            let fallback = try library.addAlbum("C fallback", totalTracks: 1)
            try library.addAlbum("D empty", totalTracks: 5)
            try library.linkAlbum(withArtist, to: primary)
            try library.dbWrite { db in try db.execute(sql: "UPDATE albums SET release_year = 1999 WHERE id = ?", arguments: [withArtist]) }
            try library.insertFullTrack("A1", artist: "Someone Else", album: "A with artist", duration: 100, albumId: withArtist)
            try library.insertFullTrack("A2", album: "A with artist", duration: 50, albumId: withArtist)
            try library.insertFullTrack("A3", album: "A with artist", duration: 25, albumId: withArtist, isDuplicate: true)
            try library.insertFullTrack("B1", artist: "Track Artist", album: "B tagged", albumArtist: "Tag Album Artist", albumId: tagged)
            try library.insertFullTrack("C1", artist: "Track Artist", album: "C fallback", albumId: fallback)

            let shown = HideDuplicatesSetting.with(false) { library.manager.getAlbumEntities() }
            let hidden = HideDuplicatesSetting.with(true) { library.manager.getAlbumEntities() }

            #expect(shown.map(\.name) == ["A with artist", "B tagged", "C fallback"])
            #expect(shown.map(\.trackCount) == [3, 1, 1])
            #expect(hidden.map(\.trackCount) == [2, 1, 1])
            #expect(shown.map(\.artistName) == ["Primary", "Tag Album Artist", "Track Artist"])
            #expect(shown.map(\.year) == ["1999", "", ""])
            #expect(shown[0].duration == 175)
            #expect(hidden[0].duration == 150)
            #expect(shown[0].albumId == withArtist)
        }
    }
}
