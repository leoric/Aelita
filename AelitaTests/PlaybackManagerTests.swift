import AVFoundation
import Foundation
import GRDB
import Testing
@testable import Aelita

// The playback manager against a silent engine: what gets queued, how the screen follows the
// engine, and when a play is counted.

private let effectKeys = [
    "stereoWideningEnabled", "eqEnabled", "eqPreset", "customEQGains", "preampGain",
    "crossfadeEnabled", "crossfadeDuration", "replayGainEnabled", "replayGainMode", "replayGainPreamp", ReplayGainGeneration.key
]

/// Waits for work already sent to the main queue, including what that work sends there.
private func settle() async {
    for _ in 0..<3 {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
    }
}

@MainActor
private final class Rig {
    let library: TestLibrary
    let manager: LibraryManager
    let playlists: PlaylistManager
    let playback: PlaybackManager
    let engine = FakePlaybackBackend()
    let directory: URL
    private let savedSettings: [String: Any?]

    init() throws {
        savedSettings = Dictionary(uniqueKeysWithValues: effectKeys.map {
            ($0, UserDefaults.standard.object(forKey: $0))
        })
        effectKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("AelitaPlay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        library = try TestLibrary()
        manager = library.libraryManager()
        playlists = PlaylistManager()
        playlists.libraryManager = manager

        let previous = PlaybackEngine.makeBackend
        let fake = engine
        PlaybackEngine.makeBackend = { fake }
        defer { PlaybackEngine.makeBackend = previous }
        playback = PlaybackManager(libraryManager: manager, playlistManager: playlists)
        playlists.audioPlayer = playback
    }

    func tearDown() {
        playback.stop()
        for (key, value) in savedSettings {
            UserDefaults.standard.set(value, forKey: key)
        }
        try? FileManager.default.removeItem(at: directory)
    }

    /// Library tracks backed by files, since a queue only starts on a file that exists.
    func tracks(_ titles: [String]) throws -> [Track] {
        let ids = try titles.map { title -> Int64 in
            let url = directory.appendingPathComponent("\(title).mp3")
            try Data(title.utf8).write(to: url)
            let id = try library.addTrack(title)
            try library.libExec("UPDATE tracks SET path = ? WHERE id = ?", [url.path, id])
            return id
        }
        let found = library.manager.getTracks(byIds: ids)
        return ids.compactMap { id in found.first { $0.trackId == id } }
    }

    /// Library tracks backed by real audio.
    func toneTracks(_ titles: [String]) throws -> [Track] {
        let ids = try titles.map { title -> Int64 in
            let url = directory.appendingPathComponent("\(title).m4a")
            try writeTone(to: url, format: kAudioFormatAppleLossless)
            let id = try library.addTrack(title)
            try library.libExec("UPDATE tracks SET path = ? WHERE id = ?", [url.path, id])
            return id
        }
        let found = library.manager.getTracks(byIds: ids)
        return ids.compactMap { id in found.first { $0.trackId == id } }
    }

    var queued: [String] { engine.urls.map { $0.deletingPathExtension().lastPathComponent } }

    func report(_ state: AudioPlayerState) async {
        engine.state = state
        engine.backendDelegate?.backendStateChanged(entryId: engine.currentEntryId, with: state, previous: .ready)
        await settle()
    }

    /// The engine moving on to the entry at `index` by itself.
    func advance(to index: Int) async {
        let id = engine.queue[index]
        engine.playQueueEntry(at: index, startPaused: false)
        engine.backendDelegate?.backendDidStartPlaying(with: id)
        await settle()
    }

    func finish(_ id: AudioEntryId, _ reason: AudioPlayerStopReason) async {
        engine.backendDelegate?.backendDidFinishPlaying(entryId: id, stopReason: reason, progress: 1, duration: 1)
        await settle()
    }

    func plays(_ title: String) -> Int {
        (try? library.libInt("SELECT play_count FROM tracks WHERE title = '\(title)'")) ?? -1
    }
}

extension SharedState {
    @Suite("Playback manager")
    @MainActor
    struct PlaybackManagerTests {
        @Test("playing a track queues its whole context and starts there")
        func start() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b", "c"])

            rig.playlists.playTrack(tracks[1], fromTracks: tracks)
            await rig.report(.playing)

            #expect(rig.queued == ["a", "b", "c"])
            #expect(rig.engine.currentIndex == 1)
            #expect(rig.playback.currentTrack?.title == "b")
            #expect(rig.playback.isPlaying)
        }

        @Test("when the engine moves on, the screen and the queue position follow")
        func advance() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b"])
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)

            await rig.advance(to: 1)

            #expect(rig.playback.currentTrack?.title == "b")
            #expect(rig.playlists.currentQueue.map(\.title) == ["b"])
            #expect(rig.playlists.currentQueueIndex == 0)
            #expect(rig.queued == ["b"])
            #expect(rig.engine.nowPlayingTitle == "b")
        }

        @Test("only a track heard to the end counts as played")
        func playCounting() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b"])
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)

            await rig.finish(rig.engine.queue[1], .userAction)
            await rig.finish(rig.engine.queue[0], .eof)
            let counted = await waitUntil { rig.plays("a") == 1 }

            #expect(counted)
            #expect(rig.plays("b") == 0)
        }

        @Test("a playback error stops and rewinds")
        func failure() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a"])
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)
            await rig.report(.playing)

            await rig.finish(rig.engine.queue[0], .error)

            #expect(!rig.playback.isPlaying)
            #expect(rig.playback.currentTime == 0)
        }

        @Test("pause, resume and stop reach the engine")
        func transport() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a"])
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)
            await rig.report(.playing)

            rig.playback.togglePlayPause()
            #expect(rig.engine.state == .paused)
            #expect(!rig.playback.isPlaying)

            rig.playback.togglePlayPause()
            #expect(rig.engine.state == .playing)
            #expect(rig.playback.isPlaying)

            rig.playback.stop()
            #expect(rig.engine.state == .stopped)
            #expect(rig.playback.currentTrack == nil)
        }

        @Test("seeking stops at the end of the track")
        func seeking() throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            rig.engine.duration = 100

            rig.playback.seekTo(time: 250)

            #expect(rig.engine.seeks == [100])
            #expect(rig.playback.currentTime == 100)
        }

        @Test("previous restarts a track that is under way, and goes back from its start")
        func previous() throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b"])
            rig.playlists.playTrack(tracks[1], fromTracks: tracks)

            rig.playback.currentTime = 30
            rig.playlists.playPreviousTrack()
            #expect(rig.playlists.currentQueueIndex == 1)
            #expect(rig.engine.seeks.last == 0)

            rig.playlists.playPreviousTrack()
            #expect(rig.playlists.currentQueueIndex == 0)
            #expect(rig.engine.currentIndex == 0)
            #expect(rig.playback.currentTrack?.title == "a")
        }

        @Test("next goes forward and, with repeat off, stops at the end")
        func next() throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b"])
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)

            rig.playlists.playNextTrack()
            #expect(rig.playback.currentTrack?.title == "b")
            rig.playlists.playNextTrack()
            #expect(rig.playlists.currentQueue.map(\.title) == ["b"])
            #expect(rig.playlists.currentQueueIndex == 0)
        }

        @Test("the last track leaves the queue when it finishes")
        func lastTrackConsumed() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a"])
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)
            await rig.report(.playing)
            let id = rig.engine.queue[0]

            rig.engine.state = .stopped
            await rig.finish(id, .eof)

            #expect(rig.playlists.currentQueue.isEmpty)
            #expect(rig.playlists.currentQueueIndex == -1)
            #expect(rig.playback.currentTrack?.title == "a")
        }

        @Test("a missing file is passed over for the next one that exists")
        func missingFile() throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b"])
            try FileManager.default.removeItem(at: tracks[0].url)

            rig.playlists.playTrack(tracks[0], fromTracks: tracks)

            #expect(rig.playlists.currentQueueIndex == 1)
            #expect(rig.playback.currentTrack?.title == "b")
        }

        @Test("with no file left, nothing is sent to the engine")
        func nothingPlayable() throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b"])
            try tracks.forEach { try FileManager.default.removeItem(at: $0.url) }

            rig.playlists.playTrack(tracks[0], fromTracks: tracks)

            #expect(rig.engine.entries.isEmpty)
            #expect(rig.playback.currentTrack == nil)
        }

        @Test("inserting, moving and removing keep the engine in the same order")
        func queueEdits() throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b", "c", "d"])
            rig.playlists.playTrack(tracks[0], fromTracks: Array(tracks.prefix(3)))

            rig.playlists.currentQueue.insert(tracks[3], at: 1)
            rig.playback.queueDidInsert(tracks[3], at: 1)
            #expect(rig.queued == ["a", "d", "b", "c"])

            rig.playback.queueDidMove(from: 1, to: 3)
            #expect(rig.queued == ["a", "b", "c", "d"])

            rig.playback.queueDidRemove(at: 1)
            #expect(rig.queued == ["a", "c", "d"])

            rig.playback.queueDidRemove(at: 0)
            #expect(rig.queued == ["a", "c", "d"])

            rig.playback.queueDidAppend(tracks[1])
            #expect(rig.queued == ["a", "c", "d", "b"])

            rig.playback.queueDidClear()
            #expect(rig.engine.entries.isEmpty)
        }

        @Test("repeat one lines the same file up again, and absorbs it when it starts")
        func repeatOne() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b"])
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)
            await rig.report(.playing)

            rig.playlists.repeatMode = .one
            await settle()
            #expect(rig.queued == ["a", "a", "b"])

            await rig.advance(to: 1)

            #expect(rig.playlists.currentQueueIndex == 0)
            #expect(rig.queued.filter { $0 == "a" }.count == 2)
            #expect(rig.playback.currentTrack?.title == "a")
        }

        @Test("repeat all lines the first track up after the last, and drops it when turned off")
        func repeatAll() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b"])
            rig.playlists.playTrack(tracks[1], fromTracks: tracks)
            await rig.report(.playing)

            rig.playlists.repeatMode = .all
            await settle()
            #expect(rig.queued == ["a", "b", "a"])

            rig.playlists.repeatMode = .off
            await settle()
            #expect(rig.queued == ["a", "b"])
        }

        @Test("an entry the engine skips leaves the queue")
        func skipped() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b", "c"])
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)

            rig.engine.backendDelegate?.backendDidSkipQueueEntry(entryId: rig.engine.queue[1])
            await settle()

            #expect(rig.playlists.currentQueue.map(\.title) == ["a", "c"])
        }

        @Test("shuffling reorders only what is upcoming")
        func shuffle() throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b", "c"])
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)

            let reordered = rig.playback.shuffleUpcomingQueueEntries()

            #expect(reordered?.map(\.title) == ["a", "c", "b"])
            #expect(rig.queued == ["a", "c", "b"])
        }

        @Test("resuming part way starts paused, seeks, then plays", arguments: [true, false])
        func resume(seekSucceeds: Bool) async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            rig.playlists.currentQueue = try rig.tracks(["a"])
            rig.playlists.currentQueueIndex = 0
            rig.engine.seekSucceeds = seekSucceeds

            rig.playback.startQueue(at: 0, resumeAt: 42)
            #expect(rig.engine.startedPaused)
            await rig.report(.paused)

            #expect(rig.engine.seeks == [42])
            #expect(rig.engine.state == .playing)
            #expect(rig.playback.currentTime == (seekSucceeds ? 42 : 0))
        }

        @Test("audio settings are remembered, and bad equalizer input is ignored")
        func effects() throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let playback = rig.playback

            playback.applyEQCustom(gains: [1, 2])
            #expect(rig.engine.gains.isEmpty)
            playback.applyEQCustom(gains: Array(repeating: 3, count: 10))
            #expect(playback.isEQEnabled())
            #expect(UserDefaults.standard.string(forKey: "eqPreset") == "custom")

            playback.applyEQPreset(.dance)
            #expect(UserDefaults.standard.string(forKey: "eqPreset") == "dance")

            playback.setStereoWidening(enabled: true)
            playback.setPreamp(-3)
            playback.setCrossfadeEnabled(true)
            playback.setCrossfadeDuration(99)
            #expect(playback.isStereoWideningEnabled())
            #expect(playback.getPreamp() == -3)
            #expect(playback.isCrossfadeEnabled())
            #expect(playback.getCrossfadeDuration() == 12)
            #expect(UserDefaults.standard.double(forKey: "crossfadeDuration") == 12)

            playback.setReplayGainPreamp(2)
            playback.setReplayGainMode(.album)
            #expect(!playback.isReplayGainEnabled())
            playback.setReplayGainEnabled(true)
            #expect(rig.engine.getReplayGainMode() == .album)
            playback.setReplayGainMode(.off)
            #expect(playback.selectedReplayGainMode == .album)

            playback.setVolume(5)
            #expect(rig.engine.volume == 1)
        }
    }
}

extension SharedState {
    @Suite("ReplayGain generation")
    @MainActor
    struct ReplayGainQueueTests {
        @Test("only the next two tracks are prepared, never the playing one")
        func candidates() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b", "c", "d"])
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)
            await rig.report(.playing)

            let paths = tracks.map(\.url.path)
            #expect(rig.playback.nextReplayGainCandidate(excluding: [])?.title == "b")
            #expect(rig.playback.nextReplayGainCandidate(excluding: [paths[1]])?.title == "c")
            #expect(rig.playback.nextReplayGainCandidate(excluding: [paths[1], paths[2]]) == nil)
        }

        @Test("with repeat all, the lookahead wraps to the start of the queue")
        func wraps() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b", "c"])
            rig.playlists.repeatMode = .all
            rig.playlists.playTrack(tracks[2], fromTracks: tracks)
            await rig.report(.playing)

            let titles = rig.playback.upcomingQueuePositions().map { rig.playlists.currentQueue[$0].title }
            #expect(titles == ["a", "b"])
        }

        @Test("the next file is left alone when it is about to play")
        func tooLate() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b", "c"])
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)
            await rig.report(.playing)
            rig.engine.duration = 100

            rig.engine.currentPlaybackProgress = 50
            #expect(rig.playback.mayRewrite(tracks[1].url))
            rig.engine.currentPlaybackProgress = 95
            #expect(!rig.playback.mayRewrite(tracks[1].url))
            #expect(rig.playback.mayRewrite(tracks[2].url))
            #expect(!rig.playback.mayRewrite(tracks[0].url))
        }

        @Test("reloading a file replaces its queue entry in place, but not the playing one")
        func reload() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.tracks(["a", "b", "c"])
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)
            await rig.report(.playing)
            let before = rig.engine.queue

            rig.playback.reloadQueueEntries(for: tracks[0].url)
            #expect(rig.engine.queue == before)

            rig.playback.reloadQueueEntries(for: tracks[1].url)
            #expect(rig.queued == ["a", "b", "c"])
            #expect(rig.engine.queue[0] == before[0])
            #expect(rig.engine.queue[1] != before[1])
            #expect(rig.engine.queue[2] == before[2])
        }

        @Test("switched on, the upcoming file is tagged and reloaded")
        func generates() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.toneTracks(["a", "b"])
            rig.engine.duration = 100
            UserDefaults.standard.set(true, forKey: ReplayGainGeneration.key)

            rig.playlists.playTrack(tracks[0], fromTracks: tracks)
            await rig.report(.playing)
            let before = rig.engine.queue

            // Debounce, analysis and write all happen in the background.
            for _ in 0..<100 where rig.engine.queue == before {
                try await Task.sleep(for: .milliseconds(100))
            }

            #expect(rig.engine.queue != before)
            let next = try await CrescendoMetadataReader.hasTrackReplayGain(url: tracks[1].url)
            let playing = try await CrescendoMetadataReader.hasTrackReplayGain(url: tracks[0].url)
            #expect(next)
            #expect(!playing)
        }
    }
}

// MARK: - Virtual tracks

private extension Rig {
    /// Tracks that are stretches of one file.
    func cueTracks(_ segments: [(title: String, start: Int, end: Int?)]) throws -> [Track] {
        let audio = directory.appendingPathComponent("disc.flac")
        try Data("disc".utf8).write(to: audio)
        let ids = try segments.map { segment -> Int64 in
            let id = try library.addTrack(segment.title)
            let path = directory.appendingPathComponent("disc.cue/\(segment.title).flac").path
            try library.libExec(
                """
                UPDATE tracks SET path = ?, source_type = 'cue', source_ref = ?,
                segment_start_ms = ?, segment_end_ms = ? WHERE id = ?
                """,
                [path, audio.path, segment.start, segment.end, id]
            )
            return id
        }
        let found = library.manager.getTracks(byIds: ids)
        return ids.compactMap { id in found.first { $0.trackId == id } }
    }

    /// Server tracks that haven't been downloaded.
    func serverTracks(_ songIds: [String], account: SubsonicAccount) throws -> [Track] {
        let ids = try songIds.map { songId -> Int64 in
            let id = try library.addTrack(songId)
            let path = account.directory.appendingPathComponent("\(songId).mp3").path
            try library.libExec(
                "UPDATE tracks SET path = ?, source_type = 'subsonic', source_ref = ? WHERE id = ?",
                [path, songId, id]
            )
            return id
        }
        let found = library.manager.getTracks(byIds: ids)
        return ids.compactMap { id in found.first { $0.trackId == id } }
    }
}

@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(5)
    while !condition(), Date() < deadline {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

extension SharedState {
    @Suite("Virtual track playback")
    @MainActor
    struct VirtualPlaybackTests {
        @Test("a contiguous CUE track takes over without restarting the audio")
        func gapless() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.cueTracks([("one", 0, 1000), ("two", 1000, 2000), ("three", 2000, nil)])
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)
            await rig.report(.playing)
            let playing = rig.engine.queue[0]
            let seeks = rig.engine.seeks
            let next = try #require(rig.playlists.peekNextTrack())

            #expect(rig.playback.advanceContiguously(to: next))
            await settle()

            #expect(rig.engine.currentEntryId == playing)
            #expect(rig.engine.seeks == seeks)
            #expect(rig.engine.entries.count == 2)
            #expect(rig.playback.currentTrack?.title == "two")
            #expect(rig.playback.audioPlayer.segment(of: playing) == AudioSegment(startMs: 1000, endMs: 2000))
            rig.engine.currentPlaybackProgress = 1.25
            #expect(rig.playback.audioPlayer.currentPlaybackProgress == 0.25)
        }

        @Test("a CUE track after a gap is not taken over")
        func gap() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let tracks = try rig.cueTracks([("one", 0, 1000), ("two", 1500, nil)])
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)
            await rig.report(.playing)
            let next = try #require(rig.playlists.peekNextTrack())

            #expect(!rig.playback.advanceContiguously(to: next))
            #expect(rig.playback.currentTrack?.title == "one")
        }

        private func withServer(
            status: Int, _ body: @MainActor (Rig, SubsonicAccount) async throws -> Void
        ) async throws {
            let defaults = SavedDefaults(["subsonicAccounts"])
            KeychainManager.storeOverride = [:]
            let address = try #require(URL(string: "http://stub.invalid:4533"))
            let account = SubsonicAccount(address: address, username: "test-\(UUID().uuidString)")
            StubNetwork.install { _ in
                StubNetwork.Reply(status: status, body: Data("audio".utf8), headers: ["Content-Type": "audio/mpeg"])
            }
            let rig = try Rig()
            defer {
                rig.tearDown()
                account.remove()
                StubNetwork.remove()
                KeychainManager.storeOverride = nil
                defaults.restore()
            }
            #expect(account.save(password: "secret"))
            try await body(rig, account)
        }

        @Test("a server song is downloaded, started, and followed by the next one")
        func downloadThenPlay() async throws {
            try await withServer(status: 200) { rig, account in
                let tracks = try rig.serverTracks(["r1", "r2"], account: account)

                rig.playlists.playTrack(tracks[0], fromTracks: tracks)

                let queued = await eventually { rig.engine.entries.count == 2 }
                #expect(queued)
                #expect(rig.queued == ["r1", "r2"])
                #expect(rig.engine.currentIndex == 0)
            }
        }

        @Test("a failed download leaves playback stopped")
        func downloadFails() async throws {
            try await withServer(status: 500) { rig, account in
                let tracks = try rig.serverTracks(["r1"], account: account)

                rig.playlists.playTrack(tracks[0], fromTracks: tracks)
                await settle()

                let stopped = await eventually {
                    !StubNetwork.sent.isEmpty && rig.playback.awaitingDownload == nil && !rig.playback.isPlaying
                }
                #expect(stopped)
                #expect(rig.engine.entries.isEmpty)
            }
        }
    }
}
