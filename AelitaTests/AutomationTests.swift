import AppIntents
import Foundation
import Testing
@testable import Aelita

// Shortcuts and Siri actions, run against a test library and the silent engine.

@MainActor
private final class Remote {
    let library: TestLibrary
    let manager: LibraryManager
    let playlists = PlaylistManager()
    let playback: PlaybackManager
    let engine = FakePlaybackBackend()
    let directory: URL

    init() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("AelitaAuto-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        library = try TestLibrary()
        manager = library.libraryManager()
        playlists.libraryManager = manager
        let previous = PlaybackEngine.makeBackend
        let fake = engine
        PlaybackEngine.makeBackend = { fake }
        playback = PlaybackManager(libraryManager: manager, playlistManager: playlists)
        PlaybackEngine.makeBackend = previous
        playlists.audioPlayer = playback
        AutomationManager.shared.libraryOverride = manager
        AutomationManager.shared.playlistOverride = playlists
        AutomationManager.shared.playbackOverride = playback

        for title in ["a", "b"] {
            let url = directory.appendingPathComponent("\(title).mp3")
            try Data(title.utf8).write(to: url)
            let id = try library.addTrack(title)
            try library.libExec("UPDATE tracks SET path = ? WHERE id = ?", [url.path, id])
        }
    }

    func tearDown() {
        playback.stop()
        AutomationManager.shared.libraryOverride = nil
        AutomationManager.shared.playlistOverride = nil
        AutomationManager.shared.playbackOverride = nil
        try? FileManager.default.removeItem(at: directory)
    }

    var queued: [String] { playlists.currentQueue.map(\.title) }
}

extension SharedState {
    @Suite("Automation")
    @MainActor
    struct AutomationTests {
        @Test("playing a genre queues its tracks")
        func playGenre() async throws {
            let remote = try Remote()
            defer { remote.tearDown() }

            var intent = PlayGenreIntent()
            intent.genre = GenreAppEntity(name: "Rock")
            _ = try await intent.perform()

            #expect(remote.queued.sorted() == ["a", "b"])
            #expect(remote.engine.entries.count == 2)
            #expect(!AutomationManager.shared.play(filterType: .genres, value: "Nothing"))
        }

        @Test("play and pause act only when they would change something")
        func transport() async throws {
            let remote = try Remote()
            defer { remote.tearDown() }
            AutomationManager.shared.play(filterType: .genres, value: "Rock")
            remote.engine.state = .playing
            remote.playback.isPlaying = true

            _ = try await PlayIntent().perform()
            #expect(remote.engine.state == .playing)
            _ = try await PauseIntent().perform()
            #expect(remote.engine.state == .paused)
            _ = try await PauseIntent().perform()
            #expect(remote.engine.state == .paused)
            _ = try await PlayPauseIntent().perform()
            #expect(remote.engine.state == .playing)
        }

        @Test("next, previous, seek, skip and volume reach the player")
        func controls() async throws {
            let remote = try Remote()
            defer { remote.tearDown() }
            AutomationManager.shared.play(filterType: .genres, value: "Rock")
            remote.engine.duration = 100

            _ = try await NextTrackIntent().perform()
            #expect(remote.playlists.currentQueueIndex == 1)
            _ = try await PreviousTrackIntent().perform()
            #expect(remote.playlists.currentQueueIndex == 0)

            var seek = SeekIntent()
            seek.seconds = -5
            _ = try await seek.perform()
            #expect(remote.engine.seeks.last == 0)

            var forward = SkipForwardIntent()
            forward.seconds = 15
            _ = try await forward.perform()
            #expect(remote.engine.seeks.last == 15)

            var back = SkipBackIntent()
            back.seconds = 10
            _ = try await back.perform()
            #expect(remote.engine.seeks.last == 5)

            var volume = SetVolumeIntent()
            volume.level = 250
            _ = try await volume.perform()
            #expect(remote.engine.volume == 1)
        }

        @Test("shuffle and repeat are set to what was asked")
        func modes() async throws {
            let remote = try Remote()
            defer { remote.tearDown() }
            let shuffled = remote.playlists.isShuffleEnabled
            let repeating = remote.playlists.repeatMode

            var shuffle = SetShuffleIntent()
            shuffle.enabled = true
            _ = try await shuffle.perform()
            _ = try await shuffle.perform()
            #expect(remote.playlists.isShuffleEnabled)
            _ = try await ToggleShuffleIntent().perform()
            #expect(!remote.playlists.isShuffleEnabled)

            for mode in [RepeatModeOption.one, .all, .off] {
                var intent = SetRepeatModeIntent()
                intent.mode = mode
                _ = try await intent.perform()
                #expect(remote.playlists.repeatMode == mode.repeatMode)
            }

            AutomationManager.shared.setShuffle(shuffled)
            AutomationManager.shared.setRepeatMode(repeating)
        }

        @Test("the current track is reported, and can be made a favorite")
        func currentTrack() async throws {
            let remote = try Remote()
            defer { remote.tearDown() }
            #expect(AutomationManager.shared.nowPlayingSnapshot() == nil)
            #expect(!AutomationManager.shared.toggleFavoriteCurrent())
            #expect(try await TrackEntityQuery().suggestedEntities().isEmpty)

            AutomationManager.shared.play(filterType: .genres, value: "Rock")
            _ = try await CurrentTrackIntent().perform()
            let found = try await TrackEntityQuery().entities(for: [TrackEntity.currentID])

            #expect(found.first?.title == remote.playback.currentTrack?.title)
            _ = try await ToggleFavoriteIntent().perform()
            let marked = await waitUntil {
                (try? self.favorites(remote.library)) == 1
            }
            #expect(marked)
        }

        private nonisolated func favorites(_ library: TestLibrary) throws -> Int {
            try library.libInt("SELECT COUNT(*) FROM tracks WHERE is_favorite = 1")
        }

        @Test("a playlist can be found, played, and queued after or next")
        func playlists() async throws {
            let remote = try Remote()
            defer { remote.tearDown() }
            let ids = try await remote.library.queue.read { db in
                try Int64.fetchAll(db, sql: "SELECT id FROM tracks ORDER BY title")
            }
            let tracks = remote.library.manager.getTracks(byIds: ids).sorted { $0.title < $1.title }
            let playlist = Playlist(name: "Évening Mix", tracks: [tracks[0]])
            let other = Playlist(name: "Later", tracks: [tracks[1]])
            remote.playlists.playlists = [playlist, other]

            let found = try await PlaylistEntityQuery().entities(matching: "evening")
            #expect(found.map(\.id) == [playlist.id])
            #expect(try await PlaylistEntityQuery().suggestedEntities().count == 2)
            #expect(try await PlaylistEntityQuery().entities(for: [UUID()]).isEmpty)

            var play = PlayPlaylistIntent()
            play.playlist = try #require(found.first)
            _ = try await play.perform()
            #expect(remote.queued == ["a"])

            var later = AddPlaylistToQueueIntent()
            later.playlist = PlaylistAppEntity(id: other.id, name: other.name)
            _ = try await later.perform()
            #expect(remote.queued == ["a", "b"])

            // A track already queued is moved, not added twice.
            var next = PlayPlaylistNextIntent()
            next.playlist = later.playlist
            _ = try await next.perform()
            #expect(remote.queued == ["a", "b"])
            #expect(!AutomationManager.shared.playPlaylist(id: UUID()))
        }

        @Test("names are matched without case, accents or a leading article")
        func names() async throws {
            let remote = try Remote()
            defer { remote.tearDown() }
            #expect(AutomationLibrary.normalize("  The Béatles ") == "beatles")

            let genres = try await GenreAppEntityQuery().entities(matching: "ro")
            #expect(genres.map(\.name) == ["Rock"])
            #expect(try await GenreAppEntityQuery().suggestedEntities().map(\.name).contains("Rock"))
            #expect(try await GenreAppEntityQuery().entities(for: ["x"]).map(\.name) == ["x"])
            _ = try await ArtistAppEntityQuery().suggestedEntities()
            _ = try await AlbumArtistAppEntityQuery().entities(matching: "a")
            _ = try await ComposerAppEntityQuery().entities(matching: "a")
            #expect(try await DecadeAppEntityQuery().suggestedEntities().isEmpty == false)
            #expect(try await YearAppEntityQuery().entities(matching: "20").isEmpty == false)

            let album = AlbumAppEntity(AlbumEntity(name: "LP", trackCount: 1, albumId: 7))
            #expect(album.id == "7")
            #expect(AlbumAppEntity.id(for: AlbumEntity(name: "LP", trackCount: 1, albumId: nil)) == "name:LP")
            _ = try await AlbumAppEntityQuery().suggestedEntities()
            #expect(try await AlbumAppEntityQuery().entities(for: ["nothing"]).isEmpty)
            #expect(try await AlbumAppEntityQuery().entities(matching: "zzz").isEmpty)
        }
    }
}
