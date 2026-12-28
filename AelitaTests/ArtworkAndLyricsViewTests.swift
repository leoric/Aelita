import AppKit
import SwiftUI
import Testing
@testable import Aelita

private final class Searches: @unchecked Sendable {
    var queries: [String] = []
}

extension SharedState {
    @MainActor
    @Suite
    struct ArtworkAndLyricsViewTests {

        @Test
        func viewsWithArtwork() async throws {
            var fx = try await ViewFixture()
            try await fx.addArtwork()
            fx.selectFirstTrack()
            let image = try ViewFixture.sampleImage()
            let album = try #require(fx.libraryManager.albumEntities.first)
            #expect(album.artworkReference?.loadData() != nil)

            try await fx.render(ArtworkImageWell(
                artworkData: .constant(image),
                isProcessing: .constant(false),
                placeholderIcon: Icons.personFill
            ), width: 540, height: 260)
            try await fx.render(PlayerView(rightSidebarContent: .constant(.none)), height: 120)
            try await fx.render(MiniPlayerView(), width: 360, height: 360)
            try await fx.render(ImmersiveView(
                isPresented: .constant(true),
                artwork: NSImage(data: image),
                gradient: [.teal, .black],
                trackID: fx.playbackManager.currentTrack?.id,
                isDarkMode: true
            ))
            try await fx.render(PlayQueueView(showingQueue: .constant(true)), width: 360)
            try await fx.render(TrackDetailView(tracks: Array(fx.tracks.prefix(1)), onClose: {}), width: 360, height: 1200)
            try await fx.render(EntityGridView(
                entities: fx.libraryManager.albumEntities,
                onSelectEntity: { _ in },
                contextMenuItems: { _ in [] }
            ))
            try await fx.render(EntityDetailView(entity: album, onBack: {}))
            try await fx.render(ContentView(), width: 1400, height: 900)

            var station = RadioStation(name: "Station", streamURL: "https://example.invalid/stream")
            station.id = 1
            station.artworkData = image
            try await fx.render(StationEditorSheet(station: station, onClose: {}))
            try await fx.render(StationArtworkThumb(station: station, side: 40), width: 60, height: 60)

            let playlist = Playlist(name: "Cover", coverArtworkData: image)
            try await fx.render(PlaylistArtworkSheet(
                playlist: playlist,
                defaultArtworkData: image,
                isPresented: .constant(true),
                onSaved: { _ in }
            ))
        }

        @Test(arguments: [
            ("[00:01.00]First line\n[00:05.00]Second line", true),
            ("First line\nSecond line", false)
        ])
        func embeddedLyricsAreLoadedAndShown(text: String, isTimed: Bool) async throws {
            let fx = try await ViewFixture()
            let track = try #require(fx.tracks.first)
            try fx.addLyrics(text, to: track)
            fx.selectFirstTrack()

            try await fx.render(TrackLyricsView(onClose: {}), width: 360)

            let lyrics = try #require(LyricsStore.shared.cachedLyrics(for: track.id))
            #expect(lyrics.lines.count == 2)
            #expect(lyrics.hasTimed == isTimed)
        }

        @Test
        func artistImageSheetSearchesForTheArtist() async throws {
            let fx = try await ViewFixture()
            let image = try ViewFixture.sampleImage()
            let searches = Searches()

            try await fx.render(ArtistImageSheet(
                artistName: "Artist A",
                artistId: nil,
                isPresented: .constant(true),
                findImages: { query in
                    searches.queries.append(query)
                    return [
                        ArtistBioManager.ImageResult(imageData: image, imageUrl: "a", source: "One"),
                        ArtistBioManager.ImageResult(imageData: image, imageUrl: "b", source: "Two")
                    ]
                }
            ), width: 540, height: 620)

            #expect(searches.queries == ["Artist A"])
        }
    }
}
