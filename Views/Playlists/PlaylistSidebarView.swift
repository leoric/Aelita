import SwiftUI
import UniformTypeIdentifiers

struct PlaylistSidebarView: View {
    @EnvironmentObject var playlistManager: PlaylistManager
    @EnvironmentObject var libraryManager: LibraryManager
    @Binding var selectedPlaylist: Playlist?
    /// Lets tests reach the view once it is on screen and its state is live.
    var didAppear: ((Self) -> Void)?
    @State private var selectedSidebarItem: PlaylistSidebarItem?
    @State private var playlistToDelete: Playlist?
    @State private var showingDeleteConfirmation = false
    @FocusState private var isListFocused: Bool
    @Environment(\.controlActiveState)
    private var controlActiveState
    @AppStorage("internetRadioEnabled")
    private var internetRadioEnabled = true

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            playlistsList
                // Clicking a playlist gives the list the keyboard, so that the delete
                // keys act on the playlist and not on a track list.
                .focusable()
                .focused($isListFocused)
                .focusEffectDisabled()
                .background(DeleteKeyHandler(isFocused: isListFocused) { _ in
                    requestDeletionOfSelectedPlaylist()
                })
                .onDeleteCommand { requestDeletionOfSelectedPlaylist() }

            sidebarButtons
        }
        .alert("Delete Playlist", isPresented: $showingDeleteConfirmation) {
            Button("Cancel", role: .cancel) {
                playlistToDelete = nil
            }
            Button("Delete", role: .destructive) {
                if let playlist = playlistToDelete {
                    playlistManager.deletePlaylist(playlist)
                    if selectedPlaylist?.id == playlist.id {
                        selectedPlaylist = nil
                    }
                    playlistToDelete = nil
                }
            }
        } message: {
            if let playlist = playlistToDelete {
                Text("Are you sure you want to delete \"\(DefaultPlaylists.displayName(for: playlist))\"? This action cannot be undone.")
            }
        }
        .onAppear {
            updateSelectedSidebarItem()
            didAppear?(self)
        }
        .onChange(of: selectedPlaylist) {
            updateSelectedSidebarItem()
        }
        .onReceive(NotificationCenter.default.publisher(for: .selectPlaylist)) { notification in
            if let playlistID = notification.userInfo?["playlistID"] as? UUID,
               let playlist = playlistManager.playlists.first(where: { $0.id == playlistID }) {
                selectedPlaylist = playlist
            }
        }
    }

    // MARK: - Update Selection Helper

    private func updateSelectedSidebarItem() {
        if let playlist = selectedPlaylist {
            selectedSidebarItem = PlaylistSidebarItem(playlist: playlist)
        }
    }

    // MARK: - Delete Playlist

    /// Does nothing for the built-in playlists, which have no Delete in their menu either.
    private func requestDeletionOfSelectedPlaylist() {
        guard let playlist = selectedPlaylist, playlist.isUserEditable else { return }
        confirmDeletion(of: playlist)
    }

    private func confirmDeletion(of playlist: Playlist) {
        playlistToDelete = playlist
        showingDeleteConfirmation = true
    }

    // MARK: - Sidebar Buttons

    /// The create and import/export menus, drawn over the bottom-right corner of the list.
    private var sidebarButtons: some View {
        HStack(spacing: 0) {
            Menu {
                Button("New Playlist") {
                    playlistManager.showCreateRegularPlaylistModal()
                }
                .disabled(!libraryManager.hasLocalMusic)

                Button("New Smart Playlist") {
                    playlistManager.showCreateSmartPlaylistModal()
                }
                .disabled(!libraryManager.hasLocalMusic)

                if internetRadioEnabled {
                    Button("New Station Collection") {
                        playlistManager.showCreateStationCollectionEditor()
                    }
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 14))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
                    .hoverEffect(scale: 1.1)
            }
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .help("Create New Playlist")

            Menu {
                Button("Import Playlists…") {
                    NotificationCenter.default.post(name: .importPlaylists, object: nil)
                }
                
                Button("Export Playlists…") {
                    NotificationCenter.default.post(name: .exportPlaylists, object: nil)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
                    .hoverEffect(scale: 1.1)
            }
            .buttonStyle(.plain)
            .help("Playlist Options")
        }
        .background(Color(NSColor.controlBackgroundColor))
    }

    // MARK: - Playlists List

    private var nonEditableCount: Int {
        allPlaylistItems.prefix { !$0.playlist.isUserEditable }.count
    }

    private var playlistsList: some View {
        SidebarView(
            items: allPlaylistItems,
            selectedItem: $selectedSidebarItem,
            onItemTap: { item in
                // Clicking the playlist that is already open refreshes its track list.
                if selectedPlaylist?.id == item.playlist.id {
                    playlistManager.reloadPlaylistTracks(id: item.playlist.id)
                }
                selectedPlaylist = item.playlist
                isListFocused = true
            },
            contextMenuItems: { item in
                playlistMenuItems(for: item)
            },
            showIcon: true,
            iconColor: .secondary,
            showCount: false,
            isEmphasized: isListFocused && controlActiveState == .key,
            reorderableFromIndex: nonEditableCount,
            // swiftlint:disable:next trailing_closure
            onReorder: { reorderedItems in
                handlePlaylistReorder(reorderedItems)
            }
        )
        .interceptingClicks { item in
            EntityPlaybackMenu(libraryManager: libraryManager, playlistManager: playlistManager)
                .handleClick(playlistID: item.playlist.id)
        }
    }

    private var allPlaylistItems: [PlaylistSidebarItem] {
        playlistManager.playlists
            .filter { libraryManager.hasLocalMusic || $0.type == .stations }
            .map { PlaylistSidebarItem(playlist: $0) }
    }

    // MARK: - Reorder Playlists

    private func handlePlaylistReorder(_ reorderedItems: [PlaylistSidebarItem]) {
        if libraryManager.hasLocalMusic {
            playlistManager.reorderPlaylists(reorderedItems.map(\.playlist))
            return
        }

        let visible = reorderedItems.map(\.playlist)
        var iterator = visible.makeIterator()
        let reorderedPlaylists = playlistManager.playlists.map { playlist in
            playlist.type == .stations ? (iterator.next() ?? playlist) : playlist
        }
        playlistManager.reorderPlaylists(reorderedPlaylists)
    }

    // MARK: - Menu Items

    /// A playlist's actions, shown in its right-click context menu. Shared with the Home
    /// sidebar via `PlaylistMenuBuilder`.
    func playlistMenuItems(for item: PlaylistSidebarItem) -> [ContextMenuItem] {
        PlaylistMenuBuilder.items(
            for: item.playlist,
            libraryManager: libraryManager,
            playlistManager: playlistManager
        ) {
            confirmDeletion(of: item.playlist)
        }
    }
}

// MARK: - Preview

#Preview("Playlist Sidebar") {
    @Previewable @State var selectedPlaylist: Playlist?

    let previewManager = {
        let manager = PlaylistManager()

        // Create sample playlists using the new criteria-based approach
        let smartPlaylists = [
            Playlist(
                name: DefaultPlaylists.favorites,
                criteria: SmartPlaylistCriteria(
                    rules: [
                        SmartPlaylistCriteria.Rule(
                            field: "isFavorite",
                            condition: .equals,
                            value: "true"
                        )
                    ],
                    sortBy: "title",
                    sortAscending: true
                ),
                isUserEditable: false
            ),
            Playlist(
                name: DefaultPlaylists.mostPlayed,
                criteria: SmartPlaylistCriteria(
                    rules: [
                        SmartPlaylistCriteria.Rule(
                            field: "playCount",
                            condition: .greaterThanOrEqual,
                            value: "5"
                        )
                    ],
                    limit: 25,
                    sortBy: "playCount",
                    sortAscending: false
                ),
                isUserEditable: false
            ),
            Playlist(
                name: DefaultPlaylists.recentlyPlayed,
                criteria: SmartPlaylistCriteria(
                    rules: [
                        SmartPlaylistCriteria.Rule(
                            field: "lastPlayedDate",
                            condition: .greaterThan,
                            value: "7days"
                        )
                    ],
                    limit: 25,
                    sortBy: "lastPlayedDate",
                    sortAscending: false
                ),
                isUserEditable: false
            )
        ]

        // Create sample tracks for regular playlists
        var sampleTrack1 = Track(url: URL(fileURLWithPath: "/sample1.mp3"))
        sampleTrack1.title = "Sample Song 1"
        sampleTrack1.artist = "Artist 1"

        var sampleTrack2 = Track(url: URL(fileURLWithPath: "/sample2.mp3"))
        sampleTrack2.title = "Sample Song 2"
        sampleTrack2.artist = "Artist 2"

        let regularPlaylists = [
            Playlist(name: "My Favorites", tracks: [sampleTrack1, sampleTrack2]),
            Playlist(name: "Workout Mix", tracks: [sampleTrack1]),
            Playlist(name: "Relaxing Music", tracks: [])
        ]

        manager.playlists = smartPlaylists + regularPlaylists
        return manager
    }()

    PlaylistSidebarView(selectedPlaylist: $selectedPlaylist)
        .environmentObject(previewManager)
        .frame(width: 250, height: 500)
}

#Preview("Empty Sidebar") {
    @Previewable @State var selectedPlaylist: Playlist?

    let emptyManager = PlaylistManager()

    return PlaylistSidebarView(selectedPlaylist: $selectedPlaylist)
        .environmentObject(emptyManager)
        .frame(width: 250, height: 500)
}
