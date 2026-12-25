import Foundation
import GRDB
import Testing
@testable import Aelita

// MARK: - Seeding

/// Builds albums with a given play history, one track per entry in `plays`.
private final class DiscoverSeeder {
    enum AlbumArtistTag {
        case sameAsArtist
        case none
        case named(String)
    }

    let library: TestLibrary
    private var artistIds: [String: Int64] = [:]

    init(_ library: TestLibrary) { self.library = library }

    func artist(_ name: String) throws -> Int64 {
        if let existing = artistIds[name] { return existing }
        let id = try library.queue.write { db -> Int64 in
            try db.execute(
                sql: "INSERT INTO artists (name, normalized_name, created_at, updated_at) VALUES (?, ?, ?, ?)",
                arguments: [name, name.lowercased(), Date(), Date()]
            )
            return db.lastInsertedRowID
        }
        artistIds[name] = id
        return id
    }

    func setActivity(_ trackId: Int64, plays: Int, lastPlayed: Date?, favorite: Bool = false) throws {
        try library.queue.write { db in
            try db.execute(
                sql: "UPDATE tracks SET play_count = ?, last_played_date = ?, is_favorite = ? WHERE id = ?",
                arguments: [plays, lastPlayed, favorite, trackId]
            )
        }
    }

    func linkTrack(_ trackId: Int64, toArtist artistId: Int64) throws {
        try library.queue.write { db in
            try db.execute(
                sql: "INSERT INTO track_artists (track_id, artist_id, role, position) VALUES (?, ?, 'artist', 0)",
                arguments: [trackId, artistId]
            )
        }
    }

    func linkAlbum(_ albumId: Int64, toPrimaryArtist artistId: Int64) throws {
        try library.queue.write { db in
            try db.execute(
                sql: "INSERT INTO album_artists (album_id, artist_id, role, position) VALUES (?, ?, 'primary', 0)",
                arguments: [albumId, artistId]
            )
        }
    }

    /// One track per entry of `plays`. A track with plays gets `lastPlayed`; one without stays unplayed.
    @discardableResult
    func album(
        _ title: String,
        artist: String,
        plays: [Int],
        lastPlayed: Date = Date().addingTimeInterval(-86_400),
        favorites: Set<Int> = [],
        duplicates: Set<Int> = [],
        genre: String = "Rock",
        year: String = "2000",
        albumArtist: AlbumArtistTag = .sameAsArtist,
        releaseYear: Int? = nil
    ) throws -> (albumId: Int64, trackIds: [Int64]) {
        let albumId = try library.addAlbum(title, totalTracks: plays.count)
        if let releaseYear {
            try library.queue.write { db in
                try db.execute(sql: "UPDATE albums SET release_year = ? WHERE id = ?", arguments: [releaseYear, albumId])
            }
        }
        let tag: String? = switch albumArtist {
        case .sameAsArtist: artist
        case .none: nil
        case .named(let name): name
        }
        let artistId = try self.artist(artist)

        var trackIds: [Int64] = []
        for (index, count) in plays.enumerated() {
            let id = try library.addTrack(
                "\(title) \(index)",
                album: title,
                albumId: albumId,
                artist: artist,
                albumArtist: tag,
                genre: genre,
                year: year,
                isDuplicate: duplicates.contains(index),
                trackNumber: index + 1
            )
            try setActivity(id, plays: count, lastPlayed: count > 0 ? lastPlayed : nil, favorite: favorites.contains(index))
            try linkTrack(id, toArtist: artistId)
            trackIds.append(id)
        }
        return (albumId, trackIds)
    }

    /// A regular playlist holding the given stored tracks.
    @discardableResult
    func playlist(_ name: String, trackIds: [Int64]) throws -> Playlist {
        let tracks = trackIds.map { id -> Track in
            var track = makeTrack(title: "Track \(id)")
            track.trackId = id
            return track
        }
        let playlist = Playlist(name: name, tracks: tracks)
        try library.manager.savePlaylist(playlist)
        return playlist
    }
}

private func rows(_ all: [DiscoverEntityRow], _ kind: DiscoverEntityKind) -> [DiscoverEntityRow] {
    all.filter { $0.ref.kind == kind }
}

private func values(_ all: [DiscoverEntityRow], _ kind: DiscoverEntityKind) -> [String] {
    rows(all, kind).map(\.ref.value)
}

private let yesterday = Date().addingTimeInterval(-86_400)
private let longAgo = Date().addingTimeInterval(-700 * 86_400)

// MARK: - Database queries

extension SharedState {
    @Suite("Discover queries")
    struct DiscoverQueriesTests {
        private func featured(_ library: TestLibrary, _ signal: DiscoverSignal, limit: Int = 25, hide: Bool = false) -> [DiscoverEntityRow] {
            HideDuplicatesSetting.with(hide) {
                library.manager.getDiscoverFeaturedCandidates(signal: signal, limitPerKind: limit)
            }
        }

        // MARK: Featured: in rotation

        @Test("in rotation features entities with a hot track, ranked by plays decayed by age")
        func inRotation() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            try seed.album("New", artist: "New Artist", plays: [3, 3], lastPlayed: yesterday, genre: "Pop", year: "2010")
            try seed.album("Old", artist: "Old Artist", plays: [20, 20], lastPlayed: longAgo, genre: "Jazz", year: "1980")
            try seed.album("Cold", artist: "Cold Artist", plays: [0, 0], genre: "Folk", year: "1970")
            try seed.album("Single", artist: "Single Artist", plays: [9], lastPlayed: yesterday, genre: "Blues", year: "1960")

            let all = featured(library, .inRotation)

            // Forty old plays lose to six recent ones; unplayed and one-track albums never qualify.
            #expect(values(all, .album) == ["New", "Old"])
            #expect(values(all, .artist) == ["New Artist", "Old Artist"])
            // Categories need five tracks before they earn a tile.
            #expect(rows(all, .genre).isEmpty)
            #expect(rows(all, .decade).isEmpty)
            #expect(rows(all, .year).isEmpty)

            let newAlbum = try #require(rows(all, .album).first)
            #expect(newAlbum.trackCount == 2)
            #expect(newAlbum.artistName == "New Artist")
            #expect(newAlbum.year == nil)
        }

        @Test("categories with enough tracks are featured by genre, decade and year")
        func categories() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            try seed.album("Big", artist: "Band", plays: [3, 0, 0, 0, 0], genre: "Rock", year: "1995")
            try seed.album("Small", artist: "Other", plays: [3, 3], genre: "Jazz", year: "1982")

            let all = featured(library, .inRotation)

            #expect(values(all, .genre) == ["Rock"])
            #expect(values(all, .decade) == ["1990s"])
            #expect(values(all, .year) == ["1995"])
            #expect(rows(all, .genre).first?.trackCount == 5)
        }

        @Test("a category is neglected only while none of its tracks were played")
        func neglectedCategories() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            try seed.album("Played", artist: "A", plays: [1, 0, 0, 0, 0], genre: "Rock", year: "1995")
            try seed.album("Untouched", artist: "B", plays: [0, 0, 0, 0, 0], genre: "Folk", year: "1975")

            let all = featured(library, .neglected)

            #expect(values(all, .genre) == ["Folk"])
            #expect(values(all, .decade) == ["1970s"])
            #expect(values(all, .year) == ["1975"])
            #expect(values(all, .album) == ["Untouched"])
        }

        @Test("neglected features entities that have never been played")
        func neglected() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            try seed.album("Cold", artist: "Cold Artist", plays: [0, 0])
            try seed.album("Warm", artist: "Warm Artist", plays: [0, 4])

            let all = featured(library, .neglected)

            #expect(values(all, .album) == ["Cold"])
            #expect(values(all, .artist) == ["Cold Artist"])
        }

        @Test("most loved ranks plays plus starred tracks, a star outweighing several plays")
        func mostLoved() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            try seed.album("Played", artist: "P", plays: [5, 0])
            try seed.album("Starred", artist: "S", plays: [0, 0], favorites: [0])
            try seed.album("Untouched", artist: "U", plays: [0, 0])

            let all = featured(library, .mostLoved)

            #expect(values(all, .album) == ["Starred", "Played"])
            #expect(values(all, .artist) == ["S", "P"])
        }

        @Test("the per-kind limit caps each kind separately")
        func limitPerKind() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            try seed.album("One", artist: "A1", plays: [3, 3])
            try seed.album("Two", artist: "A2", plays: [3, 3])
            try seed.album("Three", artist: "A3", plays: [3, 3])

            let all = featured(library, .inRotation, limit: 2)

            #expect(rows(all, .album).count == 2)
            #expect(rows(all, .artist).count == 2)
        }

        @Test("playlists with enough tracks are featured with their play aggregates")
        func playlists() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            let hot = try seed.album("Hot", artist: "Hot Artist", plays: [3, 4])
            let cold = try seed.album("Cold", artist: "Cold Artist", plays: [0, 0, 0])
            try seed.playlist("Workout", trackIds: hot.trackIds)
            try seed.playlist("Tiny", trackIds: [hot.trackIds[0]])
            try seed.playlist("Dusty", trackIds: cold.trackIds)

            let rotation = rows(featured(library, .inRotation), .playlist)
            #expect(rotation.map(\.ref.value) == ["Workout"])
            let workout = try #require(rotation.first)
            #expect(workout.trackCount == 2)
            #expect(workout.hotPlays == 7)
            #expect(workout.totalPlays == 7)
            #expect(workout.favoriteTracks == 0)
            #expect(workout.lastPlayed != nil)

            #expect(rows(featured(library, .neglected), .playlist).map(\.ref.value) == ["Dusty"])
        }

        @Test("duplicates are ignored when they are hidden")
        func featuredHidesDuplicates() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            // Without the duplicate the album has a single track, which is under the two-track floor.
            try seed.album("Copy", artist: "Band", plays: [3, 3], duplicates: [1])

            #expect(values(featured(library, .inRotation, hide: false), .album) == ["Copy"])
            #expect(featured(library, .inRotation, hide: true).isEmpty)
        }

        @Test("an album's subtitle is its primary artist, then the album artist tag, then a track artist")
        func albumSubtitle() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            let linked = try seed.album("Linked", artist: "Track Artist", plays: [0, 0], albumArtist: .named("Tag Artist"))
            try seed.linkAlbum(linked.albumId, toPrimaryArtist: try seed.artist("Primary Artist"))
            try seed.album("Tagged", artist: "Track Artist", plays: [0, 0], albumArtist: .named("Tag Artist"))
            try seed.album("Bare", artist: "Only Track Artist", plays: [0, 0], albumArtist: .none)

            let subtitles = Dictionary(
                uniqueKeysWithValues: rows(featured(library, .neglected), .album).map { ($0.ref.value, $0.artistName) }
            )

            #expect(subtitles["Linked"] == "Primary Artist")
            #expect(subtitles["Tagged"] == "Tag Artist")
            #expect(subtitles["Bare"] == "Only Track Artist")
        }

        @Test("an album's release year is carried onto its tile")
        func releaseYear() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            try seed.album("Dated", artist: "Band", plays: [0, 0], releaseYear: 1977)

            let album = try #require(rows(featured(library, .neglected), .album).first)
            #expect(album.year == "1977")
        }

        @Test("an empty library has nothing to feature")
        func emptyLibrary() throws {
            let library = try TestLibrary()
            for signal in [DiscoverSignal.inRotation, .neglected, .mostLoved] {
                #expect(featured(library, signal).isEmpty)
            }
        }

        // MARK: Recently played

        @Test("recent track ids are the played tracks, newest first, up to the limit")
        func recentTrackIds() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            let hour = Date().addingTimeInterval(-3_600)
            let day = Date().addingTimeInterval(-86_400)
            let week = Date().addingTimeInterval(-7 * 86_400)
            try library.addTrack("Unplayed")
            let datedButNeverCounted = try library.addTrack("Odd")
            let a = try library.addTrack("A")
            let b = try library.addTrack("B")
            let c = try library.addTrack("C")
            try seed.setActivity(a, plays: 1, lastPlayed: week)
            try seed.setActivity(b, plays: 4, lastPlayed: hour)
            try seed.setActivity(c, plays: 2, lastPlayed: day)
            try seed.setActivity(datedButNeverCounted, plays: 0, lastPlayed: hour)

            let ids = HideDuplicatesSetting.with(false) { library.manager.discoverRecentTrackIds() }
            #expect(ids == [b, c, a])

            let limited = HideDuplicatesSetting.with(false) { library.manager.discoverRecentTrackIds(limit: 2) }
            #expect(limited == [b, c])
        }

        @Test("recent track ids skip hidden duplicates")
        func recentTrackIdsHideDuplicates() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            let original = try library.addTrack("Original")
            let copy = try library.addTrack("Copy", isDuplicate: true)
            try seed.setActivity(original, plays: 1, lastPlayed: yesterday)
            try seed.setActivity(copy, plays: 1, lastPlayed: Date())

            #expect(HideDuplicatesSetting.with(false) { library.manager.discoverRecentTrackIds() } == [copy, original])
            #expect(HideDuplicatesSetting.with(true) { library.manager.discoverRecentTrackIds() } == [original])
        }

        @Test("engagement counts favourites and played tracks against a threshold")
        func engagementThreshold() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            let favourite = try library.addTrack("Favourite")
            let played = try library.addTrack("Played")
            let copy = try library.addTrack("Copy", isDuplicate: true)
            _ = try library.addTrack("Idle")
            try seed.setActivity(favourite, plays: 0, lastPlayed: nil, favorite: true)
            try seed.setActivity(played, plays: 2, lastPlayed: yesterday)
            try seed.setActivity(copy, plays: 2, lastPlayed: yesterday)

            HideDuplicatesSetting.with(false) {
                #expect(library.manager.hasDiscoverEngagementThreshold(3))
                #expect(!library.manager.hasDiscoverEngagementThreshold(4))
            }
            HideDuplicatesSetting.with(true) {
                #expect(library.manager.hasDiscoverEngagementThreshold(2))
                #expect(!library.manager.hasDiscoverEngagementThreshold(3))
            }
        }

        @Test("recent candidates cover every kind, newest first, counting whole entities")
        func recentCandidates() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            let latest = try seed.album("Latest", artist: "Latest Artist", plays: [1, 0, 0], lastPlayed: Date().addingTimeInterval(-3_600), genre: "Pop", year: "2012")
            let earlier = try seed.album("Earlier", artist: "Earlier Artist", plays: [2, 0], lastPlayed: Date().addingTimeInterval(-3 * 86_400), genre: "Jazz", year: "1962")
            try seed.album("Unheard", artist: "Silent", plays: [0, 0], genre: "Jazz", year: "1962")
            try seed.playlist("Mix", trackIds: [latest.trackIds[0], earlier.trackIds[0], earlier.trackIds[1]])

            let candidates = HideDuplicatesSetting.with(false) { () -> [DiscoverEntityRow] in
                let ids = library.manager.discoverRecentTrackIds()
                return library.manager.getDiscoverRecentlyPlayedCandidates(trackIds: ids)
            }

            #expect(values(candidates, .album) == ["Latest", "Earlier"])
            #expect(values(candidates, .artist) == ["Latest Artist", "Earlier Artist"])
            // An album tile counts every track in it, not only the recent ones.
            #expect(rows(candidates, .album).map(\.trackCount) == [3, 2])
            #expect(rows(candidates, .artist).map(\.trackCount) == [3, 2])
            #expect(values(candidates, .playlist) == ["Mix"])
            #expect(rows(candidates, .playlist).first?.trackCount == 3)
            #expect(rows(candidates, .playlist).first?.lastPlayed != nil)

            // Categories are counted across the library: two Jazz albums, four tracks.
            #expect(values(candidates, .genre) == ["Pop", "Jazz"])
            #expect(rows(candidates, .genre).map(\.trackCount) == [3, 4])
            #expect(values(candidates, .decade) == ["2010s", "1960s"])
            #expect(values(candidates, .year) == ["2012", "1962"])
        }

        @Test("recent candidates honour the limit and need a pool")
        func recentCandidateLimits() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            try seed.album("One", artist: "A1", plays: [1, 1], lastPlayed: Date().addingTimeInterval(-60))
            try seed.album("Two", artist: "A2", plays: [1, 1], lastPlayed: Date().addingTimeInterval(-120))

            HideDuplicatesSetting.with(false) {
                let ids = library.manager.discoverRecentTrackIds()
                #expect(rows(library.manager.getDiscoverRecentlyPlayedCandidates(trackIds: ids, limitPerKind: 1), .album).count == 1)
                #expect(library.manager.getDiscoverRecentlyPlayedCandidates(trackIds: []).isEmpty)
            }
        }

        @Test("recent candidates count visible tracks only when duplicates are hidden")
        func recentCandidatesHideDuplicates() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            try seed.album("Mixed", artist: "Band", plays: [1, 0, 0], duplicates: [2])

            let counts = [false, true].map { hide in
                HideDuplicatesSetting.with(hide) { () -> Int? in
                    let ids = library.manager.discoverRecentTrackIds()
                    let found = library.manager.getDiscoverRecentlyPlayedCandidates(trackIds: ids)
                    return rows(found, .album).first?.trackCount
                }
            }

            #expect(counts == [3, 2])
        }

        // MARK: Fresh music

        @Test("fresh music is never-played, non-duplicate tracks only")
        func freshMusic() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            let fresh = try ["One", "Two", "Three"].map { try library.addTrack($0) }
            let played = try library.addTrack("Played")
            try seed.setActivity(played, plays: 2, lastPlayed: yesterday)
            try library.addTrack("Copy", isDuplicate: true)

            let tracks = library.manager.getDiscoverTracks()
            #expect(Set(tracks.compactMap(\.trackId)) == Set(fresh))

            #expect(library.manager.getDiscoverTracks(limit: 2).count == 2)
        }

        @Test("with nothing fresh there is nothing to show")
        func freshMusicEmpty() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            let played = try library.addTrack("Played")
            try seed.setActivity(played, plays: 1, lastPlayed: yesterday)

            #expect(library.manager.getDiscoverTracks().isEmpty)
        }

        // MARK: Resolving saved refs

        @Test("saved refs resolve to current rows and vanished ones are dropped")
        func resolveEntities() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            let album = try seed.album("Kept", artist: "Kept Artist", plays: [1, 1], genre: "Rock", year: "1995")
            try seed.album("Filler", artist: "Filler Artist", plays: [0, 0, 0], genre: "Rock", year: "1995")
            let artistId = try seed.artist("Kept Artist")
            let playlist = try seed.playlist("Mix", trackIds: album.trackIds)

            let refs: [DiscoverEntityRef] = [
                .album(id: album.albumId, title: "Kept"),
                .album(id: 9_999, title: "Gone"),
                .artist(id: artistId, name: "Kept Artist"),
                .artist(id: nil, name: "Filler Artist"),
                .artist(id: nil, name: "Nobody"),
                .playlist(id: playlist.id, name: "Mix"),
                .playlist(id: UUID(), name: "Deleted"),
                .category(kind: .genre, value: "Rock"),
                .category(kind: .genre, value: "Polka"),
                .category(kind: .decade, value: "1990s"),
                .category(kind: .year, value: "1995")
            ]

            let resolved = HideDuplicatesSetting.with(false) { library.manager.resolveDiscoverEntities(refs) }

            #expect(resolved[.album(id: album.albumId, title: "Kept")]?.trackCount == 2)
            #expect(resolved[.album(id: album.albumId, title: "Kept")]?.artistName == "Kept Artist")
            #expect(resolved[.album(id: 9_999, title: "Gone")] == nil)
            #expect(resolved[.artist(id: artistId, name: "Kept Artist")]?.trackCount == 2)
            // A ref saved with only a name resolves to a row keyed by the artist's id.
            #expect(resolved.values.first { $0.ref.kind == .artist && $0.ref.value == "Filler Artist" }?.trackCount == 3)
            #expect(!resolved.values.contains { $0.ref.value == "Nobody" })
            #expect(resolved[.playlist(id: playlist.id, name: "Mix")]?.trackCount == 2)
            #expect(resolved.keys.filter { $0.kind == .playlist }.count == 1)
            #expect(resolved[.category(kind: .genre, value: "Rock")]?.trackCount == 5)
            #expect(resolved[.category(kind: .genre, value: "Polka")] == nil)
            #expect(resolved[.category(kind: .decade, value: "1990s")]?.trackCount == 5)
            #expect(resolved[.category(kind: .year, value: "1995")]?.trackCount == 5)
        }

        @Test("a renamed entity still resolves from its saved ref")
        func resolveAfterRename() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            let album = try seed.album("New Title", artist: "Band", plays: [1, 1])

            let resolved = HideDuplicatesSetting.with(false) {
                library.manager.resolveDiscoverEntities([.album(id: album.albumId, title: "Old Title")])
            }

            #expect(resolved.count == 1)
            #expect(resolved.values.first?.ref.value == "New Title")
        }

        @Test("resolving nothing returns nothing")
        func resolveNothing() throws {
            let library = try TestLibrary()
            #expect(library.manager.resolveDiscoverEntities([]).isEmpty)
        }

        @Test("an entity made only of hidden duplicates no longer resolves")
        func resolveHidesDuplicates() throws {
            let library = try TestLibrary()
            let seed = DiscoverSeeder(library)
            let album = try seed.album("Copies", artist: "Band", plays: [1, 1], duplicates: [0, 1])
            let playlist = try seed.playlist("Copies Mix", trackIds: album.trackIds)
            let refs: [DiscoverEntityRef] = [
                .album(id: album.albumId, title: "Copies"),
                .playlist(id: playlist.id, name: "Copies Mix")
            ]

            #expect(HideDuplicatesSetting.with(false) { library.manager.resolveDiscoverEntities(refs).count } == 2)
            #expect(HideDuplicatesSetting.with(true) { library.manager.resolveDiscoverEntities(refs).isEmpty })
        }

        @Test("a smart playlist that SQL cannot see resolves from its tracks")
        func resolveSmartPlaylist() throws {
            let library = try TestLibrary()
            let smart = Playlist(name: "Smart", criteria: SmartPlaylistCriteria())
            let empty = Playlist(name: "Empty", criteria: SmartPlaylistCriteria())
            var track = makeTrack(title: "T")
            track.trackId = 1
            track.lastPlayedDate = yesterday
            let refs: [DiscoverEntityRef] = [
                .playlist(id: smart.id, name: "Smart"),
                .playlist(id: empty.id, name: "Empty")
            ]

            let resolved = library.manager.resolveDiscoverEntities(
                refs,
                smartPlaylists: [smart, empty],
                tracksByPlaylist: [smart.id: [track], empty.id: []]
            )

            #expect(resolved.count == 1)
            let row = try #require(resolved[.playlist(id: smart.id, name: "Smart")])
            #expect(row.trackCount == 1)
            #expect(row.lastPlayed == yesterday)
        }

        @Test("smart playlists are evaluated once and keyed by id")
        func smartPlaylistTracks() throws {
            let library = try TestLibrary()
            try library.addTrack("Rock One")
            try library.addTrack("Rock Two")
            try library.addTrack("Jazz One")
            let rock = Playlist(
                name: "Rock",
                criteria: SmartPlaylistCriteria(rules: [.init(field: "title", condition: .contains, value: "Rock")])
            )

            let tracks = library.manager.discoverSmartPlaylistTracks(for: [rock])

            #expect(tracks.keys.contains(rock.id))
            #expect(tracks[rock.id]?.count == 2)
        }

        // MARK: Smart playlist candidates

        private func track(_ id: Int64, plays: Int, played: Date? = nil, favorite: Bool = false) -> Track {
            var track = makeTrack(title: "Track \(id)")
            track.trackId = id
            track.playCount = plays
            track.lastPlayedDate = played
            track.isFavorite = favorite
            return track
        }

        private func smart(_ name: String = "Smart") -> Playlist {
            Playlist(name: name, criteria: SmartPlaylistCriteria())
        }

        @Test("a smart playlist is featured on the aggregates of its hot tracks")
        func smartFeatured() throws {
            let library = try TestLibrary()
            let playlist = smart()
            let older = Date().addingTimeInterval(-5 * 86_400)
            let newer = Date().addingTimeInterval(-86_400)
            let tracks = [
                track(1, plays: 3, played: older),
                track(2, plays: 2, played: newer, favorite: true),
                track(3, plays: 1, played: Date())
            ]

            let rows = library.manager.getDiscoverSmartPlaylistCandidates(
                for: [playlist], tracksByPlaylist: [playlist.id: tracks], signal: .inRotation
            )

            let row = try #require(rows.first)
            #expect(row.trackCount == 3)
            #expect(row.hotPlays == 5)
            #expect(row.totalPlays == 6)
            #expect(row.favoriteTracks == 1)
            // The one-play track is newest but not hot, so it must not make the playlist look current.
            #expect(row.lastPlayed == newer)
        }

        @Test("a smart playlist needs two tracks and a signal that admits it")
        func smartAdmission() throws {
            let library = try TestLibrary()
            let playlist = smart()
            func run(_ tracks: [Track], _ signal: DiscoverSignal) -> Int {
                library.manager.getDiscoverSmartPlaylistCandidates(
                    for: [playlist], tracksByPlaylist: [playlist.id: tracks], signal: signal
                ).count
            }

            #expect(run([track(1, plays: 5, played: Date())], .inRotation) == 0)
            #expect(run([track(1, plays: 1, played: Date()), track(2, plays: 1, played: Date())], .inRotation) == 0)
            #expect(run([track(1, plays: 0), track(2, plays: 0)], .neglected) == 1)
            #expect(run([track(1, plays: 1, played: Date()), track(2, plays: 0)], .neglected) == 0)
            #expect(run([track(1, plays: 0), track(2, plays: 0)], .mostLoved) == 0)
            #expect(run([track(1, plays: 0, favorite: true), track(2, plays: 0)], .mostLoved) == 1)
            #expect(library.manager.getDiscoverSmartPlaylistCandidates(for: [playlist], tracksByPlaylist: [:], signal: .neglected).isEmpty)
        }

        @Test("recent smart playlists rank on the members inside the recent pool")
        func smartRecent() throws {
            let library = try TestLibrary()
            let playlist = smart()
            let other = smart("Other")
            let pooled = Date().addingTimeInterval(-3_600)
            let tracks = [
                track(1, plays: 1, played: pooled),
                track(2, plays: 1, played: Date().addingTimeInterval(-30 * 86_400)),
                track(3, plays: 0)
            ]

            let rows = library.manager.getDiscoverRecentSmartPlaylistCandidates(
                for: [playlist, other],
                tracksByPlaylist: [playlist.id: tracks, other.id: [track(9, plays: 1, played: Date())]],
                recentTrackIds: [1, 3]
            )

            #expect(rows.count == 1)
            let row = try #require(rows.first)
            #expect(row.ref.playlistId == playlist.id)
            #expect(row.trackCount == 3)
            #expect(row.lastPlayed == pooled)
        }

        // MARK: Helpers

        @Test("duplicate clauses are empty unless duplicates are hidden")
        func duplicateClause() {
            #expect(DatabaseManager.duplicateClause(false) == "")
            #expect(DatabaseManager.duplicateClause(false, alias: "t") == "")
            #expect(DatabaseManager.duplicateClause(true) == "AND is_duplicate = 0")
            #expect(DatabaseManager.duplicateClause(true, alias: "t") == "AND t.is_duplicate = 0")
        }

        @Test("decade counts sum the years inside each decade")
        func decadeCounts() {
            let decades = DatabaseManager.discoverDecadeTrackCounts(from: ["1995": 2, "1999": 3, "2001": 1])
            #expect(decades == ["1990s": 5, "2000s": 1])
            #expect(DatabaseManager.discoverDecadeTrackCounts(from: [:]).isEmpty)
        }

        @Test("a count map skips rows without a name and keeps zero counts")
        func countMap() throws {
            let rows = try DatabaseQueue().read { db in
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT 'Rock' AS name, 3 AS track_count
                        UNION ALL SELECT 'Jazz', 0
                        UNION ALL SELECT NULL, 9
                        """
                )
            }
            #expect(DatabaseManager.countMap(rows) == ["Rock": 3, "Jazz": 0])
            #expect(DatabaseManager.countMap([]).isEmpty)
        }

        @Test("artist artwork is only trusted when online images are off or the image has a source")
        func artistArtwork() {
            let data = Data([1, 2, 3])
            let sourced = Row(["artwork_data": data, "image_source": "fetched"])
            let carriedOver = Row(["artwork_data": data, "image_source": nil])

            #expect(DatabaseManager.artistArtwork(row: sourced, isImageFetchEnabled: true) == data)
            #expect(DatabaseManager.artistArtwork(row: carriedOver, isImageFetchEnabled: true) == nil)
            #expect(DatabaseManager.artistArtwork(row: carriedOver, isImageFetchEnabled: false) == data)
        }
    }
}

// MARK: - Entity models

@Suite("Discover entity models")
struct DiscoverEntityTests {
    @Test("entity refs are identified by stable identity, not by display name")
    func refIdentity() {
        #expect(DiscoverEntityRef.album(id: 1, title: "Old") == .album(id: 1, title: "New"))
        #expect(DiscoverEntityRef.album(id: 1, title: "Same") != .album(id: 2, title: "Same"))
        #expect(DiscoverEntityRef.album(id: nil, title: "Title") == .album(id: nil, title: "Title"))
        #expect(DiscoverEntityRef.artist(id: 5, name: "A") == .artist(id: 5, name: "B"))
        #expect(DiscoverEntityRef.artist(id: nil, name: "A") != .artist(id: nil, name: "B"))

        let playlist = UUID()
        #expect(DiscoverEntityRef.playlist(id: playlist, name: "x") == .playlist(id: playlist, name: "y"))
        #expect(DiscoverEntityRef.category(kind: .genre, value: "Rock") == .category(kind: .genre, value: "Rock"))
        #expect(DiscoverEntityRef.category(kind: .genre, value: "1990") != .category(kind: .year, value: "1990"))

        let set: Set<DiscoverEntityRef> = [.album(id: 1, title: "A"), .album(id: 1, title: "B")]
        #expect(set.count == 1)
    }

    @Test("entity refs survive encoding")
    func refCoding() throws {
        let refs: [DiscoverEntityRef] = [
            .album(id: 3, title: "Album"),
            .artist(id: nil, name: "Artist"),
            .playlist(id: UUID(), name: "Mix"),
            .category(kind: .decade, value: "1990s")
        ]
        let decoded = try JSONDecoder().decode([DiscoverEntityRef].self, from: JSONEncoder().encode(refs))
        #expect(decoded == refs)
        #expect(decoded.map(\.value) == ["Album", "Artist", "Mix", "1990s"])
    }

    @Test("kinds map to the library filter they browse by")
    func kindFilterTypes() {
        #expect(DiscoverEntityKind.album.filterType == .albums)
        #expect(DiscoverEntityKind.artist.filterType == .artists)
        #expect(DiscoverEntityKind.genre.filterType == .genres)
        #expect(DiscoverEntityKind.decade.filterType == .decades)
        #expect(DiscoverEntityKind.year.filterType == .years)
        #expect(DiscoverEntityKind.playlist.filterType == nil)
        #expect(DiscoverEntityKind.carouselOrder.count == 6)
        #expect(Set(DiscoverEntityKind.carouselOrder).count == 6)
    }

    @Test("the signals' SQL conditions match their Swift twins")
    func signalTwins() {
        #expect(DiscoverSignal.inRotation.sqlHaving.contains("hotTracks"))
        #expect(DiscoverSignal.neglected.sqlHaving.contains("maxPlayCount = 0"))
        #expect(DiscoverSignal.mostLoved.sqlHaving.contains("favoriteTracks"))

        let now = Date()
        #expect(DiscoverSignal.inRotation.admits(hotTracks: 1, lastPlayed: now, maxPlayCount: 5, favoriteTracks: 0, totalPlays: 5))
        #expect(!DiscoverSignal.inRotation.admits(hotTracks: 0, lastPlayed: now, maxPlayCount: 1, favoriteTracks: 0, totalPlays: 1))
        #expect(!DiscoverSignal.inRotation.admits(hotTracks: 1, lastPlayed: nil, maxPlayCount: 5, favoriteTracks: 0, totalPlays: 5))
        #expect(DiscoverSignal.neglected.admits(hotTracks: 0, lastPlayed: nil, maxPlayCount: 0, favoriteTracks: 0, totalPlays: 0))
        #expect(!DiscoverSignal.neglected.admits(hotTracks: 0, lastPlayed: nil, maxPlayCount: 1, favoriteTracks: 0, totalPlays: 1))
        #expect(DiscoverSignal.mostLoved.admits(hotTracks: 0, lastPlayed: nil, maxPlayCount: 0, favoriteTracks: 1, totalPlays: 0))
        #expect(DiscoverSignal.mostLoved.admits(hotTracks: 0, lastPlayed: nil, maxPlayCount: 1, favoriteTracks: 0, totalPlays: 1))
        #expect(!DiscoverSignal.mostLoved.admits(hotTracks: 0, lastPlayed: nil, maxPlayCount: 0, favoriteTracks: 0, totalPlays: 0))
    }

    @Test("row scores decay plays by age and weight stars above plays")
    func rowScores() {
        func row(hotPlays: Int, lastPlayed: Date?, favourites: Int = 0, total: Int = 0) -> DiscoverEntityRow {
            DiscoverEntityRow(
                ref: .category(kind: .genre, value: "Rock"),
                trackCount: 5,
                artworkData: nil,
                year: nil,
                artistName: nil,
                lastPlayed: lastPlayed,
                hotPlays: hotPlays,
                favoriteTracks: favourites,
                totalPlays: total
            )
        }

        #expect(row(hotPlays: 4, lastPlayed: nil).rotationScore == 0)
        #expect(abs(row(hotPlays: 4, lastPlayed: Date()).rotationScore - 4) < 0.01)
        let halfLife = Date().addingTimeInterval(-DiscoverSignal.rotationHalfLifeDays * 86_400)
        #expect(abs(row(hotPlays: 4, lastPlayed: halfLife).rotationScore - 2) < 0.01)
        // A date in the future is treated as now rather than boosting the score.
        #expect(abs(row(hotPlays: 4, lastPlayed: Date().addingTimeInterval(86_400)).rotationScore - 4) < 0.01)

        #expect(row(hotPlays: 0, lastPlayed: nil, favourites: 2, total: 7).lovedScore == 7 + 2 * DiscoverSignal.favoriteWeight)
    }

    @Test("section state tells loading from loaded")
    func sectionState() {
        #expect(DiscoverSection.loading.isLoading)
        #expect(DiscoverSection.loading.entities.isEmpty)
        #expect(!DiscoverSection.loaded([]).isLoading)
        #expect(DiscoverSection.loaded([]).entities.isEmpty)
    }

    @Test("an empty cache starts at the current version with nothing selected")
    func emptyCache() {
        let cache = DiscoverCache.empty
        #expect(cache.version == DiscoverCache.currentVersion)
        #expect(cache.carouselItemCount == DiscoverConfiguration.carouselItemCount)
        #expect(cache.featuredRefs.isEmpty)
        #expect(cache.mostLovedRefs.isEmpty)
        #expect(cache.freshMusicTrackIds.isEmpty)
        #expect(cache.lastScheduledUpdate == nil)
        #expect(cache.lovedSelectionGeneration == -1)
        #expect(!cache.isMostLovedUnlocked)
    }

    @Test("a cache round-trips through JSON")
    func cacheRoundTrip() throws {
        var cache = DiscoverCache.empty
        cache.featuredRefs = [.album(id: 1, title: "A")]
        cache.freshMusicTrackIds = [4, 5]
        cache.isMostLovedUnlocked = true
        cache.lovedSignalGeneration = 3

        let decoded = try JSONDecoder().decode(DiscoverCache.self, from: JSONEncoder().encode(cache))

        #expect(decoded.featuredRefs == cache.featuredRefs)
        #expect(decoded.freshMusicTrackIds == [4, 5])
        #expect(decoded.isMostLovedUnlocked)
        #expect(decoded.lovedSignalGeneration == 3)
    }

    @Test("a cache saved before the unlock flag existed still loads")
    func cacheWithoutUnlockFlag() throws {
        let json = """
            {"version":1,"carouselItemCount":25,"featuredRefs":[],"mostLovedRefs":[],
             "freshMusicTrackIds":[7],"lovedSignalGeneration":2,"lovedSelectionGeneration":-1}
            """
        let cache = try JSONDecoder().decode(DiscoverCache.self, from: Data(json.utf8))

        #expect(cache.version == 1)
        #expect(cache.freshMusicTrackIds == [7])
        #expect(cache.lastScheduledUpdate == nil)
        #expect(!cache.isMostLovedUnlocked)
    }

    @Test("persistence tokens compare by completions and quiescence")
    func persistenceToken() {
        let token = SmartPlaylistPersistenceToken(completions: 2, isQuiescent: true)
        #expect(token == SmartPlaylistPersistenceToken(completions: 2, isQuiescent: true))
        #expect(token != SmartPlaylistPersistenceToken(completions: 3, isQuiescent: true))
        #expect(token != SmartPlaylistPersistenceToken(completions: 2, isQuiescent: false))
    }
}
