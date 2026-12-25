import Foundation
import Testing
@testable import Aelita

/// The playlist manager's own state: ordering, creation, renaming, membership and the editor
/// flags the sidebar drives. No library is attached, so nothing here touches a database; the
/// last tests check that every database-backed call quietly does nothing in that case.
@Suite("Playlist manager state")
struct PlaylistManagerStateTests {
    private func playlist(
        _ name: String,
        type: PlaylistType = .regular,
        order: Int = 0,
        created: TimeInterval = 0,
        editable: Bool = true,
        contentEditable: Bool = true,
        tracks: [Track] = []
    ) -> Playlist {
        var playlist = Playlist(
            id: UUID(),
            name: name,
            tracks: tracks,
            dateCreated: Date(timeIntervalSince1970: created),
            dateModified: Date(timeIntervalSince1970: created),
            coverArtworkData: nil,
            type: type,
            isUserEditable: editable,
            isContentEditable: contentEditable,
            smartCriteria: type == .smart ? SmartPlaylistCriteria() : nil
        )
        playlist.sortOrder = order
        return playlist
    }

    private func stored(_ id: Int64) -> Track {
        var track = makeTrack(title: "Track \(id)")
        track.trackId = id
        return track
    }

    private func names(_ manager: PlaylistManager) -> [String] { manager.playlists.map(\.name) }

    // MARK: - Ordering

    @Test("smart playlists come first by age, then regular playlists and collections by their order")
    func sorting() {
        let manager = PlaylistManager()
        let sorted = manager.sortPlaylists([
            playlist("Regular B", order: 2, created: 10),
            playlist("Smart Late", type: .smart, created: 30),
            playlist("Collection", type: .stations, order: 1, created: 20),
            playlist("Smart Early", type: .smart, created: 5),
            playlist("Regular A", order: 0, created: 40)
        ])

        #expect(sorted.map(\.name) == ["Smart Early", "Smart Late", "Regular A", "Collection", "Regular B"])
    }

    @Test("playlists with the same order are ranked by when they were made")
    func sortingTieBreak() {
        let manager = PlaylistManager()
        let sorted = manager.sortPlaylists([
            playlist("Newer", order: 1, created: 20),
            playlist("Older", order: 1, created: 10)
        ])
        #expect(sorted.map(\.name) == ["Older", "Newer"])
    }

    @Test("a new playlist is ordered after every playlist and collection the user arranged")
    func nextSortOrder() {
        let manager = PlaylistManager()
        #expect(manager.nextUserPlaylistSortOrder() == 0)

        manager.playlists = [
            playlist("Regular", order: 3),
            playlist("Collection", type: .stations, order: 5),
            playlist("Smart", type: .smart, order: 99)
        ]
        #expect(manager.nextUserPlaylistSortOrder() == 6)
    }

    // MARK: - Creating

    @Test("created playlists are regular, editable and ordered one after another")
    func create() {
        let manager = PlaylistManager()
        let first = manager.createPlaylist(name: "First")
        let second = manager.createPlaylist(name: "Second")

        #expect(first.type == .regular)
        #expect(first.isUserEditable)
        #expect(first.isContentEditable)
        #expect(names(manager) == ["First", "Second"])
        #expect(manager.playlists.map(\.sortOrder) == [0, 1])
        #expect(manager.playlists.map(\.id) == [first.id, second.id])
    }

    @Test("creating a playlist announces it so the sidebar can open it")
    func createPostsNavigation() {
        final class Box: @unchecked Sendable { var ids: [UUID] = [] }
        let box = Box()
        let observer = NotificationCenter.default.addObserver(forName: .navigateToPlaylists, object: nil, queue: nil) { note in
            if let id = note.userInfo?["playlistID"] as? UUID { box.ids.append(id) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let created = PlaylistManager().createRegularPlaylist(name: "Announced")

        #expect(box.ids.contains(created.id))
    }

    @Test("the name dialog creates a playlist and resets itself")
    func createFromModal() {
        let manager = PlaylistManager()
        manager.showCreatePlaylistModal(with: [makeTrack(title: "Queued")])
        #expect(manager.showingCreatePlaylistModal)
        #expect(manager.tracksToAddToNewPlaylist.count == 1)
        #expect(manager.newPlaylistName.isEmpty)

        // An empty name keeps the dialog open and creates nothing.
        manager.createPlaylistFromModal()
        #expect(manager.playlists.isEmpty)
        #expect(manager.showingCreatePlaylistModal)

        manager.newPlaylistName = "From Dialog"
        manager.createPlaylistFromModal()

        #expect(names(manager) == ["From Dialog"])
        #expect(manager.newPlaylistName.isEmpty)
        #expect(manager.tracksToAddToNewPlaylist.isEmpty)
        #expect(!manager.showingCreatePlaylistModal)
    }

    @Test("the editor opens blank for a new playlist and filled for an existing one")
    func regularPlaylistEditor() {
        let manager = PlaylistManager()
        let regular = playlist("Mine")

        manager.showEditRegularPlaylistModal(regular)
        #expect(manager.showingRegularPlaylistEditor)
        #expect(manager.regularPlaylistToEdit?.id == regular.id)

        manager.showCreateRegularPlaylistModal()
        #expect(manager.showingRegularPlaylistEditor)
        #expect(manager.regularPlaylistToEdit == nil)
    }

    @Test("only a user's regular playlist can be edited in the editor")
    func regularPlaylistEditorGuards() {
        let manager = PlaylistManager()
        manager.showEditRegularPlaylistModal(playlist("Smart", type: .smart))
        manager.showEditRegularPlaylistModal(playlist("Locked", editable: false))
        manager.showEditRegularPlaylistModal(playlist("Collection", type: .stations))

        #expect(!manager.showingRegularPlaylistEditor)
        #expect(manager.regularPlaylistToEdit == nil)
    }

    // MARK: - Renaming and deleting

    @Test("renaming changes the name and the modified date")
    func rename() {
        let manager = PlaylistManager()
        let original = playlist("Before", created: 100)
        manager.playlists = [original]

        manager.renamePlaylist(original, newName: "After")

        #expect(names(manager) == ["After"])
        #expect(manager.playlists[0].id == original.id)
        #expect(manager.playlists[0].dateModified > original.dateModified)
    }

    @Test("system playlists cannot be renamed or deleted")
    func systemPlaylistsAreProtected() {
        let manager = PlaylistManager()
        let system = playlist("Favorites", type: .smart, editable: false)
        manager.playlists = [system]

        manager.renamePlaylist(system, newName: "Renamed")
        manager.deletePlaylist(system)

        #expect(names(manager) == ["Favorites"])
    }

    @Test("deleting removes only that playlist")
    func delete() {
        let manager = PlaylistManager()
        let keep = playlist("Keep")
        let drop = playlist("Drop")
        manager.playlists = [keep, drop]

        manager.deletePlaylist(drop)

        #expect(manager.playlists.map(\.id) == [keep.id])
    }

    // MARK: - Membership

    @Test("adding a track appends it once, stamps when it was added, and counts it")
    func addTrack() async {
        let manager = PlaylistManager()
        let target = playlist("Target")
        manager.playlists = [target]
        let track = stored(1)

        await manager.addTrackToRegularPlaylist(track: track, playlistID: target.id)
        await manager.addTrackToRegularPlaylist(track: track, playlistID: target.id)
        await manager.addTrackToRegularPlaylist(track: stored(2), playlistID: target.id)

        let updated = manager.playlists[0]
        #expect(updated.tracks.compactMap(\.trackId) == [1, 2])
        #expect(updated.trackCount == 2)
        #expect(updated.tracks.allSatisfy { $0.dateAdded != nil })
    }

    @Test("tracks only go into regular playlists the user can change")
    func addTrackGuards() async {
        let manager = PlaylistManager()
        let smart = playlist("Smart", type: .smart)
        let locked = playlist("Locked", contentEditable: false)
        let collection = playlist("Collection", type: .stations)
        manager.playlists = [smart, locked, collection]

        for target in [smart, locked, collection] {
            await manager.addTrackToRegularPlaylist(track: stored(1), playlistID: target.id)
        }
        await manager.addTrackToRegularPlaylist(track: stored(1), playlistID: UUID())

        #expect(manager.playlists.allSatisfy { $0.tracks.isEmpty })
    }

    @Test("removing needs a library, so without one nothing changes")
    func removeWithoutLibrary() async {
        let manager = PlaylistManager()
        let target = playlist("Target", tracks: [stored(1), stored(2)])
        manager.playlists = [target]

        await manager.removeTrackFromRegularPlaylist(track: stored(1), playlistID: target.id)
        await manager.removeTracksFromPlaylist(tracks: [stored(1)], playlistID: target.id)
        await manager.addTracksToPlaylist(tracks: [stored(3)], playlistID: target.id)
        await manager.applyPlaylistTrackOrder(playlistID: target.id, orderedTrackIds: [2, 1])

        #expect(manager.playlists[0].tracks.compactMap(\.trackId) == [1, 2])
    }

    @Test("a playlist's tracks come from memory when there is no library to load from")
    func playlistTracks() {
        let manager = PlaylistManager()
        let tracks = [stored(1), stored(2)]
        let regular = playlist("Regular", tracks: tracks)
        let smart = playlist("Smart", type: .smart, tracks: tracks)
        let empty = playlist("Empty")
        manager.playlists = [regular, smart, empty]

        #expect(manager.getPlaylistTracks(regular).count == 2)
        #expect(manager.getPlaylistTracks(smart).count == 2)
        #expect(manager.getPlaylistTracks(empty).isEmpty)

        manager.loadPlaylistTracks(for: empty.id)
        manager.loadPlaylistTracks(for: UUID())
        #expect(manager.playlists[2].tracks.isEmpty)
    }

    // MARK: - Without a library

    @Test("loading, counting and reordering do nothing without a library")
    func libraryBackedCallsAreInert() async {
        let manager = PlaylistManager()
        let first = playlist("First", order: 0)
        let second = playlist("Second", order: 1)
        manager.playlists = [first, second]

        manager.loadPlaylists()
        manager.updateSmartPlaylistCounts()
        manager.reorderPlaylists([second, first])
        let artworkSaved = await manager.updatePlaylistArtwork(first, artworkData: Data([1]))

        #expect(names(manager) == ["First", "Second"])
        #expect(manager.playlists.map(\.sortOrder) == [0, 1])
        #expect(!artworkSaved)
    }

    @Test("a system playlist's artwork cannot be changed")
    func systemArtwork() async {
        let manager = PlaylistManager()
        let system = playlist("Favorites", type: .smart, editable: false)
        #expect(await manager.updatePlaylistArtwork(system, artworkData: Data([1])) == false)
    }

    @Test("pinning needs a library")
    func pinningWithoutLibrary() async {
        let manager = PlaylistManager()
        let target = playlist("Pinned")
        let item = PinnedItem(folderPath: "/Music", name: "Music")

        await manager.pinPlaylist(target)
        await manager.unpinPlaylist(target)
        await manager.handlePlaylistDeletionForPinnedItems(target.id)

        #expect(!manager.isPlaylistPinned(target))
        #expect(manager.getTracksForPinnedPlaylist(item).isEmpty)
    }

    @Test("station collections need a library")
    func stationCollectionsWithoutLibrary() async {
        let manager = PlaylistManager()
        let collection = playlist("Radio", type: .stations)
        manager.playlists = [collection, playlist("Regular")]

        let created = await manager.createStationCollection(name: "New", stationIds: [1])
        let updated = await manager.updateStationCollection(collection, name: "Renamed", stationIds: [1])
        await manager.addStations([], to: collection)
        await manager.removeStations([], from: collection)
        await manager.refreshAllStationCollectionCounts()

        #expect(created == nil)
        #expect(!updated)
        #expect(manager.collections(containing: []).isEmpty)
        #expect(manager.stations(in: collection).isEmpty)
        #expect(manager.stationCollections.map(\.name) == ["Radio"])
    }

    @Test("the collection dialogs track what the user is creating or editing")
    func stationCollectionModals() {
        let manager = PlaylistManager()
        let collection = playlist("Radio", type: .stations)
        var station = RadioStation(name: "FM", streamURL: "https://radio.example/fm")
        station.id = 4

        manager.showCreateStationCollectionModal(with: [station])
        #expect(manager.showingCreateStationCollectionModal)
        #expect(manager.stationsToAddToNewCollection.count == 1)
        #expect(manager.newStationCollectionName.isEmpty)

        manager.showEditStationCollectionModal(collection)
        #expect(manager.showingStationCollectionEditor)
        #expect(manager.stationCollectionToEdit?.id == collection.id)

        manager.showCreateStationCollectionEditor()
        #expect(manager.stationCollectionToEdit == nil)

        // Only a station collection opens in its editor.
        manager.stationCollectionToEdit = nil
        manager.showEditStationCollectionModal(playlist("Regular"))
        #expect(manager.stationCollectionToEdit == nil)

        // A nameless dialog creates nothing and stays open.
        manager.createStationCollectionFromModal()
        #expect(manager.showingCreateStationCollectionModal)
        #expect(!manager.isCreatingStationCollection)
    }

    @Test("ratings and favourites need a stored track, and ratings a valid value")
    func trackUpdateGuards() async {
        let manager = PlaylistManager()
        let unsaved = makeTrack(title: "Unsaved")

        await manager.updateTrackFavoriteStatus(track: unsaved, isFavorite: true)
        await manager.updateTrackRating(track: unsaved, rating: 3)
        await manager.updateTrackRating(track: stored(1), rating: 6)
        await manager.updateTrackRating(track: stored(1), rating: 0)
        await manager.updateTrackRatings(3, for: [stored(1), stored(2)])
        manager.setRating(4, for: stored(1))
        manager.setRating(nil, for: [stored(1)])

        #expect(manager.playlists.isEmpty)
    }

    @Test("reconciling relocated tracks leaves a queue alone when nothing was relocated")
    func reconcileWithoutLibrary() {
        let manager = PlaylistManager()
        manager.reconcileRelocatedTracks()
        #expect(manager.currentQueue.isEmpty)

        manager.currentQueue = [stored(1), stored(2)]
        manager.reconcileRelocatedTracks()
        #expect(manager.currentQueue.compactMap(\.trackId) == [1, 2])
    }
}
