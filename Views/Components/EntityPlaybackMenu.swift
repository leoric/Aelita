import AppKit

/// Play, Shuffle, Play Next and Add to Queue for entity tiles, Library sidebar rows and playlists.
///
/// Tracks load only when an action runs, with the same queries and ordering as the
/// view that selecting the tile or row shows.
@MainActor
struct EntityPlaybackMenu {
    let libraryManager: LibraryManager
    let playlistManager: PlaylistManager

    /// `artistRole` says which role an `ArtistEntity` tile stands for.
    func items(for entity: any Entity, artistRole: LibraryFilterType = .artists) -> [ContextMenuItem] {
        if let playlistEntity = entity as? PlaylistEntity {
            return items(forPlaylist: playlistEntity.id)
        }

        let source: PlaylistManager.QueueSource = entity is FolderEntity ? .folder : .library
        return makeItems(source: source, playlist: nil) {
            tracks(for: entity, artistRole: artistRole)
        }
    }

    /// Items for a Library sidebar row.
    func items(filterType: LibraryFilterType, filterValue: String, albumId: Int64?) -> [ContextMenuItem] {
        makeItems(source: .library, playlist: nil) {
            libraryTracks(filterType: filterType, value: filterValue, albumId: albumId)
        }
    }

    /// Items for a playlist. Station collections have no tracks, so they get none.
    func items(forPlaylist id: UUID, includesShuffle: Bool = true) -> [ContextMenuItem] {
        guard let playlist = playlistManager.playlists.first(where: { $0.id == id }),
              playlist.type != .stations else { return [] }

        return makeItems(source: .playlist, playlist: playlist, includesShuffle: includesShuffle) {
            await tracks(forPlaylist: id)
        }
    }

    // MARK: - Double-click

    // Call these from a click handler. Nothing happens unless the queue is empty and a
    // second click follows, so a double-click on a filled queue behaves as before.

    func queueOnDoubleClick(_ entity: any Entity, artistRole: LibraryFilterType = .artists) {
        if let playlist = entity as? PlaylistEntity {
            queueOnDoubleClick(playlistID: playlist.id)
            return
        }
        fillOnDoubleClick(source: entity is FolderEntity ? .folder : .library) {
            tracks(for: entity, artistRole: artistRole)
        }
    }

    func queueOnDoubleClick(playlistID id: UUID) {
        guard let playlist = playlistManager.playlists.first(where: { $0.id == id }),
              playlist.type != .stations else { return }

        fillOnDoubleClick(source: .playlist, playlist: playlist) {
            await tracks(forPlaylist: id)
        }
    }

    /// An empty `filterValue` is the "All" row, which lists every search result.
    func queueOnDoubleClick(filterType: LibraryFilterType, filterValue: String, albumId: Int64?) {
        fillOnDoubleClick(source: .library) {
            if filterValue.isEmpty {
                return libraryManager.searchResults.sorted(using: TrackSortPreferences.loadGlobal())
            }
            return libraryTracks(filterType: filterType, value: filterValue, albumId: albumId)
        }
    }

    func queueOnDoubleClick(_ item: HomeSidebarItem) {
        switch item.source {
        case .fixed(.tracks):
            fillOnDoubleClick(source: .library) {
                if libraryManager.tracks.isEmpty {
                    await libraryManager.loadAllTracks()
                }
                return libraryManager.tracks.sorted(using: TrackSortPreferences.loadGlobal())
            }
        case .fixed:
            break
        case .explore(let info):
            queueOnDoubleClick(FolderEntity(explore: info))
        case .pinned(let pinnedItem):
            if let playlistID = pinnedItem.playlistId {
                queueOnDoubleClick(playlistID: playlistID)
            } else if pinnedItem.itemType != .category {
                fillOnDoubleClick(source: pinnedItem.itemType == .folder ? .folder : .library) {
                    pinnedTracks(pinnedItem)
                }
            }
        }
    }

    func queueOnDoubleClick(_ node: FolderNode) {
        fillOnDoubleClick(source: .folder) {
            var tracks = await node.getImmediateTracks(using: libraryManager)
            // A folder holding only sub-folders still contains their tracks.
            if tracks.isEmpty {
                tracks = libraryManager.databaseManager.getTracksBelowFolderPath(node.url.path)
            }
            return tracks.sorted(using: TrackSortPreferences.loadGlobal())
        }
    }

    private func fillOnDoubleClick(
        source: PlaylistManager.QueueSource,
        playlist: Playlist? = nil,
        tracks: @escaping @MainActor () async -> [Track]
    ) {
        guard playlistManager.currentQueue.isEmpty else { return }

        DoubleClickMonitor.shared.arm {
            Task { @MainActor in
                var loaded = await tracks()
                // Something else may have filled the queue while the tracks loaded.
                guard playlistManager.currentQueue.isEmpty, !loaded.isEmpty else { return }

                // As when playing a track: the first one leads, the rest follow at random.
                if playlistManager.isShuffleEnabled {
                    loaded = [loaded[0]] + loaded.dropFirst().shuffled()
                }
                playlistManager.currentPlaylist = playlist
                enqueue(loaded, playNext: false, source: source)
            }
        }
    }

    // MARK: - Tracks

    private func tracks(for entity: any Entity, artistRole: LibraryFilterType) -> [Track] {
        let database = libraryManager.databaseManager

        if let album = entity as? AlbumEntity {
            return database.getTracksForAlbumEntity(album).sorted(using: Track.albumSortOrder)
        }
        if entity is ArtistEntity {
            return orderedPersonTracks(personTracks(name: entity.name, role: artistRole))
        }
        if let category = entity as? CategoryEntity {
            return database.getTracksByFilterType(category.filterType, value: category.name)
                .sorted(using: TrackSortPreferences.loadGlobal())
        }
        if let folder = entity as? FolderEntity {
            let tracks = folder.includesSubfolders
                ? database.getTracksBelowFolderPath(folder.path)
                : database.getImmediateTracksForFolderPath(folder.path)
            return tracks.sorted(using: TrackSortPreferences.loadGlobal())
        }
        return []
    }

    /// Mirrors `LibraryView`, which lists search results while a global search is active.
    private func libraryTracks(filterType: LibraryFilterType, value: String, albumId: Int64?) -> [Track] {
        if !libraryManager.globalSearchText.isEmpty {
            return libraryManager.searchResults
                .filter { filterType.trackMatches($0, filterValue: value) }
                .sorted(using: TrackSortPreferences.loadGlobal())
        }

        var tracks = libraryManager.getTracksBy(filterType: filterType, value: value, albumId: albumId)
        libraryManager.databaseManager.populateArtworkReferences(&tracks)

        if filterType.isAlbumBased {
            return tracks.sorted(using: Track.albumSortOrder)
        }
        if filterType.usesMultiArtistParsing {
            return orderedPersonTracks(tracks)
        }
        return tracks.sorted(using: TrackSortPreferences.loadGlobal())
    }

    private func pinnedTracks(_ item: PinnedItem) -> [Track] {
        let tracks = libraryManager.databaseManager.getTracksForPinnedItem(item)

        if item.filterType?.isAlbumBased == true {
            return tracks.sorted(using: Track.albumSortOrder)
        }
        if item.filterType?.usesMultiArtistParsing == true {
            return orderedPersonTracks(tracks)
        }
        return tracks.sorted(using: TrackSortPreferences.loadGlobal())
    }

    private func personTracks(name: String, role: LibraryFilterType) -> [Track] {
        let database = libraryManager.databaseManager

        if role != .artists {
            let item = PinnedItem(filterType: role, filterValue: name, displayName: name)
            return database.getTracksForPinnedItem(item)
        }
        // The Unknown Artist placeholder has no artist row to look up.
        if name == role.unknownPlaceholder {
            return libraryManager.getTracksBy(filterType: role, value: name)
        }
        return database.getTracksForArtistEntity(name)
    }

    private func orderedPersonTracks(_ tracks: [Track]) -> [Track] {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "groupArtistTracksByAlbum") as? Bool ?? true else {
            return tracks.sorted(using: Track.artistSortOrder)
        }

        let sortField = defaults.string(forKey: "artistAlbumGroupSortField")
            .flatMap(ArtistAlbumGroupSortField.init(rawValue:))
        let groups = ArtistTrackGrouper.groups(
            from: tracks,
            usesDefaultOrdering: true,
            fallbackSortOrder: TrackSortPreferences.loadGlobal(),
            albumSortField: sortField ?? .albumName,
            albumsAscending: defaults.object(forKey: "artistAlbumGroupsAscending") as? Bool ?? true,
            discsAscending: true
        )
        return ArtistTrackGrouper.sections(from: groups).flatMap(\.tracks)
    }

    private func tracks(forPlaylist id: UUID) async -> [Track] {
        guard var playlist = playlistManager.playlists.first(where: { $0.id == id }) else { return [] }

        if playlist.type == .smart && playlist.tracks.isEmpty {
            await playlistManager.loadSmartPlaylistTracks(playlist)
            playlist = playlistManager.playlists.first(where: { $0.id == id }) ?? playlist
        }
        return orderedPlaylistTracks(playlistManager.getPlaylistTracks(playlist), in: playlist)
    }

    /// Mirrors `PlaylistDetailView`'s choice of sort order.
    private func orderedPlaylistTracks(_ tracks: [Track], in playlist: Playlist) -> [Track] {
        let sortManager = PlaylistSortManager.shared

        if sortManager.hasSortPreference(for: playlist.id) {
            let field = sortManager.getSortField(for: playlist.id)
            guard field != .custom else { return tracks }
            return tracks.sorted(using: sortManager.getSortOrder(for: playlist.id))
        }

        if let criteria = playlist.smartCriteria, let sortBy = criteria.sortBy {
            // A criteria sort with no table column keeps the database's order.
            guard let field = TrackSortField(rawValue: sortBy) else { return tracks }
            return tracks.sorted(using: [field.getComparator(ascending: criteria.sortAscending)])
        }

        return tracks.sorted(using: [TrackSortField.dateAdded.getComparator(ascending: true)])
    }

    // MARK: - Actions

    private func makeItems(
        source: PlaylistManager.QueueSource,
        playlist: Playlist?,
        includesShuffle: Bool = true,
        tracks: @escaping @MainActor () async -> [Track]
    ) -> [ContextMenuItem] {
        func run(_ action: @escaping @MainActor ([Track]) -> Void) -> () -> Void {
            { Task { @MainActor in action(await tracks()) } }
        }

        var items: [ContextMenuItem] = [
            .button(title: String(localized: "Play"), icon: Icons.playFill, action: run {
                play($0, shuffle: false, source: source, playlist: playlist)
            }),
            .button(title: String(localized: "Play Next"), icon: "text.line.first.and.arrowtriangle.forward", action: run {
                enqueue($0, playNext: true, source: source)
            }),
            .button(title: String(localized: "Add to Queue"), icon: "text.append", action: run {
                enqueue($0, playNext: false, source: source)
            })
        ]
        if includesShuffle {
            items.insert(.button(title: String(localized: "Shuffle"), icon: Icons.shuffleFill, action: run {
                play($0, shuffle: true, source: source, playlist: playlist)
            }), at: 1)
        }
        return items
    }

    private func play(_ tracks: [Track], shuffle: Bool, source: PlaylistManager.QueueSource, playlist: Playlist?) {
        let orderedTracks = shuffle ? tracks.shuffled() : tracks
        guard let firstTrack = orderedTracks.first else { return }

        playlistManager.isShuffleEnabled = shuffle
        playlistManager.playTrack(firstTrack, fromTracks: orderedTracks)
        playlistManager.currentPlaylist = playlist
        playlistManager.currentQueueSource = source
    }

    private func enqueue(_ tracks: [Track], playNext: Bool, source: PlaylistManager.QueueSource) {
        guard !tracks.isEmpty else { return }
        let startsNewQueue = playlistManager.currentQueue.isEmpty
        if startsNewQueue {
            playlistManager.currentQueueSource = source
        }

        if playNext {
            playlistManager.playNext(tracks)
        } else {
            playlistManager.addToQueue(tracks)
        }
    }
}

// MARK: - Double-click Detection

/// Runs an action if the click being handled turns into a double-click.
///
/// A view's own double-tap gesture is not enough: the first click often replaces that view
/// (a tile opens its detail page), so the second click lands on something else.
@MainActor
final class DoubleClickMonitor {
    static let shared = DoubleClickMonitor()

    private var monitor: Any?
    private var pending: (window: NSWindow, location: NSPoint, action: () -> Void)?

    /// Does nothing when the current event is not a single click, e.g. keyboard activation.
    func arm(_ action: @escaping () -> Void) {
        guard let event = NSApp?.currentEvent,
              event.type == .leftMouseDown || event.type == .leftMouseUp,
              event.clickCount == 1,
              let window = event.window else { return }

        pending = (window, event.locationInWindow, action)
        installMonitor()
    }

    private func installMonitor() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handle(event) ?? event
            }
        }
    }

    /// Swallows the second click, so it does not also hit whatever the first one opened.
    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let click = pending else { return event }
        pending = nil

        let distance = hypot(
            event.locationInWindow.x - click.location.x,
            event.locationInWindow.y - click.location.y
        )
        guard event.clickCount == 2, event.window === click.window, distance <= 5 else { return event }

        click.action()
        return nil
    }
}
