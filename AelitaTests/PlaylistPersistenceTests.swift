import Foundation
import GRDB
import Testing
@testable import Aelita

private extension TestLibrary {
    /// Synchronous database access. Inside an `async` test, calling `queue.read`/`queue.write`
    /// directly picks GRDB's async overloads, which need `await` and `Sendable` closures.
    func dbRead<T>(_ body: (Database) throws -> T) throws -> T { try queue.read(body) }
    func dbWrite<T>(_ body: (Database) throws -> T) throws -> T { try queue.write(body) }

    /// A fresh library minus the pins and playlists a new database is seeded with, so tests
    /// see only the rows they create.
    static func withoutSeededData() throws -> TestLibrary {
        let library = try TestLibrary()
        try library.dbWrite { db in
            try db.execute(sql: "DELETE FROM pinned_items")
            try db.execute(sql: "DELETE FROM playlists")
        }
        return library
    }
}

// Playlist rows are the user's own work, unlike the rest of the library which can be rescanned, so
// these tests pin down what is written, what is loaded back, and what is left alone.
extension SharedState {
    @Suite("Playlist persistence")
    struct PlaylistPersistenceTests {
        // MARK: - Helpers

        /// A stored track as the app holds it: the model object carrying its database id.
        private func stored(_ library: TestLibrary, _ title: String) throws -> Track {
            var track = makeTrack(title: title)
            track.trackId = try library.addTrack(title)
            return track
        }

        private func storedTracks(_ library: TestLibrary, _ titles: [String]) throws -> [Track] {
            try titles.map { try stored(library, $0) }
        }

        private func titles(_ tracks: [Track]) -> [String] { tracks.map(\.title) }

        private func id(_ track: Track) throws -> Int64 { try #require(track.trackId) }

        private func positions(_ library: TestLibrary, _ playlist: Playlist) throws -> [Int] {
            try library.dbRead { db in
                try Int.fetchAll(
                    db,
                    sql: "SELECT position FROM playlist_tracks WHERE playlist_id = ? ORDER BY position",
                    arguments: [playlist.id.uuidString]
                )
            }
        }

        private func modified(_ library: TestLibrary, _ playlist: Playlist) throws -> Date? {
            try library.dbRead { db in
                try Date.fetchOne(db, sql: "SELECT date_modified FROM playlists WHERE id = ?", arguments: [playlist.id.uuidString])
            }
        }

        // MARK: - Saving and loading

        @Test("a saved regular playlist loads back with its tracks in order")
        func saveAndLoad() async throws {
            let library = try TestLibrary.withoutSeededData()
            let tracks = try storedTracks(library, ["C", "A", "B"])
            let playlist = Playlist(name: "Mix", tracks: tracks)

            try await library.manager.savePlaylistAsync(playlist)

            let loaded = library.manager.loadAllPlaylists()
            #expect(loaded.count == 1)
            #expect(loaded.first?.name == "Mix")
            #expect(loaded.first?.type == .regular)
            #expect(loaded.first?.trackCount == 3)
            #expect(loaded.first?.tracks.isEmpty == true)
            #expect(titles(library.manager.loadTracksForPlaylist(playlist.id)) == ["C", "A", "B"])
        }

        @Test("saving again replaces the membership but keeps each surviving track's date added")
        func resaveKeepsDateAdded() async throws {
            let library = try TestLibrary.withoutSeededData()
            let tracks = try storedTracks(library, ["A", "B", "C"])
            var playlist = Playlist(name: "Mix", tracks: Array(tracks.prefix(2)))
            try await library.manager.savePlaylistAsync(playlist)
            let before = library.manager.loadTracksForPlaylist(playlist.id)
            let firstDate = try #require(before.first?.dateAdded)

            playlist.tracks = [tracks[2], tracks[0]]
            try await library.manager.savePlaylistAsync(playlist)

            let after = library.manager.loadTracksForPlaylist(playlist.id)
            #expect(titles(after) == ["C", "A"])
            #expect(after.last?.dateAdded == firstDate)
        }

        @Test("tracks without a database id and repeated tracks are skipped when saving")
        func saveSkipsUnstoredAndDuplicates() async throws {
            let library = try TestLibrary.withoutSeededData()
            let real = try stored(library, "Real")
            let unstored = makeTrack(title: "Unstored")
            let playlist = Playlist(name: "Mix", tracks: [real, unstored, real])

            try await library.manager.savePlaylistAsync(playlist)

            #expect(titles(library.manager.loadTracksForPlaylist(playlist.id)) == ["Real"])
        }

        @Test("an empty playlist is saved and has no tracks")
        func emptyPlaylist() async throws {
            let library = try TestLibrary.withoutSeededData()
            let playlist = Playlist(name: "Empty")
            try await library.manager.savePlaylistAsync(playlist)

            #expect(library.manager.loadAllPlaylists().count == 1)
            #expect(library.manager.loadTracksForPlaylist(playlist.id).isEmpty)
        }

        @Test("a playlist's track no longer in the library simply drops out when loading")
        func deletedTrackDropsOut() async throws {
            let library = try TestLibrary.withoutSeededData()
            let tracks = try storedTracks(library, ["Keep", "Gone"])
            let playlist = Playlist(name: "Mix", tracks: tracks)
            try await library.manager.savePlaylistAsync(playlist)

            try library.dbWrite { db in
                try db.execute(sql: "DELETE FROM tracks WHERE id = ?", arguments: [tracks[1].trackId])
            }

            #expect(titles(library.manager.loadTracksForPlaylist(playlist.id)) == ["Keep"])
        }

        // MARK: - Smart playlists

        @Test("smart playlists round-trip their criteria")
        func smartCriteriaRoundTrip() async throws {
            let library = try TestLibrary.withoutSeededData()
            let criteria = SmartPlaylistCriteria(
                matchType: .any,
                rules: [.init(field: "artist", condition: .contains, value: "x")],
                groups: [.init(matchType: .all, rules: [.init(field: "year", condition: .greaterThan, value: "2000")])],
                limit: 25, sortBy: "playCount", sortAscending: false, autoUpdate: false
            )
            let playlist = Playlist(name: "Smart", criteria: criteria, isUserEditable: true)

            try await library.manager.savePlaylistAsync(playlist)

            let loaded = try #require(library.manager.loadAllPlaylists().first)
            #expect(loaded.type == .smart)
            #expect(loaded.smartCriteria == criteria)
            #expect(loaded.isUserEditable)
            #expect(!loaded.isContentEditable)
        }

        @Test("saving a smart playlist writes no tracks, and a frozen snapshot is stored on request")
        func smartSnapshot() async throws {
            let library = try TestLibrary.withoutSeededData()
            let tracks = try storedTracks(library, ["A", "B", "A again"])
            let playlist = Playlist(name: "Frozen", criteria: SmartPlaylistCriteria(autoUpdate: false))

            try await library.manager.savePlaylistAsync(playlist)
            #expect(library.manager.loadTracksForPlaylist(playlist.id).isEmpty)

            try await library.manager.saveSmartPlaylistSnapshot(playlistId: playlist.id, tracks: tracks + [tracks[0], makeTrack(title: "Unstored")])
            #expect(titles(library.manager.loadTracksForPlaylist(playlist.id)) == ["A", "B", "A again"])
            #expect(library.manager.loadAllPlaylists().first?.trackCount == 3)

            try await library.manager.saveSmartPlaylistSnapshot(playlistId: playlist.id, tracks: [tracks[1]])
            #expect(titles(library.manager.loadTracksForPlaylist(playlist.id)) == ["B"])
        }

        @Test("smart playlist counts are computed from the library")
        func smartCounts() async throws {
            let library = try TestLibrary.withoutSeededData()
            try library.addTrack("Rock 1", genre: "Rock")
            try library.addTrack("Rock 2", genre: "Rock")
            try library.addTrack("Jazz 1", genre: "Jazz")
            let rock = Playlist(name: "Rock", criteria: SmartPlaylistCriteria(rules: [.init(field: "title", condition: .startsWith, value: "Rock")]))
            let all = Playlist(name: "All", criteria: SmartPlaylistCriteria())
            let regular = Playlist(name: "Regular")

            let counts = await library.manager.getSmartPlaylistTrackCounts([rock, all, regular])

            #expect(counts[rock.id] == 2)
            #expect(counts[all.id] == 3)
            #expect(counts[regular.id] == nil)
            #expect(await library.manager.getSmartPlaylistTrackCounts([regular]).isEmpty)
        }

        // MARK: - Counts and ordering

        @Test("playlists load in their saved sort order")
        func playlistOrder() async throws {
            let library = try TestLibrary.withoutSeededData()
            let first = Playlist(name: "First")
            let second = Playlist(name: "Second")
            let third = Playlist(name: "Third")
            for playlist in [first, second, third] {
                try await library.manager.savePlaylistAsync(playlist)
            }

            try await library.manager.updatePlaylistsOrder([third, first, second])

            #expect(library.manager.loadAllPlaylists().map(\.name) == ["Third", "First", "Second"])
        }

        @Test("reordering touches only sort order, not names changed since the snapshot")
        func reorderDoesNotOverwriteNames() async throws {
            let library = try TestLibrary.withoutSeededData()
            var stale = Playlist(name: "Old Name")
            try await library.manager.savePlaylistAsync(stale)
            stale.name = "Renamed"
            try await library.manager.updatePlaylistMetadata(stale)
            stale.name = "Stale snapshot name"

            try await library.manager.updatePlaylistsOrder([stale])

            #expect(library.manager.loadAllPlaylists().first?.name == "Renamed")
        }

        // MARK: - Metadata

        @Test("renaming updates the playlist row and the pin that shows it")
        func renameUpdatesPin() async throws {
            let library = try TestLibrary.withoutSeededData()
            var playlist = Playlist(name: "Before")
            try await library.manager.savePlaylistAsync(playlist)
            try library.dbWrite { db in
                try db.execute(
                    sql: """
                        INSERT INTO pinned_items (item_type, playlist_id, display_name, sort_order, date_added)
                        VALUES ('playlist', ?, 'Before', 0, ?)
                        """,
                    arguments: [playlist.id.uuidString, Date()]
                )
            }

            playlist.name = "After"
            try await library.manager.updatePlaylistMetadata(playlist)

            #expect(library.manager.loadAllPlaylists().first?.name == "After")
            let pinName = try library.dbRead { db in
                try String.fetchOne(db, sql: "SELECT display_name FROM pinned_items WHERE playlist_id = ?", arguments: [playlist.id.uuidString])
            }
            #expect(pinName == "After")
        }

        @Test("cover artwork can be set, replaced and cleared")
        func artwork() async throws {
            let library = try TestLibrary.withoutSeededData()
            let playlist = Playlist(name: "Art")
            try await library.manager.savePlaylistAsync(playlist)
            let stamp = Date(timeIntervalSince1970: 1_700_000_000)

            try await library.manager.updatePlaylistArtwork(playlistId: playlist.id, artworkData: Data([1, 2, 3]), dateModified: stamp)
            #expect(library.manager.loadAllPlaylists().first?.coverArtworkData == Data([1, 2, 3]))
            #expect(try modified(library, playlist)?.timeIntervalSince1970 == stamp.timeIntervalSince1970)

            try await library.manager.updatePlaylistArtwork(playlistId: playlist.id, artworkData: nil, dateModified: stamp)
            #expect(library.manager.loadAllPlaylists().first?.coverArtworkData == nil)
        }

        // MARK: - Incremental edits

        @Test("appending adds only new tracks, after the existing ones, and reports how many")
        func append() async throws {
            let library = try TestLibrary.withoutSeededData()
            let tracks = try storedTracks(library, ["A", "B", "C", "D"])
            let playlist = Playlist(name: "Mix", tracks: Array(tracks.prefix(2)))
            try await library.manager.savePlaylistAsync(playlist)

            let added = try await library.manager.appendTracksToPlaylist(
                playlistId: playlist.id,
                tracks: [tracks[1], tracks[2], tracks[2], tracks[3], makeTrack(title: "Unstored")]
            )

            #expect(added == 2)
            #expect(titles(library.manager.loadTracksForPlaylist(playlist.id)) == ["A", "B", "C", "D"])
            #expect(try positions(library, playlist) == [0, 1, 2, 3])
        }

        @Test("appending nothing new leaves the playlist and its modified date alone")
        func appendNothing() async throws {
            let library = try TestLibrary.withoutSeededData()
            let tracks = try storedTracks(library, ["A"])
            let playlist = Playlist(name: "Mix", tracks: tracks)
            try await library.manager.savePlaylistAsync(playlist)
            let before = try modified(library, playlist)

            let added = try await library.manager.appendTracksToPlaylist(playlistId: playlist.id, tracks: tracks)

            #expect(added == 0)
            #expect(try modified(library, playlist) == before)
        }

        @Test("appending to a playlist with no tracks starts at position zero")
        func appendToEmpty() async throws {
            let library = try TestLibrary.withoutSeededData()
            let tracks = try storedTracks(library, ["A", "B"])
            let playlist = Playlist(name: "Mix")
            try await library.manager.savePlaylistAsync(playlist)

            try await library.manager.appendTracksToPlaylist(playlistId: playlist.id, tracks: tracks)

            #expect(try positions(library, playlist) == [0, 1])
        }

        @Test("removing tracks closes the gaps in the order")
        func removeMany() async throws {
            let library = try TestLibrary.withoutSeededData()
            let tracks = try storedTracks(library, ["A", "B", "C", "D", "E"])
            let playlist = Playlist(name: "Mix", tracks: tracks)
            try await library.manager.savePlaylistAsync(playlist)

            let ids = try tracks.map(id)

            try await library.manager.removeTracksFromPlaylist(playlistId: playlist.id, trackIds: [ids[1], ids[3], 424_242])

            #expect(titles(library.manager.loadTracksForPlaylist(playlist.id)) == ["A", "C", "E"])
            #expect(try positions(library, playlist) == [0, 1, 2])
        }

        @Test("removing no tracks does nothing")
        func removeNone() async throws {
            let library = try TestLibrary.withoutSeededData()
            let tracks = try storedTracks(library, ["A"])
            let playlist = Playlist(name: "Mix", tracks: tracks)
            try await library.manager.savePlaylistAsync(playlist)

            try await library.manager.removeTracksFromPlaylist(playlistId: playlist.id, trackIds: [])

            #expect(titles(library.manager.loadTracksForPlaylist(playlist.id)) == ["A"])
        }

        @Test("an explicit order rewrites positions only")
        func setOrder() async throws {
            let library = try TestLibrary.withoutSeededData()
            let tracks = try storedTracks(library, ["A", "B", "C"])
            let playlist = Playlist(name: "Mix", tracks: tracks)
            try await library.manager.savePlaylistAsync(playlist)
            let datesBefore = Dictionary(
                uniqueKeysWithValues: library.manager.loadTracksForPlaylist(playlist.id).map { ($0.title, $0.dateAdded) }
            )

            let ids = try tracks.map(id)

            try await library.manager.setPlaylistTrackOrder(playlistId: playlist.id, orderedTrackIds: [ids[2], ids[0], ids[1]])

            let reordered = library.manager.loadTracksForPlaylist(playlist.id)
            #expect(titles(reordered) == ["C", "A", "B"])
            for track in reordered {
                #expect(track.dateAdded == datesBefore[track.title] ?? nil)
            }
        }

        @Test("a single track can be added and removed, with positions kept contiguous")
        func singleTrackEdits() async throws {
            let library = try TestLibrary.withoutSeededData()
            let tracks = try storedTracks(library, ["A", "B", "C"])
            let playlist = Playlist(name: "Mix")
            try await library.manager.savePlaylistAsync(playlist)

            for track in tracks {
                #expect(await library.manager.addTrackToPlaylist(playlistId: playlist.id, track: track))
            }
            #expect(titles(library.manager.loadTracksForPlaylist(playlist.id)) == ["A", "B", "C"])

            let firstId = try id(tracks[0])
            #expect(await library.manager.removeTrackFromPlaylist(playlistId: playlist.id, trackId: firstId))
            #expect(titles(library.manager.loadTracksForPlaylist(playlist.id)) == ["B", "C"])
            #expect(try positions(library, playlist) == [0, 1])
        }

        @Test("adding a track that was never stored fails, and adding one twice fails the second time")
        func singleTrackFailures() async throws {
            let library = try TestLibrary.withoutSeededData()
            let track = try stored(library, "A")
            let playlist = Playlist(name: "Mix")
            try await library.manager.savePlaylistAsync(playlist)

            #expect(await library.manager.addTrackToPlaylist(playlistId: playlist.id, track: makeTrack(title: "Unstored")) == false)
            #expect(await library.manager.addTrackToPlaylist(playlistId: playlist.id, track: track))
            #expect(await library.manager.addTrackToPlaylist(playlistId: playlist.id, track: track) == false)
            #expect(titles(library.manager.loadTracksForPlaylist(playlist.id)) == ["A"])
        }

        // MARK: - Deleting

        @Test("deleting a playlist removes its memberships but not the tracks, and other playlists are untouched")
        func deletePlaylist() async throws {
            let library = try TestLibrary.withoutSeededData()
            let tracks = try storedTracks(library, ["A", "B"])
            let doomed = Playlist(name: "Doomed", tracks: tracks)
            let survivor = Playlist(name: "Survivor", tracks: tracks)
            try await library.manager.savePlaylistAsync(doomed)
            try await library.manager.savePlaylistAsync(survivor)

            try await library.manager.deletePlaylist(doomed.id)

            #expect(library.manager.loadAllPlaylists().map(\.name) == ["Survivor"])
            #expect(library.manager.loadTracksForPlaylist(doomed.id).isEmpty)
            #expect(titles(library.manager.loadTracksForPlaylist(survivor.id)) == ["A", "B"])
            let trackCount = try library.dbRead { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tracks") ?? 0 }
            #expect(trackCount == 2)
        }

        @Test("deleting a playlist that does not exist is harmless")
        func deleteMissing() async throws {
            let library = try TestLibrary.withoutSeededData()
            try await library.manager.deletePlaylist(UUID())
            #expect(library.manager.loadAllPlaylists().isEmpty)
        }
    }
}
