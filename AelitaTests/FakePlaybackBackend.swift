import Foundation
@testable import Aelita

/// An engine that keeps a queue and a state and makes no sound. It reports nothing by itself:
/// a test sends the callbacks, in the order it wants to see them handled.
final class FakePlaybackBackend: PlaybackBackend {
    weak var backendDelegate: PlaybackBackendDelegate?

    var volume: Float = 1
    var playbackRate: Float = 1
    var state: AudioPlayerState = .ready
    var currentPlaybackProgress: Double = 0
    var duration: Double = 0
    var currentStreamFormat: StreamFormat?

    private(set) var entries: [QueueEntry] = []
    private(set) var currentIndex: Int?
    private(set) var seeks: [Double] = []
    private(set) var startedPaused = false
    var seekSucceeds = true

    var urls: [URL] { entries.map(\.url) }
    var queue: [AudioEntryId] { entries.map(\.entryId) }
    var currentEntryId: AudioEntryId? { currentIndex.map { entries[$0].entryId } }
    var hasQueuedSuccessor: Bool { currentIndex.map { $0 + 1 < entries.count } ?? false }

    func queueIndex(of entryId: AudioEntryId) -> Int? { entries.firstIndex { $0.entryId == entryId } }

    func playStream(url: URL, entryId: AudioEntryId) {
        entries = [QueueEntry(entryId: entryId, url: url)]
        currentIndex = 0
        state = .buffering
    }

    func pause() { state = .paused }
    func resume() { state = .playing }
    func stop() { state = .stopped }
    func togglePlayPause() { state = state == .playing ? .paused : .playing }
    private(set) var idleReleases = 0
    private(set) var idleResumes = 0
    func releaseForIdle() { idleReleases += 1 }
    func resumeFromIdle() { idleResumes += 1 }

    func seek(to time: Double) -> Bool {
        seeks.append(time)
        if seekSucceeds { currentPlaybackProgress = time }
        return seekSucceeds
    }

    func seekForward(_ seconds: Double) -> Bool { seek(to: currentPlaybackProgress + seconds) }
    func seekBackward(_ seconds: Double) -> Bool { seek(to: currentPlaybackProgress - seconds) }

    func setQueue(_ entries: [QueueEntry], startingAt index: Int, startPaused: Bool) {
        self.entries = entries
        currentIndex = index
        startedPaused = startPaused
        state = startPaused ? .paused : .playing
    }

    /// Changes the queue while the current index stays on the same entry.
    private func keepingCurrent(_ change: () -> Void) {
        let current = currentEntryId
        change()
        currentIndex = current.flatMap(queueIndex(of:))
    }

    func insert(_ entry: QueueEntry, at index: Int) { keepingCurrent { entries.insert(entry, at: index) } }
    func append(_ entry: QueueEntry) { keepingCurrent { entries.append(entry) } }
    func insertNext(_ entry: QueueEntry) { insert(entry, at: (currentIndex ?? -1) + 1) }

    /// `to` is the position, before the move, that the entry goes in front of.
    func move(from: Int, to: Int) {
        keepingCurrent {
            let entry = entries.remove(at: from)
            entries.insert(entry, at: to > from ? to - 1 : to)
        }
    }

    func removeQueueEntry(at index: Int) { keepingCurrent { _ = entries.remove(at: index) } }
    func removeQueueEntry(id: AudioEntryId) { keepingCurrent { entries.removeAll { $0.entryId == id } } }

    func clearQueue() {
        entries = []
        currentIndex = nil
    }

    func playQueueEntry(at index: Int, startPaused: Bool) {
        currentIndex = index
        state = startPaused ? .paused : .playing
    }

    /// Reverses what is upcoming, so that a test knows the outcome.
    func shuffleQueue() {
        let start = (currentIndex ?? -1) + 1
        entries.replaceSubrange(start..., with: entries[start...].reversed())
    }

    func setNowPlayingMetadata(_ metadata: NowPlayingMetadata?) { nowPlayingTitle = metadata?.title }
    private(set) var nowPlayingTitle: String?

    private(set) var stereo = false
    private(set) var equalizer = false
    private(set) var gains: [Float] = []
    private var preamp: Float = 0
    private var crossfade = false
    private var crossfadeSeconds: TimeInterval = 5
    private var replayGain = ReplayGainMode.off
    private var replayGainPreamp: Float = 0

    func setStereoWidening(enabled: Bool) { stereo = enabled }
    func isStereoWideningEnabled() -> Bool { stereo }
    func setEQEnabled(_ enabled: Bool) { equalizer = enabled }
    func isEQEnabled() -> Bool { equalizer }
    func applyEQPreset(_ preset: EqualizerPreset) {}
    func applyEQCustom(gains: [Float]) { self.gains = gains }
    func setPreamp(_ gain: Float) { preamp = gain }
    func getPreamp() -> Float { preamp }
    func setCrossfadeEnabled(_ enabled: Bool) { crossfade = enabled }
    func isCrossfadeEnabled() -> Bool { crossfade }
    var crossfadeDurationRange: ClosedRange<TimeInterval> { 1...12 }
    func setCrossfadeDuration(_ duration: TimeInterval) {
        crossfadeSeconds = min(max(duration, 1), 12)
    }
    func getCrossfadeDuration() -> TimeInterval { crossfadeSeconds }
    func setReplayGainMode(_ mode: ReplayGainMode) { replayGain = mode }
    func getReplayGainMode() -> ReplayGainMode { replayGain }
    func setReplayGainPreamp(_ decibels: Float) { replayGainPreamp = decibels }
    func getReplayGainPreamp() -> Float { replayGainPreamp }
    var replayGainPreampRange: ClosedRange<Float> { -15...15 }
}
