import SwiftUI

enum TrackContextMenu {
    static func createMenuItems(
        for track: Track,
        playlistManager: PlaylistManager,
        currentContext: MenuContext
    ) -> [ContextMenuItem] {
        var items: [ContextMenuItem] = []
        
        // Add playback items
        items.append(contentsOf: createPlaybackItems(
            for: track,
            playlistManager: playlistManager,
            currentContext: currentContext
        ))

        items.append(.divider)

        // Add info item
        items.append(createShowInfoItem(for: track))
        
        items.append(createRevealInFinderItem(for: track))
        items.append(createExportItem(for: [track], playlistManager: playlistManager))
        items.append(createDeleteItem(for: [track]))
        
        items.append(.divider)
        
        // Add "Go to" submenu
        items.append(createGoToMenu(for: track))
        
        items.append(.divider)
        
        // Add playlist items
        items.append(contentsOf: createPlaylistItems(
            for: track,
            playlistManager: playlistManager
        ))
        
        // Add context-specific items
        items.append(contentsOf: createContextSpecificItems(
            for: track,
            playlistManager: playlistManager,
            currentContext: currentContext
        ))
        
        return items
    }
    
    static func createMenuItems(
        for tracks: [Track],
        playlistManager: PlaylistManager,
        currentContext: MenuContext
    ) -> [ContextMenuItem] {
        if tracks.count == 1, let track = tracks.first {
            return createMenuItems(
                for: track,
                playlistManager: playlistManager,
                currentContext: currentContext
            )
        }
        
        var items: [ContextMenuItem] = []
        
        items.append(contentsOf: createBulkPlaybackItems(
            for: tracks,
            playlistManager: playlistManager
        ))
        
        items.append(.divider)
        
        items.append(createShowInfoItem(for: tracks))
        items.append(createExportItem(for: tracks, playlistManager: playlistManager))
        items.append(createDeleteItem(for: tracks))
        
        items.append(.divider)
        
        items.append(contentsOf: createBulkPlaylistItems(
            for: tracks,
            playlistManager: playlistManager,
            currentContext: currentContext
        ))
        
        return items
    }
    
    static func createPlayerViewMenuItems(
        for track: Track,
        playlistManager: PlaylistManager
    ) -> [ContextMenuItem] {
        var items: [ContextMenuItem] = []
        
        // Add info item
        items.append(createShowInfoItem(for: track))
        
        items.append(createRevealInFinderItem(for: track))
        items.append(createDeleteItem(for: [track]))
        
        items.append(.divider)
        
        // Add "Go to" submenu
        items.append(createGoToMenu(for: track))
        
        items.append(.divider)
        
        // Add playlist items
        items.append(contentsOf: createPlaylistItems(
            for: track,
            playlistManager: playlistManager
        ))
        
        return items
    }
    
    // MARK: - Helper Methods
    
    private static func createPlaybackItems(
        for track: Track,
        playlistManager: PlaylistManager,
        currentContext: MenuContext
    ) -> [ContextMenuItem] {
        var items: [ContextMenuItem] = []
        
        // Play
        items.append(.button(title: String(localized: "Play"), icon: Icons.playFill) {
            switch currentContext {
            case .library:
                playlistManager.playTrack(track, fromTracks: [track])
            case .folder:
                playlistManager.playTrackFromFolder(track, folderTracks: [track])
            case .playlist(let playlist):
                if let index = playlist.tracks.firstIndex(of: track) {
                    playlistManager.playTrackFromPlaylist(playlist, at: index)
                }
            }
        })
        
        // Play Next
        items.append(.button(title: String(localized: "Play Next"), icon: "text.line.first.and.arrowtriangle.forward") {
            playlistManager.playNext(track)
        })
        
        // Add to Queue
        items.append(.button(title: String(localized: "Add to Queue"), icon: "text.append") {
            playlistManager.addToQueue(track)
        })
        
        return items
    }
    
    private static func createBulkPlaybackItems(
        for tracks: [Track],
        playlistManager: PlaylistManager
    ) -> [ContextMenuItem] {
        var items: [ContextMenuItem] = []
        
        // Play
        items.append(.button(title: String(localized: "Play"), icon: Icons.playFill) {
            if let firstTrack = tracks.first {
                playlistManager.playTrack(firstTrack, fromTracks: tracks)
            }
        })
        
        // Play Next
        items.append(.button(title: String(localized: "Play Next"), icon: "text.line.first.and.arrowtriangle.forward") {
            playlistManager.playNext(tracks)
        })
        
        // Add to Queue
        items.append(.button(title: String(localized: "Add to Queue"), icon: "text.append") {
            playlistManager.addToQueue(tracks)
        })
        
        return items
    }
    
    private static func createShowInfoItem(for tracks: [Track]) -> ContextMenuItem {
        .button(title: String(localized: "Show Info"), icon: Icons.infoCircle) {
            NotificationCenter.default.post(
                name: NSNotification.Name("ShowTrackInfo"),
                object: nil,
                userInfo: ["tracks": tracks]
            )
        }
    }
    
    private static func createShowInfoItem(for track: Track) -> ContextMenuItem {
        .button(title: String(localized: "Show Info"), icon: Icons.infoCircle) {
            NotificationCenter.default.post(
                name: NSNotification.Name("ShowTrackInfo"),
                object: nil,
                userInfo: ["track": track]
            )
        }
    }
    
    private static func createRevealInFinderItem(for track: Track) -> ContextMenuItem {
        .button(title: String(localized: "Reveal in Finder"), icon: "finder") {
            NSWorkspace.shared.selectFile(track.playbackURL.path, inFileViewerRootedAtPath: "")
        }
    }
    
    static func createExportItem(
        for tracks: [Track],
        playlistManager: PlaylistManager
    ) -> ContextMenuItem {
        let title = tracks.count == 1 ? String(localized: "Export Track…") : String(localized: "Export Tracks…")
        guard tracks.contains(where: PlaylistManager.canExport) else {
            return .unavailable(title: title, icon: "square.and.arrow.up")
        }
        return .button(title: title, icon: "square.and.arrow.up") {
            playlistManager.showExportTracksPanel(for: tracks)
        }
    }
    
    private static func createDeleteItem(for tracks: [Track]) -> ContextMenuItem {
        .button(title: String(localized: "Delete…"), icon: "trash", role: .destructive) {
            Task { @MainActor in TrackDeletion.request(tracks) }
        }
    }
    
    private static func createGoToMenu(for track: Track) -> ContextMenuItem {
        var goToItems: [ContextMenuItem] = []
        
        // "Albums" covers singles and EPs too; the library routes to the right category.
        for filterType in LibraryFilterType.allCases where filterType != .singlesAndEPs {
            if filterType.usesMultiArtistParsing {
                goToItems.append(contentsOf: createMultiValueFilterItems(
                    for: track,
                    filterType: filterType
                ))
            } else {
                goToItems.append(createSingleValueFilterItem(
                    for: track,
                    filterType: filterType
                ))
            }
        }
        
        return .menu(title: String(localized: "Go to"), items: goToItems)
    }
    
    private static func createMultiValueFilterItems(
        for track: Track,
        filterType: LibraryFilterType
    ) -> [ContextMenuItem] {
        let value = filterType.getValue(from: track)
        let parsedValues = ArtistParser.parse(
            value,
            unknownPlaceholder: filterType.unknownPlaceholder,
            role: filterType.artistRole
        )
        
        if parsedValues.count > 1 {
            var subItems: [ContextMenuItem] = []
            for parsedValue in parsedValues {
                subItems.append(.button(title: parsedValue) {
                    postGoToNotification(filterType: filterType, filterValue: parsedValue)
                })
            }
            return [
                .menu(title: filterType.pluralDisplayName, items: subItems)
            ]
        } else {
            let displayValue = parsedValues.first ?? filterType.unknownPlaceholder
            return [
                // swiftlint:disable:next localized_context_menu_title - dynamic filter category and value
                .button(title: "\(filterType.pluralDisplayName): \(filterType.localizedDisplay(displayValue))") {
                    postGoToNotification(filterType: filterType, filterValue: displayValue)
                }
            ]
        }
    }
    
    private static func createSingleValueFilterItem(
        for track: Track,
        filterType: LibraryFilterType
    ) -> ContextMenuItem {
        let value = filterType.getValue(from: track)
        let genres = filterType == .genres ? CategorySQL.splitGenres(value) : []
        if genres.count > 1 {
            return .menu(title: filterType.pluralDisplayName, items: genres.map { genre in
                .button(title: genre) {
                    postGoToNotification(filterType: filterType, filterValue: genre)
                }
            })
        }
        let displayValue = value.isEmpty ? filterType.unknownPlaceholder : value

        // swiftlint:disable:next localized_context_menu_title - dynamic filter category and value
        return .button(title: "\(filterType.pluralDisplayName): \(filterType.localizedDisplay(displayValue))") {
            postGoToNotification(
                filterType: filterType,
                filterValue: displayValue,
                albumId: filterType == .albums ? track.albumId : nil
            )
        }
    }
    
    private static func postGoToNotification(
        filterType: LibraryFilterType,
        filterValue: String,
        albumId: Int64? = nil
    ) {
        var userInfo: [String: Any] = [
            "filterType": filterType,
            "filterValue": filterValue
        ]
        userInfo["albumId"] = albumId

        NotificationCenter.default.post(
            name: .goToLibraryFilter,
            object: nil,
            userInfo: userInfo
        )
    }
    
    private static func createPlaylistItems(
        for track: Track,
        playlistManager: PlaylistManager
    ) -> [ContextMenuItem] {
        // Playlists only hold library tracks.
        guard track.trackId != nil else { return [] }

        var items: [ContextMenuItem] = []
        
        // Cache playlists to avoid repeated access
        let playlists = playlistManager.playlists.filter { $0.type == .regular }
        
        // Create playlist items more efficiently
        var playlistItems: [ContextMenuItem] = []
        
        // Create new playlist item
        playlistItems.append(.button(title: String(localized: "New Playlist…")) {
            playlistManager.showCreatePlaylistModal(with: [track])
        })
        
        // Add to existing playlists - optimize the containment check
        if !playlists.isEmpty {
            playlistItems.append(.divider)
            
            // Pre-compute track ID for efficiency
            let trackId = track.trackId
            
            for playlist in playlists {
                // More efficient containment check
                let isInPlaylist = trackId != nil && playlist.tracks.contains { $0.trackId == trackId }
                let playlistName = DefaultPlaylists.displayName(for: playlist)
                let title = isInPlaylist ? "✓ \(playlistName)" : playlistName
                
                playlistItems.append(.button(title: title) {
                    playlistManager.updateTrackInPlaylist(
                        track: track,
                        playlist: playlist,
                        add: !isInPlaylist
                    )
                })
            }
        }
        
        items.append(.menu(title: String(localized: "Add to Playlist"), icon: "text.badge.plus", items: playlistItems))
        
        items.append(
            .button(
                title: track.isFavorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites"),
                icon: track.isFavorite ? Icons.heartFill : Icons.heart
            ) { playlistManager.toggleFavorite(for: track) }
        )
        
        return items
    }
    
    private static func createBulkPlaylistItems(
        for tracks: [Track],
        playlistManager: PlaylistManager,
        currentContext: MenuContext
    ) -> [ContextMenuItem] {
        var items: [ContextMenuItem] = []
        
        let playlists = playlistManager.playlists.filter { $0.type == .regular }
        var playlistItems: [ContextMenuItem] = []
        
        playlistItems.append(.button(title: String(localized: "New Playlist…")) {
            playlistManager.showCreatePlaylistModal(with: tracks)
        })
        
        if !playlists.isEmpty {
            playlistItems.append(.divider)
            
            for playlist in playlists {
                playlistItems.append(.button(title: DefaultPlaylists.displayName(for: playlist)) {
                    Task {
                        await playlistManager.addTracksToPlaylist(tracks: tracks, playlistID: playlist.id)
                    }
                })
            }
        }
        
        items.append(.menu(title: String(localized: "Add to Playlist"), icon: "text.badge.plus", items: playlistItems))
        
        let allFavorited = tracks.allSatisfy { $0.isFavorite }
        let title = allFavorited ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites")
        items.append(.button(title: title, icon: allFavorited ? Icons.heartFill : Icons.heart) {
            playlistManager.toggleFavorite(for: tracks, setTo: !allFavorited)
        })
        
        if case .playlist(let playlist) = currentContext, playlist.type == .regular {
            items.append(.divider)
            items.append(.button(title: String(localized: "Remove from Playlist"), role: .destructive) {
                Task {
                    await playlistManager.removeTracksFromPlaylist(tracks: tracks, playlistID: playlist.id)
                }
            })
        }
        
        return items
    }

    private static func createContextSpecificItems(
        for track: Track,
        playlistManager: PlaylistManager,
        currentContext: MenuContext
    ) -> [ContextMenuItem] {
        var items: [ContextMenuItem] = []
        
        switch currentContext {
        case .playlist(let playlist):
            if playlist.type == .regular {
                items.append(.divider)
                items.append(.button(title: String(localized: "Remove from Playlist"), role: .destructive) {
                    playlistManager.removeTrackFromPlaylist(
                        track: track,
                        playlistID: playlist.id
                    )
                })
            }
            
        case .library, .folder:
            break
        }
        
        return items
    }
    
    enum MenuContext {
        case library
        case folder(Folder)
        case playlist(Playlist)
    }
}

struct ContextMenuItemView: View {
    let item: ContextMenuItem
    
    var body: some View {
        switch item {
        case let .button(_, _, role, action):
            Button(role: role, action: action) {
                HStack {
                    if let icon = item.icon {
                        Image(systemName: icon)
                            .frame(width: 16)
                    }
                    Text(item.title)
                    Spacer()
                }
            }
            .buttonStyle(.plain)
            
        case .menu(_, _, let items):
            Menu {
                ForEach(items, id: \.id) { subItem in
                    ContextMenuItemView(item: subItem)
                }
            } label: {
                HStack {
                    if let icon = item.icon {
                        Image(systemName: icon)
                            .frame(width: 16)
                    }
                    Text(item.title)
                    Spacer()
                }
            }
            
        case .unavailable:
            Button(action: {}, label: {
                HStack {
                    if let icon = item.icon {
                        Image(systemName: icon)
                            .frame(width: 16)
                    }
                    Text(item.title)
                    Spacer()
                }
            })
            .buttonStyle(.plain)
            .disabled(true)

        case .divider:
            Divider()
        }
    }
}
