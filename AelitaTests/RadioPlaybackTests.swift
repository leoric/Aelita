import Foundation
import Testing
@testable import Aelita

// Radio through the playback manager, against the silent engine, and the saved session.

private func settle() async {
    for _ in 0..<3 {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
    }
}

@MainActor
private final class Tuner {
    let library: TestLibrary
    let playlists = PlaylistManager()
    let playback: PlaybackManager
    let engine = FakePlaybackBackend()
    var station = RadioStation(name: "FM", streamURL: "https://stream.example.org/fm")

    init() throws {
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

    var entry: AudioEntryId? { engine.queue.first }

    func report(_ state: AudioPlayerState) async {
        engine.state = state
        engine.backendDelegate?.backendStateChanged(entryId: entry, with: state, previous: .ready)
        await settle()
    }
}

extension SharedState {
    @Suite("Radio playback")
    @MainActor
    struct RadioPlaybackTests {
        @Test("a station connects, then plays")
        func connects() async throws {
            let tuner = try Tuner()
            defer { tuner.playback.stop() }

            tuner.playback.playStation(tuner.station)

            #expect(tuner.engine.urls.map(\.absoluteString) == ["https://stream.example.org/fm"])
            #expect(tuner.playback.currentStation?.name == "FM")
            #expect(tuner.playback.currentTrack == nil)

            await tuner.report(.playing)
            #expect(tuner.playback.isPlaying)
            #expect(tuner.playback.radioConnectionPhase == .playing)
        }

        @Test("stopping keeps the station chosen, and the toggle starts it again")
        func stopAndRestart() async throws {
            let tuner = try Tuner()
            defer { tuner.playback.stop() }
            tuner.playback.playStation(tuner.station)
            await tuner.report(.playing)

            tuner.playback.toggleStationPlayback()
            #expect(!tuner.playback.isPlaying)
            #expect(tuner.playback.radioConnectionPhase == .stopped)
            #expect(tuner.playback.currentStation != nil)

            tuner.playback.toggleStationPlayback()
            #expect(tuner.engine.urls.count == 1)
            #expect(tuner.playback.radioConnectionPhase != .stopped)
        }

        @Test("a stream that ends by itself stops")
        func streamEnds() async throws {
            let tuner = try Tuner()
            defer { tuner.playback.stop() }
            tuner.playback.playStation(tuner.station)
            await tuner.report(.playing)

            let id = try #require(tuner.entry)
            tuner.engine.backendDelegate?.backendDidFinishPlaying(
                entryId: id, stopReason: .error, progress: 0, duration: 0
            )
            await settle()

            #expect(!tuner.playback.isPlaying)
            #expect(tuner.playback.radioConnectionPhase == .stopped)
        }

        @Test("stream titles are taken from the current stream only")
        func metadata() async throws {
            let tuner = try Tuner()
            defer { tuner.playback.stop() }
            tuner.playback.playStation(tuner.station)
            let id = try #require(tuner.entry)

            tuner.engine.backendDelegate?.backendDidReadStreamMetadata(
                entryId: .fresh(), metadata: ["StreamTitle": "Stale"]
            )
            await settle()
            #expect(tuner.playback.streamMetadata.isEmpty)

            tuner.engine.backendDelegate?.backendDidReadStreamMetadata(
                entryId: id, metadata: ["StreamTitle": "Now"]
            )
            await settle()
            #expect(tuner.playback.streamMetadata["StreamTitle"] == "Now")
        }

        @Test("an invalid stream address is not played")
        func invalid() throws {
            let tuner = try Tuner()

            tuner.playback.playStation(RadioStation(name: "Bad", streamURL: "not a url"))

            #expect(tuner.engine.entries.isEmpty)
            #expect(tuner.playback.currentStation == nil)
        }

        @Test("the session is written, read back and cleared")
        func session() throws {
            let file = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("AelitaSession-\(UUID().uuidString).plist")
            defer { try? FileManager.default.removeItem(at: file) }
            let store = PlaybackSessionStore(fileURL: file)
            func make(build: String) -> PlaybackSession {
                PlaybackSession(
                    formatVersion: PlaybackSession.formatVersion,
                    appVersion: AppInfo.version,
                    appBuild: build,
                    foreground: .none,
                    queue: .init(entries: [], cursorOccurrenceID: nil, context: .library),
                    transport: .init(volume: 0.5, shuffleEnabled: true, repeatMode: .off)
                )
            }
            #expect(store.load() == nil)

            store.flush(make(build: AppInfo.build))
            #expect(store.load()?.transport.volume == 0.5)
            #expect(store.load()?.transport.shuffleEnabled == true)

            store.clear()
            #expect(store.load() == nil)

            store.flush(make(build: "another build"))
            #expect(store.load() == nil)
            #expect(!FileManager.default.fileExists(atPath: file.path))

            try Data("junk".utf8).write(to: file)
            #expect(store.load() == nil)
        }
    }
}
