import Foundation
import GRDB
import Testing
@testable import Aelita

// Ratings, favorites and play counts can't be recovered from anywhere else, and every list on
// screen holds its own copy of a track.

private struct Player {
    let library: TestLibrary
    let manager: LibraryManager
    let playlists: PlaylistManager

    init() throws {
        library = try TestLibrary()
        manager = library.libraryManager()
        playlists = PlaylistManager()
        playlists.libraryManager = manager
        playlists.loadPlaylists()
    }

    func addTracks(_ titles: [String]) throws -> [Track] {
        let ids = try titles.map { try library.addTrack($0) }
        let found = library.manager.getTracks(byIds: ids)
        return ids.compactMap { id in found.first { $0.trackId == id } }
    }

    /// Saves a regular playlist and reloads, so it is known but its tracks are not loaded.
    func addPlaylist(_ name: String, _ tracks: [Track]) throws -> UUID {
        let playlist = Playlist(name: name, tracks: tracks)
        try library.manager.savePlaylist(playlist)
        playlists.loadPlaylists()
        return playlist.id
    }

    func playlist(_ id: UUID) -> Playlist? { playlists.playlists.first { $0.id == id } }

    func stored(_ column: String, _ track: Track) throws -> Int {
        try library.libInt("SELECT COALESCE(\(column), 0) FROM tracks WHERE id = \(track.trackId ?? -1)")
    }

    func rows(in playlist: UUID) throws -> Int {
        try library.queue.read { db in
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM playlist_tracks WHERE playlist_id = ?",
                arguments: [playlist.uuidString]
            ) ?? 0
        }
    }
}

extension SharedState {
    @Suite("Playlist track updates")
    struct PlaylistTrackUpdateTests {
        // MARK: Statistics

        @Test("a rating is stored, shown in the queue, and can be cleared")
        @MainActor
        func rating() async throws {
            let player = try Player()
            let track = try player.addTracks(["T1"])[0]
            player.playlists.currentQueue = [track]

            await player.playlists.updateTrackRating(track: track, rating: 4)

            #expect(try player.stored("rating", track) == 4)
            #expect(player.playlists.currentQueue[0].rating == 4)

            await player.playlists.updateTrackRatings(nil, for: [track])

            #expect(try player.stored("rating", track) == 0)
            #expect(player.playlists.currentQueue[0].rating == nil)
        }

        @Test("an impossible rating and a track outside the library change nothing")
        @MainActor
        func rejected() async throws {
            let player = try Player()
            let track = try player.addTracks(["T1"])[0]
            let outside = Track(url: URL(fileURLWithPath: "/elsewhere.mp3"))

            await player.playlists.updateTrackRating(track: track, rating: 6)
            await player.playlists.updateTrackRating(track: outside, rating: 3)
            await player.playlists.updateTrackFavoriteStatus(track: outside, isFavorite: true)

            #expect(try player.stored("rating", track) == 0)
            #expect(try player.library.libInt("SELECT COUNT(*) FROM tracks WHERE is_favorite") == 0)
        }

        @Test("a favorite is stored and joins the Favorites playlist")
        @MainActor
        func favorite() async throws {
            let player = try Player()
            let track = try player.addTracks(["T1"])[0]
            player.playlists.currentQueue = [track]
            let favorites = try #require(
                player.playlists.playlists.first { $0.name == DefaultPlaylists.favorites }
            )

            await player.playlists.updateTrackFavoriteStatus(track: track, isFavorite: true)

            #expect(try player.stored("is_favorite", track) == 1)
            #expect(player.playlists.currentQueue[0].isFavorite)
            let joined = await waitUntil {
                player.playlist(favorites.id)?.tracks.map(\.trackId) == [track.trackId]
            }
            #expect(joined)
        }

        @Test("a play is counted once and reaches the copies held in lists")
        @MainActor
        func playCount() async throws {
            let player = try Player()
            let tracks = try player.addTracks(["T1", "T2"])
            player.playlists.currentQueue = tracks
            player.manager.searchResults = tracks

            player.playlists.incrementPlayCount(for: tracks[0])
            let updated = await waitUntil { player.playlists.currentQueue[0].playCount == 1 }

            #expect(updated)
            #expect(try player.stored("play_count", tracks[0]) == 1)
            #expect(try player.stored("play_count", tracks[1]) == 0)
            #expect(player.playlists.currentQueue[0].lastPlayedDate != nil)
            #expect(player.playlists.currentQueue[1].playCount == 0)
        }

        // MARK: Membership

        @Test("adding to a playlist twice keeps one copy, and removing takes it out")
        @MainActor
        func membership() async throws {
            let player = try Player()
            let tracks = try player.addTracks(["T1", "T2"])
            let id = try player.addPlaylist("Mix", [tracks[0]])

            await player.playlists.addTrackToRegularPlaylist(track: tracks[1], playlistID: id)
            await player.playlists.addTrackToRegularPlaylist(track: tracks[1], playlistID: id)

            #expect(try player.rows(in: id) == 2)
            #expect(player.playlist(id)?.trackCount == 2)

            await player.playlists.removeTrackFromRegularPlaylist(track: tracks[0], playlistID: id)

            #expect(try player.rows(in: id) == 1)
            #expect(player.playlist(id)?.tracks.map(\.trackId) == [tracks[1].trackId])
        }

        // MARK: After files move or are deleted

        @Test("the queue follows a track whose file moved")
        @MainActor
        func relocated() throws {
            let player = try Player()
            player.playlists.currentQueue = try player.addTracks(["T1"])
            try player.library.libExec("UPDATE tracks SET path = '/Music/new/T1.mp3'")

            player.playlists.reconcileRelocatedTracks()

            #expect(player.playlists.currentQueue.map(\.url.path) == ["/Music/new/T1.mp3"])
        }

        @Test("deleted tracks leave the queue and loaded playlists, and the cursor follows")
        @MainActor
        func forgetDeleted() async throws {
            let player = try Player()
            let tracks = try player.addTracks(["T1", "T2", "T3"])
            let id = try player.addPlaylist("Mix", tracks)
            await player.playlists.addTrackToRegularPlaylist(track: tracks[0], playlistID: id)
            player.playlists.currentQueue = tracks
            player.playlists.currentQueueIndex = 1

            player.playlists.forgetDeletedTracks(withIds: [try #require(tracks[0].trackId)])

            #expect(player.playlists.currentQueue.map(\.title) == ["T2", "T3"])
            #expect(player.playlists.currentQueueIndex == 0)
            #expect(player.playlist(id)?.tracks.map(\.title) == ["T2", "T3"])
            #expect(player.playlist(id)?.trackCount == 2)
        }

        @Test("a playlist that was never opened has its count read again")
        @MainActor
        func forgetDeletedUnopened() async throws {
            let player = try Player()
            let tracks = try player.addTracks(["T1", "T2"])
            let id = try player.addPlaylist("Mix", tracks)
            let gone = try #require(tracks[0].trackId)
            try player.library.libExec("DELETE FROM tracks WHERE id = ?", [gone])

            player.playlists.forgetDeletedTracks(withIds: [gone])
            let recounted = await waitUntil { player.playlist(id)?.trackCount == 1 }

            #expect(recounted)
        }
    }
}
