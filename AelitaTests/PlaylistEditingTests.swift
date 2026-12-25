import Foundation
import GRDB
import Testing
@testable import Aelita

// Playlists are the person's own work. Every edit is checked both on screen and in the
// database, and a write that fails must not leave the two disagreeing.

private struct Editor {
    let library: TestLibrary
    let manager: LibraryManager
    let playlists: PlaylistManager

    init() throws {
        library = try TestLibrary()
        // A new library is seeded with pins; the tests want only the ones they make.
        try library.libClearPins()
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

    /// Saved and reloaded, so it is known but its tracks are not in memory.
    func addSaved(_ name: String, _ tracks: [Track]) throws -> UUID {
        let playlist = Playlist(name: name, tracks: tracks)
        try library.manager.savePlaylist(playlist)
        playlists.loadPlaylists()
        return playlist.id
    }

    func playlist(_ id: UUID) -> Playlist? { playlists.playlists.first { $0.id == id } }

    func titles(in id: UUID) -> [String] { library.manager.loadTracksForPlaylist(id).map(\.title) }

    func count(_ sql: String, _ id: UUID) throws -> Int {
        try library.queue.read { db in
            try Int.fetchOne(db, sql: sql, arguments: [id.uuidString]) ?? 0
        }
    }

    func rows(in id: UUID) throws -> Int {
        try count("SELECT COUNT(*) FROM playlist_tracks WHERE playlist_id = ?", id)
    }

    func records(_ id: UUID) throws -> Int {
        try count("SELECT COUNT(*) FROM playlists WHERE id = ?", id)
    }
}

private func keepRule(autoUpdate: Bool = true) -> SmartPlaylistCriteria {
    SmartPlaylistCriteria(
        rules: [SmartPlaylistCriteria.Rule(field: "title", condition: .startsWith, value: "Keep")],
        autoUpdate: autoUpdate
    )
}

extension SharedState {
    @Suite("Playlist editing")
    struct PlaylistEditingTests {
        // MARK: Regular playlists

        @Test("a new playlist is saved with its tracks")
        @MainActor
        func create() async throws {
            let editor = try Editor()
            let tracks = try editor.addTracks(["T1", "T2"])

            let created = editor.playlists.createRegularPlaylist(name: "Mix", tracks: tracks)
            let saved = await waitUntil { editor.playlist(created.id)?.trackCount == 2 }

            #expect(saved)
            #expect(editor.titles(in: created.id) == ["T1", "T2"])
        }

        @Test("the name dialog needs a name, then clears itself")
        @MainActor
        func createFromModal() async throws {
            let editor = try Editor()
            editor.playlists.showCreatePlaylistModal(with: try editor.addTracks(["T1"]))
            let before = editor.playlists.playlists.count

            editor.playlists.createPlaylistFromModal()
            #expect(editor.playlists.playlists.count == before)
            #expect(editor.playlists.showingCreatePlaylistModal)

            editor.playlists.newPlaylistName = "Mix"
            editor.playlists.createPlaylistFromModal()

            let created = try #require(editor.playlists.playlists.first { $0.name == "Mix" })
            #expect(!editor.playlists.showingCreatePlaylistModal)
            #expect(editor.playlists.tracksToAddToNewPlaylist.isEmpty)
            let saved = await waitUntil { editor.playlist(created.id)?.trackCount == 1 }
            #expect(saved)
        }

        @Test("renaming and deleting reach the database and the pin")
        @MainActor
        func renameAndDelete() async throws {
            let editor = try Editor()
            let id = try editor.addSaved("Mix", try editor.addTracks(["T1"]))
            await editor.playlists.pinPlaylist(try #require(editor.playlist(id)))
            #expect(editor.playlists.isPlaylistPinned(try #require(editor.playlist(id))))

            editor.playlists.renamePlaylist(try #require(editor.playlist(id)), newName: "Renamed")
            let renamed = await waitUntil { editor.manager.pinnedItems.first?.displayName == "Renamed" }
            #expect(renamed)
            #expect(editor.library.manager.loadAllPlaylists().first { $0.id == id }?.name == "Renamed")

            editor.playlists.deletePlaylist(try #require(editor.playlist(id)))
            #expect(editor.playlist(id) == nil)
            let deleted = await waitUntil {
                (try? editor.records(id)) == 0 && editor.manager.pinnedItems.isEmpty
            }
            #expect(deleted)
            #expect(try editor.library.libInt("SELECT COUNT(*) FROM tracks") == 1)
        }

        @Test("a built-in playlist can't be renamed or deleted")
        @MainActor
        func builtIn() async throws {
            let editor = try Editor()
            let favorites = try #require(
                editor.playlists.playlists.first { $0.name == DefaultPlaylists.favorites }
            )

            editor.playlists.renamePlaylist(favorites, newName: "Mine")
            editor.playlists.deletePlaylist(favorites)

            #expect(editor.playlist(favorites.id)?.name == DefaultPlaylists.favorites)
        }

        @Test("several tracks are added and removed, whether or not the playlist is open")
        @MainActor
        func bulk() async throws {
            let editor = try Editor()
            let tracks = try editor.addTracks(["T1", "T2", "T3"])
            let id = try editor.addSaved("Mix", [tracks[0]])

            await editor.playlists.addTracksToPlaylist(tracks: [tracks[1], tracks[2]], playlistID: id)
            #expect(editor.playlist(id)?.trackCount == 3)
            await editor.playlists.removeTracksFromPlaylist(tracks: [tracks[1]], playlistID: id)
            #expect(editor.playlist(id)?.trackCount == 2)
            #expect(editor.titles(in: id) == ["T1", "T3"])

            // Open it, so the in-memory list is maintained too.
            await editor.playlists.addTrackToRegularPlaylist(track: tracks[0], playlistID: id)
            await editor.playlists.addTracksToPlaylist(tracks: [tracks[0], tracks[1]], playlistID: id)
            #expect(editor.playlist(id)?.tracks.map(\.title) == ["T1", "T3", "T2"])
            await editor.playlists.removeTracksFromPlaylist(tracks: [tracks[0]], playlistID: id)
            #expect(editor.playlist(id)?.tracks.map(\.title) == ["T3", "T2"])
            #expect(editor.titles(in: id) == ["T3", "T2"])
        }

        @Test("a new order is shown and saved")
        @MainActor
        func reorderTracks() async throws {
            let editor = try Editor()
            let tracks = try editor.addTracks(["T1", "T2", "T3"])
            let id = try editor.addSaved("Mix", tracks)
            await editor.playlists.addTrackToRegularPlaylist(track: tracks[0], playlistID: id)
            let ids = tracks.compactMap(\.trackId)

            await editor.playlists.applyPlaylistTrackOrder(playlistID: id, orderedTrackIds: ids.reversed())

            #expect(editor.playlist(id)?.tracks.map(\.title) == ["T3", "T2", "T1"])
            #expect(editor.titles(in: id) == ["T3", "T2", "T1"])
        }

        @Test("a failed add or removal is undone on screen")
        @MainActor
        func failedWrites() async throws {
            let editor = try Editor()
            let tracks = try editor.addTracks(["T1", "T2"])
            let id = try editor.addSaved("Mix", [tracks[0]])
            try editor.library.libExec(
                "CREATE TRIGGER no_add BEFORE INSERT ON playlist_tracks BEGIN SELECT RAISE(ABORT, 'no'); END"
            )
            try editor.library.libExec(
                "CREATE TRIGGER no_remove BEFORE DELETE ON playlist_tracks BEGIN SELECT RAISE(ABORT, 'no'); END"
            )

            await editor.playlists.addTrackToRegularPlaylist(track: tracks[1], playlistID: id)
            #expect(editor.playlist(id)?.tracks.map(\.title) == ["T1"])

            await editor.playlists.removeTrackFromRegularPlaylist(track: tracks[0], playlistID: id)
            #expect(editor.playlist(id)?.tracks.map(\.title) == ["T1"])
            #expect(try editor.rows(in: id) == 1)
        }

        @Test("a track is removed through the playlist's ID")
        @MainActor
        func removeByID() async throws {
            let editor = try Editor()
            let tracks = try editor.addTracks(["T1", "T2"])
            let id = try editor.addSaved("Mix", tracks)
            await editor.playlists.addTrackToRegularPlaylist(track: tracks[0], playlistID: id)

            editor.playlists.removeTrackFromPlaylist(track: tracks[0], playlistID: id)
            let removed = await waitUntil { (try? editor.rows(in: id)) == 1 }

            #expect(removed)
        }

        @Test("a pinned playlist serves its tracks")
        @MainActor
        func pinnedTracks() async throws {
            let editor = try Editor()
            let id = try editor.addSaved("Mix", try editor.addTracks(["T1", "T2"]))
            let playlist = try #require(editor.playlist(id))

            await editor.playlists.pinPlaylist(playlist)
            let item = try #require(editor.manager.pinnedItems.first)
            #expect(editor.playlists.getTracksForPinnedPlaylist(item).map(\.title) == ["T1", "T2"])

            await editor.playlists.unpinPlaylist(playlist)
            #expect(!editor.playlists.isPlaylistPinned(playlist))
        }

        @Test("the sidebar order is saved, and new playlists go to the end")
        @MainActor
        func sidebarOrder() async throws {
            let editor = try Editor()
            let first = try editor.addSaved("A", [])
            let second = try editor.addSaved("B", [])
            var reordered = editor.playlists.playlists.filter { $0.id != first && $0.id != second }
            reordered.append(try #require(editor.playlist(second)))
            reordered.append(try #require(editor.playlist(first)))

            editor.playlists.reorderPlaylists(reordered)

            let sorted = editor.playlists.sortPlaylists(editor.playlists.playlists)
            #expect(sorted.filter { $0.type == .regular }.map(\.name) == ["B", "A"])
            #expect(editor.playlists.nextUserPlaylistSortOrder() == reordered.count)
            let saved = await waitUntil {
                let stored = editor.library.manager.loadAllPlaylists()
                let orderOfA = stored.first { $0.id == first }?.sortOrder
                let orderOfB = stored.first { $0.id == second }?.sortOrder
                return (orderOfB ?? 0) < (orderOfA ?? 0)
            }
            #expect(saved)
        }

        // MARK: Smart playlists

        @Test("a smart playlist is saved and filled by its rules, and follows the library")
        @MainActor
        func smart() async throws {
            let editor = try Editor()
            _ = try editor.addTracks(["Keep 1", "Drop"])

            let created = editor.playlists.createSmartPlaylist(name: "Kept", criteria: keepRule())
            await editor.playlists.smartPersistenceTails[created.id]?.value

            #expect(try editor.records(created.id) == 1)
            #expect(editor.playlist(created.id)?.tracks.map(\.title) == ["Keep 1"])
            #expect(await editor.playlists.countMatches(for: keepRule()) == 1)

            _ = try editor.addTracks(["Keep 2"])
            editor.playlists.updateSmartPlaylists()
            let refreshed = await waitUntil { editor.playlist(created.id)?.trackCount == 2 }
            #expect(refreshed)
        }

        @Test("a frozen playlist keeps the tracks it was made with")
        @MainActor
        func frozen() async throws {
            let editor = try Editor()
            _ = try editor.addTracks(["Keep 1"])
            let created = editor.playlists.createSmartPlaylist(name: "Then", criteria: keepRule(autoUpdate: false))
            await editor.playlists.smartPersistenceTails[created.id]?.value

            _ = try editor.addTracks(["Keep 2"])
            await editor.playlists.loadSmartPlaylistTracks(try #require(editor.playlist(created.id)))

            #expect(try editor.rows(in: created.id) == 1)
            #expect(editor.playlist(created.id)?.tracks.map(\.title) == ["Keep 1"])
        }

        @Test("deleting a smart playlist while it is still saving does not bring it back")
        @MainActor
        func deleteWhileSaving() async throws {
            let editor = try Editor()
            let created = editor.playlists.createSmartPlaylist(name: "Gone", criteria: keepRule())
            let pending = editor.playlists.smartPersistenceTails[created.id]

            editor.playlists.deletePlaylist(created)
            await pending?.value

            #expect(editor.playlist(created.id) == nil)
            #expect(try editor.records(created.id) == 0)
        }

        @Test("of two quick edits the last one wins; a new title alone keeps the tracks")
        @MainActor
        func editCriteria() async throws {
            let editor = try Editor()
            _ = try editor.addTracks(["Keep 1", "Other"])
            let created = editor.playlists.createSmartPlaylist(name: "One", criteria: keepRule())
            await editor.playlists.smartPersistenceTails[created.id]?.value
            let other = SmartPlaylistCriteria(
                rules: [SmartPlaylistCriteria.Rule(field: "title", condition: .equals, value: "Other")]
            )

            editor.playlists.updateSmartPlaylistCriteria(playlistID: created.id, name: "Two", criteria: keepRule())
            #expect(editor.playlist(created.id)?.tracks.count == 1)

            editor.playlists.updateSmartPlaylistCriteria(
                playlistID: created.id, name: "Three", criteria: keepRule(autoUpdate: false)
            )
            editor.playlists.updateSmartPlaylistCriteria(playlistID: created.id, name: "Four", criteria: other)
            await editor.playlists.smartPersistenceTails[created.id]?.value

            let stored = editor.library.manager.loadAllPlaylists().first { $0.id == created.id }
            #expect(stored?.name == "Four")
            #expect(stored?.smartCriteria == other)
            #expect(editor.playlist(created.id)?.tracks.map(\.title) == ["Other"])
        }

        @Test("several tracks can be made favorites, then toggled back")
        @MainActor
        func toggleFavorites() async throws {
            let editor = try Editor()
            let tracks = try editor.addTracks(["T1", "T2"])

            editor.playlists.toggleFavorite(for: tracks, setTo: true)
            let marked = await waitUntil {
                (try? editor.library.libInt("SELECT COUNT(*) FROM tracks WHERE is_favorite = 1")) == 2
            }
            #expect(marked)

            var favorite = tracks[0]
            favorite.isFavorite = true
            editor.playlists.toggleFavorite(for: favorite, currentState: true)
            let cleared = await waitUntil {
                (try? editor.library.libInt("SELECT COUNT(*) FROM tracks WHERE is_favorite = 1")) == 1
            }
            #expect(cleared)
        }
    }
}
