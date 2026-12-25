import AppKit
import SwiftUI
import Testing
@testable import Aelita

extension SharedState {
    /// Smoke tests: each view is built, laid out and appears with real data. They catch
    /// crashes such as a missing environment object or a bad index, not wrong pixels.
    @MainActor
    @Suite
    struct ViewRenderingTests {

        @Test
        func trackTableShowsOneRowPerTrack() async throws {
            let fx = try await ViewFixture()
            fx.selectFirstTrack()
            let view = TrackView(
                tracks: fx.tracks,
                playlistID: nil,
                entityID: nil,
                sortOrder: .constant([KeyPathComparator(\Track.title)]),
                onPlayTrack: { _ in },
                contextMenuItems: { _, _ in [] }
            )
            try await fx.render(view) { root in
                let table = try #require(root.firstDescendant(of: NSTableView.self))
                #expect(table.numberOfRows == fx.tracks.count)
            }
        }

        @Test
        func trackListsAndOptions() async throws {
            let fx = try await ViewFixture()
            let order = Binding.constant([KeyPathComparator(\Track.title)])
            try await fx.render(TrackListView(
                tracks: fx.tracks,
                selectedTrackID: .constant(nil),
                playlistID: nil,
                entityID: nil,
                sortOrder: order,
                onPlayTrack: { _, _ in },
                onKeyboardSelection: { _ in },
                onToggleFavorite: { _, _ in },
                contextMenuItems: { _, _ in [] }
            ))
            try await fx.render(TrackTableOptionsDropdown(sortOrder: order, tableRowSize: .constant(.compact)))
            try await fx.render(TrackListSkeleton())

            var station = RadioStation(name: "Station", streamURL: "https://example.invalid/stream")
            station.id = 1
            try await fx.render(StationTableView(
                stations: [station],
                contextMenuItems: { _ in [] },
                onDeleteCommand: { _ in }
            ))
        }

        @Test
        func mainWindow() async throws {
            let fx = try await ViewFixture()
            fx.selectFirstTrack()
            try await fx.render(ContentView(), width: 1400, height: 900)
        }

        @Test
        func playerAndSidePanels() async throws {
            let fx = try await ViewFixture()
            // Once empty, once with a current track and a queue.
            for hasTrack in [false, true] {
                if hasTrack { fx.selectFirstTrack() }
                try await fx.render(PlayerView(rightSidebarContent: .constant(.none)), height: 120)
                try await fx.render(PlayerProgressBar(accent: .blue), height: 60)
                try await fx.render(NowPlayingControlsView(tint: .blue, accent: .blue, transport: .white))
                try await fx.render(PlayQueueView(showingQueue: .constant(true)), width: 360)
                try await fx.render(TrackLyricsView(onClose: {}), width: 360)
                try await fx.render(MiniPlayerView(), width: 360, height: 360)
                try await fx.render(ImmersiveView(
                    isPresented: .constant(true),
                    artwork: nil,
                    gradient: [.blue, .black],
                    trackID: fx.playbackManager.currentTrack?.id,
                    isDarkMode: true
                ))
            }
        }

        @Test
        func trackDetailAndTagEditor() async throws {
            let fx = try await ViewFixture()
            let one = Array(fx.tracks.prefix(1))
            try await fx.render(TrackDetailView(tracks: one, onClose: {}), width: 360, height: 1200)
            try await fx.render(TrackDetailView(tracks: fx.tracks, onClose: {}), width: 360, height: 1200)
            try await fx.render(TrackTagEditor(tracks: one, fullTracks: [], onApplied: {}), width: 360)
        }

        @Test
        func homeAndEntities() async throws {
            let fx = try await ViewFixture()
            let artists = fx.libraryManager.cachedArtistEntities
            let albums = fx.libraryManager.albumEntities

            try await fx.render(HomeView(selectedSidebarItem: .constant(HomeSidebarItem(type: .discover))))
            try await fx.render(HomeSidebarView(selectedItem: .constant(nil)), width: 260)
            try await fx.render(DiscoverView(
                libraryManager: fx.libraryManager,
                playlistManager: fx.playlistManager,
                isVisible: true,
                onSelectDetail: { _ in }
            ))
            try await fx.render(EntityTypeView(filterType: .artists) { _, _ in })
            try await fx.render(EntityTypeView(filterType: .albums) { _, _ in })
            try await fx.render(EntityGridView(
                entities: albums,
                onSelectEntity: { _ in },
                contextMenuItems: { _ in [] }
            ))
            try await fx.render(EntityListRow(entities: artists, onSelectEntity: { _ in }))
            try await fx.render(EntityListHeader(title: "Artists"), height: 60)
            let album = try #require(albums.first)
            try await fx.render(EntityDetailView(entity: album, onBack: {}))
        }

        @Test
        func libraryAndFolders() async throws {
            let fx = try await ViewFixture()
            try await fx.render(LibraryView(
                selectedFilterType: .constant(.artists),
                selectedFilterItem: .constant(nil),
                pendingSelection: .constant(nil),
                cachedFilteredTracks: .constant(fx.tracks),
                filteredItems: .constant([]),
                selectedSidebarItem: .constant(nil)
            ))
            try await fx.render(LibrarySidebarView(
                selectedFilterType: .constant(.albums),
                selectedFilterItem: .constant(nil),
                pendingSelection: .constant(nil),
                filteredItems: .constant([]),
                selectedSidebarItem: .constant(nil)
            ), width: 260)
            try await fx.render(LibraryTypeSidebarView(selectedFilterType: .constant(.genres)), width: 260)
            try await fx.render(FoldersView(selectedFolderNode: .constant(nil)))
            try await fx.render(FoldersSidebarView(selectedNode: .constant(nil)), width: 260)
            try await fx.render(MergeEntitySheet(request: MergeRequest(kind: .artist, name: "Artist A")))
            try await fx.render(AutoMergeAlbumsSheet(request: AutoAlbumMergeRequest(groups: [])))
        }

        @Test
        func playlists() async throws {
            let fx = try await ViewFixture()
            let playlist = fx.playlistManager.createRegularPlaylist(name: "Mix", tracks: fx.tracks)

            try await fx.render(PlaylistsView(selectedPlaylist: .constant(playlist)))
            try await fx.render(PlaylistSidebarView(selectedPlaylist: .constant(playlist)), width: 260)
            try await fx.render(PlaylistDetailView(playlist: playlist, onBack: {}))
            try await fx.render(RegularPlaylistEditorSheet(isPresented: .constant(true), editingPlaylist: nil))
            try await fx.render(RegularPlaylistEditorSheet(isPresented: .constant(true), editingPlaylist: playlist))
            try await fx.render(SmartPlaylistEditorSheet(isPresented: .constant(true), editingPlaylist: nil))
            try await fx.render(ExportPlaylistsSheet(isPresented: .constant(true)))
            try await fx.render(PlaylistArtworkSheet(
                playlist: playlist,
                defaultArtworkData: nil,
                isPresented: .constant(true),
                onSaved: { _ in }
            ))
        }

        @Test
        func radio() async throws {
            let fx = try await ViewFixture()
            let collection = Playlist(stationCollectionNamed: "Collection")
            var station = RadioStation(name: "Station", streamURL: "https://example.invalid/stream")
            station.id = 1

            try await fx.render(InternetRadioView())
            try await fx.render(StationCollectionContentView(collection: collection, stations: [station], onEdit: {}))
            try await fx.render(StationCollectionEditorSheet(isPresented: .constant(true), editingCollection: nil))
            try await fx.render(StationEditorSheet(station: nil, onClose: {}))
            try await fx.render(StationEditorSheet(station: station, onClose: {}))
        }

        @Test
        func settingsAndSupport() async throws {
            let fx = try await ViewFixture()
            try await fx.render(SettingsView())
            try await fx.render(GeneralTabView(), height: 1200)
            try await fx.render(AppearanceTabView(), height: 1200)
            try await fx.render(LibraryTabView(), height: 1200)
            try await fx.render(IntegrationsTabView(), height: 1200)
            try await fx.render(AboutTabView(), height: 1200)
            try await fx.render(EqualizerView())
            try await fx.render(FilenameTemplateSheet())
            try await fx.render(ConsolidateLibrarySheet(libraryManager: fx.libraryManager))
            try await fx.render(AcknowledgementsView())
            try await fx.render(ReportProblemView(), height: 900)
        }

        @Test
        func smallComponents() async throws {
            let fx = try await ViewFixture()
            for context in [NoMusicEmptyStateView.EmptyStateContext.onboarding, .localLibrary, .settings] {
                try await fx.render(NoMusicEmptyStateView(context: context))
            }
            try await fx.render(TabbedButtons(items: Sections.allCases, selection: .constant(.home)))
            try await fx.render(TabbedButtons(
                items: Sections.allCases,
                selection: .constant(.library),
                animation: .transform
            ))
            try await fx.render(SidebarView(
                items: [HomeSidebarItem(type: .discover)],
                selectedItem: .constant(nil),
                onItemTap: { _ in }
            ), width: 260)
            try await fx.render(NotificationTray())
            try await fx.render(NotificationPopover(isPresented: .constant(true)))
            try await fx.render(NotificationRow(
                message: NotificationMessage(type: .error, title: "Failed"),
                onDismiss: {}
            ))
            try await fx.render(MarqueeText(text: String(repeating: "Long title ", count: 20), containerWidth: 100))
            try await fx.render(SupportedFormatsPopover())
            try await fx.render(ActivityAnimation(size: .large))
        }
    }
}
