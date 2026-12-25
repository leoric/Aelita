import Foundation
import GRDB
import Testing
@testable import Aelita

// Pins are the user's own arrangement of the Home sidebar, so what is added, deduplicated, reordered
// and removed, and which tracks a pin resolves to, is checked against the real database code.

private extension TestLibrary {
    func dbWrite<T>(_ body: (Database) throws -> T) throws -> T { try queue.write(body) }

    /// A fresh library minus the pins and playlists a new database is seeded with.
    static func withoutSeededData() throws -> TestLibrary {
        let library = try TestLibrary()
        try library.dbWrite { db in
            try db.execute(sql: "DELETE FROM pinned_items")
            try db.execute(sql: "DELETE FROM playlists")
        }
        return library
    }

    @discardableResult
    func insertFullTrack(
        _ title: String,
        genre: String = "Genre",
        album: String = "Album",
        albumId: Int64? = nil,
        directory: String = "/Music/Dir",
        trackNumber: Int? = nil
    ) throws -> FullTrack {
        var track = FullTrack(url: URL(fileURLWithPath: "\(directory)/\(title)-\(UUID().uuidString).mp3"))
        track.title = title
        track.genre = genre
        track.album = album
        track.albumId = albumId
        track.trackNumber = trackNumber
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
                sql: "INSERT INTO artists (name, normalized_name, created_at, updated_at) VALUES (?, ?, ?, ?)",
                arguments: [name, ArtistParser.normalizeArtistName(name), Date(), Date()]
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

    /// A track as the playlist code holds it: the model object carrying its database id.
    func stored(_ title: String) throws -> Track {
        var track = makeTrack(title: title)
        track.trackId = try addTrack(title)
        return track
    }
}

extension SharedState {
    @Suite("Pinned items")
    struct PinnedItemsTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        private func genrePin(_ name: String) -> PinnedItem {
            PinnedItem(filterType: .genres, filterValue: name, displayName: name)
        }

        private func names(_ items: [PinnedItem]) -> [String] { items.map(\.displayName) }

        // MARK: - Saving

        @Test("pins are saved in the order they were added")
        func saveOrder() async throws {
            let library = try TestLibrary.withoutSeededData()
            for name in ["Rock", "Jazz", "Folk"] { try await library.manager.savePinnedItem(genrePin(name)) }

            let items = try await library.manager.getPinnedItems()

            #expect(names(items) == ["Rock", "Jazz", "Folk"])
            let orders = items.map(\.sortOrder)
            #expect(orders == orders.sorted())
            #expect(Set(orders).count == 3)
            #expect(library.manager.getPinnedItemsSync().map(\.displayName) == ["Rock", "Jazz", "Folk"])
        }

        @Test("pinning the same thing twice keeps one pin, for every kind of pin")
        func duplicatesAreIgnored() async throws {
            let library = try TestLibrary.withoutSeededData()
            let playlist = Playlist(name: "Mix")
            try await library.manager.savePlaylistAsync(playlist)
            let pins: [PinnedItem] = [
                genrePin("Rock"),
                PinnedItem(categoryType: .artists),
                PinnedItem(folderPath: "/Music/Rock", name: "Rock folder"),
                PinnedItem(playlist: playlist),
                PinnedItem(filterType: .albums, filterValue: "LP", displayName: "LP", albumId: 5)
            ]

            for pin in pins + pins { try await library.manager.savePinnedItem(pin) }

            let saved = try await library.manager.getPinnedItems()
            #expect(saved.count == pins.count)
        }

        @Test("albums with the same title but different ids are different pins, and the same id is one")
        func albumsDedupeById() async throws {
            let library = try TestLibrary.withoutSeededData()
            let first = PinnedItem(filterType: .albums, filterValue: "Hits", displayName: "Hits", albumId: 1)
            let second = PinnedItem(filterType: .albums, filterValue: "Hits", displayName: "Hits", albumId: 2)

            try await library.manager.savePinnedItem(first)
            try await library.manager.savePinnedItem(second)
            try await library.manager.savePinnedItem(first)

            let saved = try await library.manager.getPinnedItems()
            #expect(saved.count == 2)
        }

        @Test("the same value under a different filter type is a different pin")
        func differentTypesAreDifferentPins() async throws {
            let library = try TestLibrary.withoutSeededData()
            try await library.manager.savePinnedItem(PinnedItem(filterType: .genres, filterValue: "Blues", displayName: "Blues"))
            try await library.manager.savePinnedItem(PinnedItem(filterType: .artists, filterValue: "Blues", displayName: "Blues"))

            let saved = try await library.manager.getPinnedItems()
            #expect(saved.count == 2)
        }

        // MARK: - Removing

        @Test("removing a pin closes the gap in the order")
        func removeReorders() async throws {
            let library = try TestLibrary.withoutSeededData()
            for name in ["A", "B", "C"] { try await library.manager.savePinnedItem(genrePin(name)) }
            let items = try await library.manager.getPinnedItems()

            try await library.manager.removePinnedItem(items[1])

            let remaining = try await library.manager.getPinnedItems()
            #expect(names(remaining) == ["A", "C"])
            #expect(remaining.map(\.sortOrder) == [0, 1])
        }

        @Test("removing a pin that was never saved changes nothing")
        func removeUnsaved() async throws {
            let library = try TestLibrary.withoutSeededData()
            try await library.manager.savePinnedItem(genrePin("Keep"))

            try await library.manager.removePinnedItem(genrePin("Never saved"))

            let saved = try await library.manager.getPinnedItems()
            #expect(saved.count == 1)
        }

        @Test("pins can be removed by filter type and value, and the rest keep a contiguous order")
        func removeMatchingByValue() async throws {
            let library = try TestLibrary.withoutSeededData()
            for name in ["A", "B", "C"] { try await library.manager.savePinnedItem(genrePin(name)) }
            try await library.manager.savePinnedItem(PinnedItem(filterType: .artists, filterValue: "B", displayName: "B artist"))

            try await library.manager.removePinnedItemMatching(filterType: .genres, filterValue: "B", playlistId: nil)

            let remaining = try await library.manager.getPinnedItems()
            #expect(names(remaining) == ["A", "C", "B artist"])
            #expect(remaining.map(\.sortOrder) == [0, 1, 2])
        }

        @Test("an album pin is removed by its id, whatever its title says")
        func removeMatchingByAlbumId() async throws {
            let library = try TestLibrary.withoutSeededData()
            try await library.manager.savePinnedItem(PinnedItem(filterType: .albums, filterValue: "Hits", displayName: "Hits 1", albumId: 1))
            try await library.manager.savePinnedItem(PinnedItem(filterType: .albums, filterValue: "Hits", displayName: "Hits 2", albumId: 2))

            try await library.manager.removePinnedItemMatching(filterType: .albums, filterValue: "Hits", albumId: 2, playlistId: nil)

            let pinned1 = try await library.manager.getPinnedItems()

            #expect(names(pinned1) == ["Hits 1"])
        }

        @Test("a playlist pin is removed by playlist id")
        func removeMatchingByPlaylist() async throws {
            let library = try TestLibrary.withoutSeededData()
            let keep = Playlist(name: "Keep")
            let drop = Playlist(name: "Drop")
            for playlist in [keep, drop] {
                try await library.manager.savePlaylistAsync(playlist)
                try await library.manager.savePinnedItem(PinnedItem(playlist: playlist))
            }

            try await library.manager.removePinnedItemMatching(filterType: nil, filterValue: nil, playlistId: drop.id)

            let pinned2 = try await library.manager.getPinnedItems()

            #expect(names(pinned2) == ["Keep"])
        }

        @Test("removing by criteria that match nothing leaves the pins alone")
        func removeMatchingNothing() async throws {
            let library = try TestLibrary.withoutSeededData()
            try await library.manager.savePinnedItem(genrePin("A"))
            try await library.manager.savePinnedItem(genrePin("B"))

            try await library.manager.removePinnedItemMatching(filterType: .genres, filterValue: "Z", playlistId: nil)

            let pinned3 = try await library.manager.getPinnedItems()

            #expect(names(pinned3) == ["A", "B"])
        }

        // MARK: - Ordering and lookup

        @Test("an explicit order is stored")
        func updateOrder() async throws {
            let library = try TestLibrary.withoutSeededData()
            for name in ["A", "B", "C"] { try await library.manager.savePinnedItem(genrePin(name)) }
            let items = try await library.manager.getPinnedItems()

            try await library.manager.updatePinnedItemsOrder([items[2], items[0], items[1]])

            let reordered = try await library.manager.getPinnedItems()
            #expect(names(reordered) == ["C", "A", "B"])
            #expect(reordered.map(\.sortOrder) == [0, 1, 2])
        }

        @Test("renaming a playlist renames only its own pin")
        func renamePlaylistPin() async throws {
            let library = try TestLibrary.withoutSeededData()
            let first = Playlist(name: "First")
            let second = Playlist(name: "Second")
            for playlist in [first, second] {
                try await library.manager.savePlaylistAsync(playlist)
                try await library.manager.savePinnedItem(PinnedItem(playlist: playlist))
            }

            try library.dbWrite { db in
                try DatabaseManager.updatePinnedPlaylistName(playlistID: first.id.uuidString, name: "Renamed", in: db)
            }

            let pinned4 = try await library.manager.getPinnedItems()

            #expect(names(pinned4) == ["Renamed", "Second"])
        }

        // MARK: - Tracks of a pin

        @Test("a category pin resolves to no tracks")
        func categoryHasNoTracks() throws {
            let library = try TestLibrary.withoutSeededData()
            try library.insertFullTrack("A")
            #expect(library.manager.getTracksForPinnedItem(PinnedItem(categoryType: .genres)).isEmpty)
        }

        @Test("a genre pin resolves to that genre's tracks in title order")
        func genrePinTracks() throws {
            let library = try TestLibrary.withoutSeededData()
            try library.insertFullTrack("B", genre: "Rock")
            try library.insertFullTrack("A", genre: "Rock")
            try library.insertFullTrack("C", genre: "Jazz")

            let titles = HideDuplicatesSetting.with(false) {
                library.manager.getTracksForPinnedItem(genrePin("Rock")).map(\.title)
            }

            #expect(titles == ["A", "B"])
        }

        @Test("an artist pin resolves to the tracks credited as that artist, not as composer")
        func artistPinTracks() throws {
            let library = try TestLibrary.withoutSeededData()
            let artist = try library.addArtist("Person")
            let performed = try library.insertFullTrack("Performed")
            let composed = try library.insertFullTrack("Composed")
            try library.link(performed, to: artist, role: "artist")
            try library.link(composed, to: artist, role: "composer")

            let generic = HideDuplicatesSetting.with(false) {
                library.manager.getTracksForPinnedItem(
                    PinnedItem(filterType: .artists, filterValue: "Person", displayName: "Person")
                ).map(\.title)
            }
            let entity = HideDuplicatesSetting.with(false) {
                library.manager.getTracksForPinnedItem(
                    PinnedItem(artistEntity: ArtistEntity(name: "Person", tracks: []), artistId: artist)
                ).map(\.title)
            }

            #expect(generic == ["Performed"])
            #expect(entity == ["Performed"])
        }

        @Test("an album pin resolves by album id, even when another album has the same title")
        func albumPinTracks() throws {
            let library = try TestLibrary.withoutSeededData()
            let first = try library.addAlbum("Hits", totalTracks: 1)
            let second = try library.addAlbum("Hits", totalTracks: 1)
            try library.insertFullTrack("From first", album: "Hits", albumId: first)
            try library.insertFullTrack("From second", album: "Hits", albumId: second)

            let titles = HideDuplicatesSetting.with(false) {
                library.manager.getTracksForPinnedItem(
                    PinnedItem(filterType: .albums, filterValue: "Hits", displayName: "Hits", albumId: second)
                ).map(\.title)
            }

            #expect(titles == ["From second"])
        }

        @Test("a folder pin resolves to the tracks directly in that folder only")
        func folderPinTracks() throws {
            let library = try TestLibrary.withoutSeededData()
            try library.insertFullTrack("Direct", directory: "/Music/Rock")
            try library.insertFullTrack("Nested", directory: "/Music/Rock/Sub")
            try library.insertFullTrack("Sibling", directory: "/Music/Rockabilly")

            let titles = library.manager.getTracksForPinnedItem(PinnedItem(folderPath: "/Music/Rock", name: "Rock")).map(\.title)

            #expect(titles == ["Direct"])
        }

        @Test("a regular playlist pin resolves to its tracks in playlist order")
        func regularPlaylistPinTracks() async throws {
            let library = try TestLibrary.withoutSeededData()
            let playlist = Playlist(name: "Mix", tracks: [try library.stored("C"), try library.stored("A"), try library.stored("B")])
            try await library.manager.savePlaylistAsync(playlist)

            let titles = library.manager.getTracksForPinnedItem(PinnedItem(playlist: playlist)).map(\.title)

            #expect(titles == ["C", "A", "B"])
        }

        @Test("smart, station and missing playlists resolve to no tracks here")
        func otherPlaylistPinTracks() async throws {
            let library = try TestLibrary.withoutSeededData()
            let smart = Playlist(name: "Smart", criteria: SmartPlaylistCriteria())
            let stations = Playlist(stationCollectionNamed: "Stations")
            try library.insertFullTrack("A")
            try await library.manager.savePlaylistAsync(smart)
            try await library.manager.savePlaylistAsync(stations)

            #expect(library.manager.getTracksForPinnedItem(PinnedItem(playlist: smart)).isEmpty)
            #expect(library.manager.getTracksForPinnedItem(PinnedItem(playlist: stations)).isEmpty)
            #expect(library.manager.getTracksForPinnedItem(PinnedItem(playlist: Playlist(name: "Never saved"))).isEmpty)
        }

        // MARK: - Counts

        @Test("playlist pin counts: regular and frozen playlists count their rows, live smart playlists are evaluated")
        func playlistCounts() async throws {
            let library = try TestLibrary.withoutSeededData()
            let alpha = try library.stored("Alpha")
            let beta = try library.stored("Beta")
            let regular = Playlist(name: "Regular", tracks: [alpha, beta])
            let frozen = Playlist(name: "Frozen", criteria: SmartPlaylistCriteria(autoUpdate: false))
            let live = Playlist(
                name: "Live",
                criteria: SmartPlaylistCriteria(rules: [.init(field: "title", condition: .startsWith, value: "Al")])
            )
            let stations = Playlist(stationCollectionNamed: "Stations")
            for playlist in [regular, frozen, live, stations] {
                try await library.manager.savePlaylistAsync(playlist)
                try await library.manager.savePinnedItem(PinnedItem(playlist: playlist))
            }
            try await library.manager.saveSmartPlaylistSnapshot(playlistId: frozen.id, tracks: [alpha])

            let pins = try await library.manager.getPinnedItems()
            func id(of playlist: Playlist) throws -> Int64 {
                try #require(pins.first { $0.playlistId == playlist.id }?.id)
            }

            let counts = await library.manager.getTrackCountForPinnedPlaylists(pins)

            let regularId = try id(of: regular)
            let frozenId = try id(of: frozen)
            let liveId = try id(of: live)
            let stationsId = try id(of: stations)
            #expect(counts[regularId] == 2)
            #expect(counts[frozenId] == 1)
            #expect(counts[liveId] == 1)
            #expect(counts[stationsId] == 0)
        }

        @Test("pins that are not playlists, or whose playlist is gone, get no count")
        func countsSkipOtherPins() async throws {
            let library = try TestLibrary.withoutSeededData()
            let missing = Playlist(name: "Missing")
            try await library.manager.savePinnedItem(genrePin("Rock"))
            try await library.manager.savePinnedItem(PinnedItem(playlist: missing))
            let pins = try await library.manager.getPinnedItems()

            #expect(await library.manager.getTrackCountForPinnedPlaylists(pins).isEmpty)
            #expect(await library.manager.getTrackCountForPinnedPlaylists([]).isEmpty)
        }
    }
}
