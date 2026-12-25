import Foundation
import Testing
@testable import Aelita

// Start and stop times on tracks, and what happens to a station that is edited while chosen.

private func settle() async {
    for _ in 0..<3 {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
    }
}

@MainActor
private final class Deck {
    let library: TestLibrary
    let playlists = PlaylistManager()
    let playback: PlaybackManager
    let engine = FakePlaybackBackend()
    let directory: URL

    init() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("AelitaTrim-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        library = try TestLibrary()
        let manager = library.libraryManager()
        playlists.libraryManager = manager
        let previous = PlaybackEngine.makeBackend
        let fake = engine
        PlaybackEngine.makeBackend = { fake }
        playback = PlaybackManager(libraryManager: manager, playlistManager: playlists)
        PlaybackEngine.makeBackend = previous
        playlists.audioPlayer = playback
    }

    func tearDown() {
        playback.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    func tracks(_ titles: [String], startMs: Int?, endMs: Int?) throws -> [Track] {
        let ids = try titles.map { title -> Int64 in
            let url = directory.appendingPathComponent("\(title).mp3")
            try Data(title.utf8).write(to: url)
            let id = try library.addTrack(title)
            try library.libExec(
                "UPDATE tracks SET path = ?, start_ms = ?, end_ms = ? WHERE id = ?",
                [url.path, startMs, endMs, id]
            )
            return id
        }
        let found = library.manager.getTracks(byIds: ids)
        return ids.compactMap { id in found.first { $0.trackId == id } }
    }

    func station() -> RadioStation {
        var station = RadioStation(name: "FM", streamURL: "https://stream.example.org/fm")
        station.id = 7
        return station
    }
}

extension SharedState {
    @Suite("Trim and station state")
    @MainActor
    struct TrimAndStationTests {
        @Test("a track starts at its start time and hands over at its stop time")
        func trimmed() async throws {
            let deck = try Deck()
            defer { deck.tearDown() }
            let tracks = try deck.tracks(["a", "b"], startMs: 10_000, endMs: 50_000)
            deck.engine.duration = 100

            deck.playlists.playTrack(tracks[0], fromTracks: tracks)
            let started = await waitUntil { deck.engine.seeks.first == 10 }
            #expect(started)
            #expect(deck.playback.trimmedStart == 10)

            deck.engine.currentPlaybackProgress = 60
            let advanced = await waitUntil { deck.playback.currentTrack?.title == "b" }
            #expect(advanced)
        }

        @Test("the last track stops at its stop time and goes back to its start")
        func trimmedLast() async throws {
            let deck = try Deck()
            defer { deck.tearDown() }
            let tracks = try deck.tracks(["a"], startMs: 10_000, endMs: 50_000)
            deck.engine.duration = 100
            deck.playlists.playTrack(tracks[0], fromTracks: tracks)
            _ = await waitUntil { deck.engine.seeks.first == 10 }

            deck.engine.currentPlaybackProgress = 60
            let stopped = await waitUntil { deck.engine.state == .paused }

            #expect(stopped)
            #expect(deck.engine.seeks.last == 10)
            #expect(!deck.playback.isPlaying)
        }

        @Test("renaming the chosen station keeps it playing; a new address stops it")
        func edited() throws {
            let deck = try Deck()
            defer { deck.tearDown() }
            var station = deck.station()
            deck.playback.playStation(station)
            #expect(deck.playback.isStreamActive)
            #expect(deck.playback.playPauseActionTitle == String(localized: "Stop"))

            station.name = "Renamed"
            deck.playback.syncCurrentStation(with: [station])
            #expect(deck.playback.currentStation?.name == "Renamed")
            #expect(deck.playback.isPlaying)
            #expect(deck.playback.nowPlayingSource?.title == "Renamed")

            station.streamURL = "https://stream.example.org/other"
            deck.playback.syncCurrentStation(with: [station])
            #expect(!deck.playback.isPlaying)
            #expect(deck.playback.hasStation)
        }

        @Test("deleting the chosen station clears the player")
        func deleted() throws {
            let deck = try Deck()
            defer { deck.tearDown() }
            deck.playback.playStation(deck.station())

            deck.playback.stationWasDeleted(99)
            #expect(deck.playback.hasStation)
            deck.playback.stationWasDeleted(7)

            #expect(!deck.playback.hasStation)
            #expect(!deck.playback.hasPlayableContent)
            #expect(deck.playback.nowPlayingSource == nil)
        }

        @Test("a restored station is shown but not started")
        func restored() throws {
            let deck = try Deck()
            defer { deck.tearDown() }

            deck.playback.restoreStation(deck.station(), colorSnapshot: nil)

            #expect(deck.playback.hasStation)
            #expect(!deck.playback.isPlaying)
            #expect(deck.engine.entries.isEmpty)
        }

        @Test("a blocked stream address stops the station")
        func blocked() async throws {
            let deck = try Deck()
            defer { deck.tearDown() }
            deck.playback.playStation(deck.station())
            let id = try #require(deck.engine.queue.first)

            deck.playback.audioPlayerUnexpectedError(
                player: deck.playback.audioPlayer, entryId: id, error: .restrictedStreamDestination
            )
            await settle()

            #expect(!deck.playback.isPlaying)
            #expect(deck.playback.radioConnectionPhase == .stopped)
        }

        @Test("a hidden window releases a paused player, and showing it resumes")
        func visibility() throws {
            let deck = try Deck()
            defer { deck.tearDown() }
            deck.engine.state = .paused

            deck.playback.playbackWindowVisibilityDidChange(isVisible: false)
            deck.playback.playbackWindowVisibilityDidChange(isVisible: true)

            #expect(deck.engine.idleReleases == 1)
            #expect(deck.engine.idleResumes == 1)
        }

        @Test("stream titles are read from the common formats")
        func titles() {
            #expect(PlaybackManager.icyDisplayTitle("Plain - Song") == "Plain - Song")
            #expect(PlaybackManager.icyDisplayTitle(#"title="Song",artist="Band""#) == "Band - Song")
            #expect(PlaybackManager.icyDisplayTitle(#"title="Song""#) == "Song")
            #expect(PlaybackManager.icyDisplayTitle(#"text="Advert" x="1""#) == "Advert")
            #expect(PlaybackManager.icyDisplayTitle(#"url="u""#) == #"url="u""#)
        }
    }
}
