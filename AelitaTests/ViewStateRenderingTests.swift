import SwiftUI
import Testing
@testable import Aelita

extension SharedState {
    /// The same views as `ViewRenderingTests`, in states that take other branches.
    @MainActor
    @Suite
    struct ViewStateRenderingTests {

        @Test
        func playerWhileARadioStationIsCurrent() async throws {
            let fx = try await ViewFixture()
            var station = RadioStation(name: "Station", streamURL: "https://example.invalid/stream")
            station.id = 1
            station.description = "Description"
            fx.playbackManager.currentStation = station

            try await fx.render(PlayerView(rightSidebarContent: .constant(.none)), height: 120)
            try await fx.render(MiniPlayerView(), width: 360, height: 360)
            try await fx.render(PlayerStationArtView(artworkID: UUID(), artworkData: nil), width: 80, height: 80)
            for technical in [false, true] {
                try await fx.render(PlayerStationDetailsView(
                    stationName: station.name,
                    nowPlaying: "Song",
                    description: station.description,
                    format: nil,
                    showTechnicalInfo: technical
                ), height: 100)
            }
        }

        @Test
        func trackTableRowSizesAndGroupings() async throws {
            let fx = try await ViewFixture()
            var tracks = fx.tracks
            for index in tracks.indices {
                tracks[index].discNumber = index % 2 + 1
                tracks[index].trackNumber = index + 1
            }

            for size in TableRowSize.allCases {
                for grouping in [TrackGrouping.none, .disc, .albumAndDisc] {
                    try await fx.render(TrackView(
                        tracks: tracks,
                        playlistID: nil,
                        entityID: nil,
                        grouping: grouping,
                        sortOrder: .constant(Track.artistSortOrder),
                        onPlayTrack: { _ in },
                        contextMenuItems: { _, _ in [] }
                    ), settings: ["trackTableRowSize": size.rawValue])
                }
            }
        }

        @Test
        func existingSmartPlaylists() async throws {
            let fx = try await ViewFixture()
            for playlist in fx.playlistManager.playlists where playlist.type == .smart {
                try await fx.render(SmartPlaylistEditorSheet(
                    isPresented: .constant(true),
                    editingPlaylist: playlist
                ))
                try await fx.render(PlaylistDetailView(playlist: playlist))
            }
        }

        @Test
        func firstLaunchWithNoMusic() async throws {
            let fx = try await ViewFixture(seeded: false)
            for context in [NoMusicEmptyStateView.EmptyStateContext.onboarding, .localLibrary, .settings] {
                try await fx.render(NoMusicEmptyStateView(context: context))
            }
            try await fx.render(ContentView(), width: 1400, height: 900)
            try await fx.render(HomeView(selectedSidebarItem: .constant(HomeSidebarItem(type: .tracks))))
            try await fx.render(LibraryTabView(), height: 1200)
            try await fx.render(PlaylistsView(selectedPlaylist: .constant(nil)))
            try await fx.render(FoldersView(selectedFolderNode: .constant(nil)))
        }

        @Test
        func firstScanInProgress() async throws {
            let fx = try await ViewFixture(seeded: false)
            fx.libraryManager.isScanning = true
            fx.libraryManager.isInitialOnboardingScan = true
            try await fx.render(NoMusicEmptyStateView(context: .onboarding))
            try await fx.render(NoMusicEmptyStateView(context: .settings))
            try await fx.render(LibraryTabView(), height: 1200)
        }

        @Test
        func mainWindowTabsAndSidebar() async throws {
            let fx = try await ViewFixture()
            let track = try #require(fx.tracks.first)
            try await fx.render(ContentView(), width: 1400, height: 900, posting: [
                Notification(name: Notification.Name("ShowTrackInfo"), userInfo: ["track": track]),
                Notification(name: .goToLibraryFilter, userInfo: [
                    "filterType": LibraryFilterType.genres,
                    "filterValue": "Rock"
                ]),
                Notification(name: .navigateToPlaylists),
                Notification(name: .navigateToInternetRadio)
            ])
        }

        @Test
        func homeSectionsAndArtistDetail() async throws {
            let fx = try await ViewFixture()
            for type in [HomeSidebarItem.HomeItemType.tracks, .internetRadio] {
                try await fx.render(HomeView(selectedSidebarItem: .constant(HomeSidebarItem(type: type))))
            }
            let artist = try #require(fx.libraryManager.cachedArtistEntities.first)
            try await fx.render(EntityDetailView(entity: artist, onBack: {}))
        }

        @Test
        func tagEditorWithLoadedTracks() async throws {
            let fx = try await ViewFixture()
            let fullTracks = try fx.fullTracks()
            for count in [1, fx.tracks.count] {
                try await fx.render(TrackTagEditor(
                    tracks: Array(fx.tracks.prefix(count)),
                    fullTracks: Array(fullTracks.prefix(count)),
                    onApplied: {}
                ), width: 360, height: 1200)
            }
        }

        @Test
        func libraryFoldersPanel() async throws {
            let fx = try await ViewFixture()
            try await fx.render(LibraryFoldersSheet(), width: 600)
        }

        @Test
        func connectedIntegrations() async throws {
            let fx = try await ViewFixture()
            try await fx.render(IntegrationsTabView(), height: 1400, settings: [
                "listenBrainzUsername": "listener",
                "listenBrainzEnabled": true
            ])
        }
    }
}
