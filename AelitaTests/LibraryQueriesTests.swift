import Foundation
import GRDB
import Testing
@testable import Aelita

// The read side of the library: lookups by id and path, the lists behind the sidebar filters, and
// the counts shown in the UI. Most of them depend on the "hide duplicates" preference, so those
// tests pin it explicitly.

private extension TestLibrary {
    func dbRead<T>(_ body: (Database) throws -> T) throws -> T { try queue.read(body) }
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
        directory: String = "/Music/Dir",
        path: String? = nil,
        trackNumber: Int? = nil,
        discNumber: Int? = nil,
        playCount: Int = 0,
        fileSize: Int64? = nil,
        isDuplicate: Bool = false
    ) throws -> FullTrack {
        let location = path ?? "\(directory)/\(title)-\(UUID().uuidString).mp3"
        var track = FullTrack(url: URL(fileURLWithPath: location))
        track.title = title
        track.artist = artist
        track.album = album
        track.albumArtist = albumArtist
        track.composer = composer
        track.genre = genre
        track.year = year
        track.duration = duration
        track.albumId = albumId
        track.trackNumber = trackNumber
        track.discNumber = discNumber
        track.playCount = playCount
        track.fileSize = fileSize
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
    func addArtist(_ name: String, totalTracks: Int = 0) throws -> Int64 {
        try dbWrite { db in
            try db.execute(
                sql: """
                    INSERT INTO artists (name, normalized_name, sort_name, total_tracks, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                arguments: [name, ArtistParser.normalizeArtistName(name), name, totalTracks, Date(), Date()]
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

    @discardableResult
    func setAlbumArtwork(_ album: Int64, _ bytes: [UInt8]) throws -> Int64 {
        try dbWrite { db in
            let artwork = try ArtworkStore.intern(Data(bytes), in: db)
            try db.execute(sql: "UPDATE albums SET artwork_id = ? WHERE id = ?", arguments: [artwork, album])
            return artwork
        }
    }
}

private func id(_ track: FullTrack) throws -> Int64 { try #require(track.trackId) }

extension SharedState {
    // MARK: - Lookups by id, path and filename

    @Suite("Track lookups")
    struct TrackLookupTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        @Test("tracks are fetched by id, ignoring ids that do not exist")
        func byIds() throws {
            let library = try TestLibrary()
            let first = try library.insertFullTrack("A")
            let second = try library.insertFullTrack("B")
            try library.insertFullTrack("C")

            let tracks = library.manager.getTracks(byIds: [try id(first), try id(second), 99_999])

            #expect(Set(tracks.map(\.title)) == ["A", "B"])
            #expect(library.manager.getTracks(byIds: []).isEmpty)
        }

        @Test("tracks with artwork come back in the order requested, with their own or their album's cover")
        func withArtworkKeepsOrder() throws {
            let library = try TestLibrary()
            let album = try library.addAlbum("LP", totalTracks: 2)
            let albumCover = Data([1, 1])
            let ownCover = Data([2, 2])
            try library.setAlbumArtwork(album, [1, 1])
            let relying = try library.insertFullTrack("Relying", albumId: album)
            let overriding = try library.insertFullTrack("Overriding", albumId: album)
            let loose = try library.insertFullTrack("Loose")
            try library.dbWrite { db in
                let own = try ArtworkStore.intern(ownCover, in: db)
                try db.execute(sql: "UPDATE tracks SET track_artwork_id = ? WHERE id = ?", arguments: [own, overriding.trackId])
            }

            let tracks = library.manager.getTracksWithArtwork(byIds: [try id(loose), try id(relying), try id(overriding)])

            #expect(tracks.map(\.title) == ["Loose", "Relying", "Overriding"])
            #expect(tracks[0].artworkData == nil)
            #expect(tracks[1].artworkData == albumCover)
            #expect(tracks[2].artworkData == ownCover)
        }

        @Test("a saved playback reference resolves by id, falls back to the path, and is dropped when neither matches")
        func resolveReferences() throws {
            let library = try TestLibrary()
            let known = try library.insertFullTrack("Known")
            let moved = try library.insertFullTrack("Moved")
            let knownTrack = try #require(library.manager.getTracks(byIds: [try id(known)]).first)
            let movedTrack = try #require(library.manager.getTracks(byIds: [try id(moved)]).first)

            let byId = PlaybackSession.TrackReference(knownTrack)
            let stalePath = "{\"databaseID\": 99999, \"path\": \"\(movedTrack.url.path)\"}"
            let byPath = try JSONDecoder().decode(PlaybackSession.TrackReference.self, from: Data(stalePath.utf8))
            let gone = try JSONDecoder().decode(
                PlaybackSession.TrackReference.self,
                from: Data("{\"databaseID\": null, \"path\": \"/nowhere.mp3\"}".utf8)
            )

            let resolved = try library.manager.resolveTrackReferences([byId, byPath, gone])

            #expect(resolved[byId]?.title == "Known")
            #expect(resolved[byPath]?.title == "Moved")
            #expect(resolved[gone] == nil)
            #expect(try library.manager.resolveTrackReferences([]).isEmpty)
        }

        @Test("a track is found by exact path, then by path ignoring case, and otherwise not at all")
        func byPath() async throws {
            let library = try TestLibrary()
            try library.insertFullTrack("Song", path: "/Music/Dir/Song.mp3")

            #expect(await library.manager.findTrackByPath("/Music/Dir/Song.mp3")?.title == "Song")
            #expect(await library.manager.findTrackByPath("/music/dir/SONG.MP3")?.title == "Song")
            #expect(await library.manager.findTrackByPath("/Music/Dir/Other.mp3") == nil)
        }

        @Test("tracks are found by file name ignoring case, and a name shared by two files is left out")
        func byFilename() async throws {
            let library = try TestLibrary()
            try library.insertFullTrack("Unique", path: "/Music/A/Unique.mp3")
            try library.insertFullTrack("First", path: "/Music/A/Shared.mp3")
            try library.insertFullTrack("Second", path: "/Music/B/shared.MP3")

            let found = await library.manager.findTracksByFilenames(["unique.MP3", "SHARED.mp3", "absent.mp3"])

            #expect(Array(found.keys) == ["unique.mp3"])
            #expect(found["unique.mp3"]?.title == "Unique")
        }

        @Test("an artist is found by name, ignoring case")
        func artistLookup() throws {
            let library = try TestLibrary()
            let artist = try library.addArtist("Some Artist")

            #expect(library.manager.getArtistId(for: "Some Artist") == artist)
            #expect(library.manager.getArtistId(for: "SOME ARTIST") == artist)
            #expect(library.manager.getArtistId(for: "Nobody") == nil)
        }
    }

    // MARK: - Totals

    @Suite("Library totals")
    struct LibraryTotalsTests {
        @Test("counts and duration follow the hide-duplicates preference")
        func countsAndDuration() throws {
            let library = try TestLibrary()
            try library.insertFullTrack("A", duration: 100)
            try library.insertFullTrack("B", duration: 200)
            try library.insertFullTrack("B copy", duration: 300, isDuplicate: true)

            let shown = HideDuplicatesSetting.with(false) { (library.manager.getTotalTrackCount(), library.manager.getTotalDuration()) }
            let hidden = HideDuplicatesSetting.with(true) { (library.manager.getTotalTrackCount(), library.manager.getTotalDuration()) }

            #expect(shown.0 == 3)
            #expect(shown.1 == 600)
            #expect(hidden.0 == 2)
            #expect(hidden.1 == 300)
        }

        @Test("file size sums known sizes and follows the preference")
        func fileSize() throws {
            let library = try TestLibrary()
            try library.insertFullTrack("A", fileSize: 100)
            try library.insertFullTrack("B", fileSize: nil)
            try library.insertFullTrack("C", fileSize: 200, isDuplicate: true)

            #expect(HideDuplicatesSetting.with(false) { library.manager.getTotalFileSize() } == 300)
            #expect(HideDuplicatesSetting.with(true) { library.manager.getTotalFileSize() } == 100)
        }

        @Test("tracks are counted per format, case-insensitively, with extensionless files under '(none)'")
        func formats() throws {
            let library = try TestLibrary()
            try library.insertFullTrack("A", path: "/Music/Dir/a.MP3")
            try library.insertFullTrack("B", path: "/Music/Dir/b.mp3")
            try library.insertFullTrack("C", path: "/Music/Dir/c.flac")
            try library.insertFullTrack("D", path: "/Music/Dir/noextension")

            let counts = HideDuplicatesSetting.with(false) { library.manager.getTrackCountsByFormat() }

            #expect(counts == ["mp3": 2, "flac": 1, "(none)": 1])
        }

        @Test("only artists and albums that still have tracks are counted")
        func entityCounts() throws {
            let library = try TestLibrary()
            try library.addArtist("Active", totalTracks: 3)
            try library.addArtist("Empty", totalTracks: 0)
            try library.addAlbum("Active", totalTracks: 2)
            try library.addAlbum("Empty", totalTracks: 0)

            #expect(library.manager.getArtistCount() == 1)
            #expect(library.manager.getAlbumCount() == 1)
        }

        @Test("all tracks come back in title order")
        func allTracks() throws {
            let library = try TestLibrary()
            for title in ["C", "A", "B"] { try library.insertFullTrack(title) }

            let titles = HideDuplicatesSetting.with(false) { library.manager.getAllTracks().map(\.title) }

            #expect(titles == ["A", "B", "C"])
        }

        @Test("the tracks of a folder are listed by folder id")
        func tracksForFolder() throws {
            let library = try TestLibrary()
            for title in ["B", "A"] { try library.insertFullTrack(title) }

            let titles = HideDuplicatesSetting.with(false) { library.manager.getTracksForFolder(library.folderId).map(\.title) }

            #expect(titles == ["A", "B"])
            #expect(library.manager.getTracksForFolder(99_999).isEmpty)
        }

        @Test("duplicates are filtered out of a query only when the preference is on")
        func duplicateFilter() throws {
            let library = try TestLibrary()
            try library.insertFullTrack("Original")
            try library.insertFullTrack("Copy", isDuplicate: true)

            func count() throws -> Int {
                try library.dbRead { db in try library.manager.applyDuplicateFilter(Track.all()).fetchCount(db) }
            }

            #expect(try HideDuplicatesSetting.with(false) { try count() } == 2)
            #expect(try HideDuplicatesSetting.with(true) { try count() } == 1)
        }
    }

    // MARK: - Folder paths

    @Suite("Folder path queries")
    struct FolderPathQueryTests {
        @Test("only tracks directly in the folder are returned, and wildcards in the path match literally")
        func immediateTracks() throws {
            let library = try TestLibrary()
            try library.insertFullTrack("InFolder", directory: "/Music/100%_pure")
            try library.insertFullTrack("Nested", directory: "/Music/100%_pure/Sub")
            try library.insertFullTrack("Lookalike", directory: "/Music/100Xpure")
            try library.insertFullTrack("Sibling", directory: "/Music/100%_pure2")

            let titles = HideDuplicatesSetting.with(false) {
                library.manager.getImmediateTracksForFolderPath("/Music/100%_pure").map(\.title)
            }
            let count = HideDuplicatesSetting.with(false) { library.manager.getImmediateTrackCountForFolderPath("/Music/100%_pure") }

            #expect(titles == ["InFolder"])
            #expect(count == 1)
        }

        @Test("the folder count follows the hide-duplicates preference")
        func immediateCountPreference() throws {
            let library = try TestLibrary()
            try library.insertFullTrack("Original", directory: "/Music/Dir")
            try library.insertFullTrack("Copy", directory: "/Music/Dir", isDuplicate: true)

            #expect(HideDuplicatesSetting.with(false) { library.manager.getImmediateTrackCountForFolderPath("/Music/Dir") } == 2)
            #expect(HideDuplicatesSetting.with(true) { library.manager.getImmediateTrackCountForFolderPath("/Music/Dir") } == 1)
        }

        @Test("tracks are counted per parent folder")
        func countsByFolder() throws {
            let library = try TestLibrary()
            try library.insertFullTrack("A", directory: "/Music/One")
            try library.insertFullTrack("B", directory: "/Music/One")
            try library.insertFullTrack("C", directory: "/Music/Two")

            let counts = HideDuplicatesSetting.with(false) { library.manager.getTrackCountsByFolderPath() }

            #expect(counts == ["/Music/One": 2, "/Music/Two": 1])
        }
    }

    // MARK: - Distinct values and tracks by filter

    @Suite("Library filter queries")
    struct FilterQueryTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        private func titles(_ tracks: [Track]) -> [String] { tracks.map(\.title) }

        @Test("tracks by genre, with the unknown bucket covering empty genres, in title order")
        func tracksByGenre() throws {
            let library = try TestLibrary()
            try library.insertFullTrack("B", genre: "Rock")
            try library.insertFullTrack("A", genre: "Rock")
            try library.insertFullTrack("C", genre: "Jazz")
            try library.insertFullTrack("E", genre: "")
            try library.insertFullTrack("D", genre: "Unknown Genre")

            HideDuplicatesSetting.with(false) {
                #expect(titles(library.manager.getTracksByFilterType(.genres, value: "Rock")) == ["A", "B"])
                #expect(titles(library.manager.getTracksByFilterType(.genres, value: "Unknown Genre")) == ["D", "E"])
                #expect(library.manager.getTracksByFilterType(.genres, value: "Missing").isEmpty)
            }
        }

        @Test("tracks by year and by decade, including the unknown buckets")
        func tracksByYearAndDecade() throws {
            let library = try TestLibrary()
            for year in ["1979", "1980", "1985", "1989", "1990", "Unknown Year", ""] {
                try library.insertFullTrack("Y\(year.isEmpty ? "none" : year)", year: year)
            }

            HideDuplicatesSetting.with(false) {
                #expect(titles(library.manager.getTracksByFilterType(.years, value: "1985")) == ["Y1985"])
                #expect(titles(library.manager.getTracksByFilterType(.years, value: "Unknown Year")) == ["YUnknown Year", "Ynone"])
                #expect(titles(library.manager.getTracksByFilterType(.decades, value: "1980s")) == ["Y1980", "Y1985", "Y1989"])
                #expect(titles(library.manager.getTracksByFilterType(.decades, value: "Unknown Decade")) == ["YUnknown Year", "Ynone"])
                #expect(library.manager.getTracksByFilterType(.decades, value: "nonsense").isEmpty)
            }
        }

        @Test("tracks by album prefer the id, because titles are not unique")
        func tracksByAlbum() throws {
            let library = try TestLibrary()
            let first = try library.addAlbum("Hits", totalTracks: 1)
            let second = try library.addAlbum("Hits", totalTracks: 1)
            try library.insertFullTrack("One", album: "Hits", albumId: first)
            try library.insertFullTrack("Two", album: "Hits", albumId: second)

            HideDuplicatesSetting.with(false) {
                #expect(titles(library.manager.getTracksByFilterType(.albums, value: "Hits", albumId: second)) == ["Two"])
                #expect(titles(library.manager.getTracksByFilterType(.albums, value: "Hits")) == ["One", "Two"])
            }
        }

        @Test("tracks by artist include every role the artist has, and the placeholder reads the plain column")
        func tracksByArtist() throws {
            let library = try TestLibrary()
            let artist = try library.addArtist("Person")
            let performed = try library.insertFullTrack("Performed")
            let composed = try library.insertFullTrack("Composed")
            try library.insertFullTrack("Unrelated")
            try library.insertFullTrack("Anonymous", artist: "Unknown Artist")
            try library.link(performed, to: artist, role: "artist")
            try library.link(composed, to: artist, role: "composer")

            HideDuplicatesSetting.with(false) {
                #expect(titles(library.manager.getTracksByFilterType(.artists, value: "Person")) == ["Composed", "Performed"])
                #expect(titles(library.manager.getTracksByFilterType(.artists, value: "PERSON")) == ["Composed", "Performed"])
                #expect(titles(library.manager.getTracksByFilterType(.artists, value: "Unknown Artist")) == ["Anonymous"])
                #expect(library.manager.getTracksByFilterType(.artists, value: "Nobody").isEmpty)
            }
        }

        @Test("the contains lookup respects the role of the filter type")
        func tracksContainingByRole() throws {
            let library = try TestLibrary()
            let artist = try library.addArtist("Person")
            let performed = try library.insertFullTrack("Performed", genre: "Rock")
            let composed = try library.insertFullTrack("Composed")
            let albumLevel = try library.insertFullTrack("AlbumLevel")
            try library.link(performed, to: artist, role: "artist")
            try library.link(composed, to: artist, role: "composer")
            try library.link(albumLevel, to: artist, role: "album_artist")

            HideDuplicatesSetting.with(false) {
                #expect(titles(library.manager.getTracksByFilterTypeContaining(.artists, value: "Person")) == ["Performed"])
                #expect(titles(library.manager.getTracksByFilterTypeContaining(.composers, value: "Person")) == ["Composed"])
                #expect(titles(library.manager.getTracksByFilterTypeContaining(.albumArtists, value: "PERSON")) == ["AlbumLevel"])
                #expect(library.manager.getTracksByFilterTypeContaining(.artists, value: "Nobody").isEmpty)
                #expect(titles(library.manager.getTracksByFilterTypeContaining(.genres, value: "Rock")) == ["Performed"])
            }
        }

        @Test("an artist's tracks come in album, disc and track order, and only the ones they performed")
        func tracksForArtistEntity() throws {
            let library = try TestLibrary()
            let artist = try library.addArtist("Person")
            let rows: [(String, String, Int, Int, String)] = [
                ("X", "B", 1, 1, "artist"), ("Y", "A", 2, 1, "artist"), ("Z", "A", 1, 2, "artist"),
                ("W", "A", 1, 1, "artist"), ("Composed", "A", 1, 3, "composer")
            ]
            for (title, album, disc, number, role) in rows {
                let track = try library.insertFullTrack(title, album: album, trackNumber: number, discNumber: disc)
                try library.link(track, to: artist, role: role)
            }

            let titles = HideDuplicatesSetting.with(false) { library.manager.getTracksForArtistEntity("Person").map(\.title) }

            #expect(titles == ["W", "Z", "Y", "X"])
            #expect(library.manager.getTracksForArtistEntity("Nobody").isEmpty)
        }

        @Test("an album's tracks come by id when it has one, otherwise by title and album artist")
        func tracksForAlbumEntity() throws {
            let library = try TestLibrary()
            let album = try library.addAlbum("LP", totalTracks: 3)
            try library.insertFullTrack("D2T1", album: "LP", albumArtist: "AA", albumId: album, trackNumber: 1, discNumber: 2)
            try library.insertFullTrack("D1T2", album: "LP", albumArtist: "AA", albumId: album, trackNumber: 2, discNumber: 1)
            try library.insertFullTrack("D1T1", album: "LP", albumArtist: "AA", albumId: album, trackNumber: 1, discNumber: 1)
            try library.insertFullTrack("Other artist", album: "LP", albumArtist: "BB", trackNumber: 1, discNumber: 1)

            let byId = AlbumEntity(name: "LP", trackCount: 0, albumId: album)
            let byName = AlbumEntity(name: "LP", trackCount: 0, artistName: "BB")

            HideDuplicatesSetting.with(false) {
                #expect(library.manager.getTracksForAlbumEntity(byId).map(\.title) == ["D1T1", "D1T2", "D2T1"])
                #expect(library.manager.getTracksForAlbumEntity(byName).map(\.title) == ["Other artist"])
            }
        }
    }

    // MARK: - Artist data

    @Suite("Artist lookups")
    struct ArtistLookupTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        @Test("names are mapped by role from the normalized name to the canonical one, including merge aliases")
        func namesByRole() throws {
            let library = try TestLibrary()
            let performer = try library.addArtist("Beatles")
            let composer = try library.addArtist("Lennon")
            try library.addArtist("Unlinked")
            let track = try library.insertFullTrack("Song")
            try library.link(track, to: performer, role: "artist")
            try library.link(track, to: composer, role: "composer")
            let aliasKey = ArtistParser.normalizeArtistName("Fab Four")
            try library.dbWrite { db in
                try db.execute(
                    sql: "INSERT INTO artist_aliases (normalized_alias, display_name, canonical_artist_id, created_at) VALUES (?, 'Fab Four', ?, ?)",
                    arguments: [aliasKey, performer, Date()]
                )
            }

            let names = try #require(library.manager.getArtistNamesByRole())

            #expect(names["artist"]?[ArtistParser.normalizeArtistName("Beatles")] == "Beatles")
            #expect(names["artist"]?[aliasKey] == "Beatles")
            #expect(names["composer"]?[ArtistParser.normalizeArtistName("Lennon")] == "Lennon")
            #expect(names["artist"]?[ArtistParser.normalizeArtistName("Lennon")] == nil)
            #expect(names["artist"]?[ArtistParser.normalizeArtistName("Unlinked")] == nil)
            // Aliases only carry the roles their canonical artist has.
            #expect(names["composer"]?[aliasKey] == nil)
        }

        @Test("an empty library has an empty, not missing, name lookup")
        func emptyNames() throws {
            #expect(try TestLibrary().manager.getArtistNamesByRole() == [:])
        }

        @Test("an artist's bio is returned, and its picture follows the artist-info setting")
        func artworkAndBio() throws {
            let library = try TestLibrary()
            let fetched = try library.addArtist("Fetched")
            let embedded = try library.addArtist("Embedded")
            let cover = Data([5, 5])
            try library.dbWrite { db in
                let artwork = try ArtworkStore.intern(cover, in: db)
                try db.execute(
                    sql: "UPDATE artists SET artwork_id = ?, bio = 'Fetched bio', image_source = 'musicbrainz' WHERE id = ?",
                    arguments: [artwork, fetched]
                )
                try db.execute(sql: "UPDATE artists SET artwork_id = ?, bio = 'Embedded bio' WHERE id = ?", arguments: [artwork, embedded])
            }

            let fetchedResult = library.manager.getArtistArtworkAndBio(for: "Fetched")
            let embeddedResult = library.manager.getArtistArtworkAndBio(for: "Embedded")
            let missing = library.manager.getArtistArtworkAndBio(for: "Nobody")

            #expect(fetchedResult.bio == "Fetched bio")
            #expect(fetchedResult.artworkData == cover)
            #expect(embeddedResult.bio == "Embedded bio")
            // Art that did not come from an online fetch is only shown while fetching is off.
            #expect(embeddedResult.artworkData == (ArtistBioManager.shared.isArtistInfoFetchEnabled ? nil : cover))
            #expect(missing.artworkData == nil)
            #expect(missing.bio == nil)
        }
    }

    // MARK: - Artwork population

    @Suite("Artwork population")
    struct ArtworkPopulationTests {
        @Test("a full track gets its album's cover and its own override")
        func fullTrackArtwork() throws {
            let library = try TestLibrary()
            let album = try library.addAlbum("LP", totalTracks: 1)
            try library.setAlbumArtwork(album, [1, 2])
            var track = try library.insertFullTrack("Song", albumId: album)
            try library.dbWrite { db in
                let own = try ArtworkStore.intern(Data([9, 9]), in: db)
                try db.execute(sql: "UPDATE tracks SET track_artwork_id = ? WHERE id = ?", arguments: [own, track.trackId])
            }
            track.trackArtworkId = try library.dbRead { db in try Int64.fetchOne(db, sql: "SELECT track_artwork_id FROM tracks") }

            library.manager.populateAlbumArtworkForFullTrack(&track)

            #expect(track.albumArtworkData == Data([1, 2]))
            #expect(track.trackArtworkData == Data([9, 9]))
        }

        @Test("tracks without an album or an override are left without artwork")
        func noArtwork() throws {
            let library = try TestLibrary()
            try library.insertFullTrack("Loose")
            var tracks = HideDuplicatesSetting.with(false) { library.manager.getAllTracks() }

            library.manager.populateAlbumArtworkForTracks(&tracks)

            #expect(tracks.allSatisfy { $0.artworkData == nil })
        }
    }
}
