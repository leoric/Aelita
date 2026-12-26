import Foundation

/// Play, Shuffle, Play Next and Add to Queue for entity tiles and Library sidebar rows.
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
            return playlistItems(id: playlistEntity.id)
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

    private func playlistItems(id: UUID) -> [ContextMenuItem] {
        guard let playlist = playlistManager.playlists.first(where: { $0.id == id }),
              playlist.type != .stations else { return [] }

        return makeItems(source: .playlist, playlist: playlist) {
            await tracks(forPlaylist: id)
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
        libraryManager.databaseManager.populateAlbumArtworkForTracks(&tracks)

        if filterType.isAlbumBased {
            return tracks.sorted(using: Track.albumSortOrder)
        }
        if filterType.usesMultiArtistParsing {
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
            let ascending = sortManager.getSortAscending(for: playlist.id)
            return tracks.sorted(using: [field.getComparator(ascending: ascending)])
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
        tracks: @escaping @MainActor () async -> [Track]
    ) -> [ContextMenuItem] {
        func run(_ action: @escaping @MainActor ([Track]) -> Void) -> () -> Void {
            { Task { @MainActor in action(await tracks()) } }
        }

        return [
            .button(title: String(localized: "Play"), icon: Icons.playFill, action: run {
                play($0, shuffle: false, source: source, playlist: playlist)
            }),
            .button(title: String(localized: "Shuffle"), icon: Icons.shuffleFill, action: run {
                play($0, shuffle: true, source: source, playlist: playlist)
            }),
            .button(title: String(localized: "Play Next"), icon: "text.line.first.and.arrowtriangle.forward", action: run {
                enqueue($0, playNext: true, source: source)
            }),
            .button(title: String(localized: "Add to Queue"), icon: "text.append", action: run {
                enqueue($0, playNext: false, source: source)
            })
        ]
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

        // Queue operations take one track. Inserting in reverse keeps "play next" in order,
        // but an empty queue has no current track to insert after, so it is filled forwards.
        if playNext && !startsNewQueue {
            for track in tracks.reversed() {
                playlistManager.playNext(track)
            }
        } else {
            for track in tracks {
                playlistManager.addToQueue(track)
            }
        }
    }
}
