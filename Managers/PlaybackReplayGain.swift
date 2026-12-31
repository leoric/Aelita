//
// PlaybackManager class extension
//
// Writes ReplayGain into upcoming library tracks that lack it, before they play. The
// engine reads gain from the file when it opens it, so a tagged file's queue entry is
// replaced to make the engine open it again.
//

import Combine
import Foundation

enum ReplayGainGeneration {
    static let key = "generateReplayGain"

    /// How many upcoming tracks are prepared, so that one skip still lands on a tagged file.
    static let lookahead = 2

    /// The next track's file is left alone when the current one ends sooner than this
    /// (plus any crossfade), as the engine may already be using it.
    static let transitionMargin: TimeInterval = 10

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: key) }
}

extension PlaybackManager {
    func observeQueueForReplayGain() {
        Publishers.MergeMany(
            playlistManager.$currentQueue.map { _ in () }.eraseToAnyPublisher(),
            playlistManager.$currentQueueIndex.map { _ in () }.eraseToAnyPublisher(),
            playlistManager.$repeatMode.map { _ in () }.eraseToAnyPublisher(),
            $currentTrack.map { _ in () }.eraseToAnyPublisher(),
            // The setting being switched on.
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .map { _ in () }.eraseToAnyPublisher()
        )
        .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
        .sink { [weak self] in
            MainActor.assumeIsolated { self?.scheduleReplayGain() }
        }
        .store(in: &queueObservers)
    }

    /// Starts working through the upcoming tracks, unless that is already under way.
    @MainActor
    private func scheduleReplayGain() {
        guard replayGainTask == nil, ReplayGainGeneration.isEnabled else { return }
        replayGainTask = Task { @MainActor [weak self] in
            // Tracks too close to playing to be touched in this run.
            var deferred = Set<String>()
            while ReplayGainGeneration.isEnabled, let track = self?.nextReplayGainCandidate(excluding: deferred) {
                if await self?.generateReplayGain(for: track) == false {
                    deferred.insert(track.url.path)
                }
            }
            self?.replayGainTask = nil
        }
    }

    /// The queue positions following the current one, in the order they will play.
    func upcomingQueuePositions() -> [Int] {
        guard currentStation == nil, currentTrack != nil,
              var position = playlistManager.peekNextTrack()?.index else { return [] }
        var positions: [Int] = []
        let count = playlistManager.currentQueue.count
        while positions.count < ReplayGainGeneration.lookahead, position < count, !positions.contains(position) {
            positions.append(position)
            position += 1
            if position == count, playlistManager.repeatMode == .all { position = 0 }
        }
        return positions
    }

    func nextReplayGainCandidate(excluding deferred: Set<String>) -> Track? {
        upcomingQueuePositions()
            .map { playlistManager.currentQueue[$0] }
            .first { track in
                let path = track.url.path
                // Library tracks only, and never the file that is playing.
                return track.trackId != nil && track.url != currentTrack?.url
                    && track.isWritable && TagWriter.supports(url: track.url)
                    && !replayGainHandled.contains(path) && !deferred.contains(path)
            }
    }

    /// Returns false if the track should be tried again later.
    @MainActor
    private func generateReplayGain(for track: Track) async -> Bool {
        let url = track.url
        do {
            if try await CrescendoMetadataReader.hasTrackReplayGain(url: url) {
                replayGainHandled.insert(url.path)
                return true
            }

            let tags = try await Task.detached(priority: .utility) {
                try LoudnessAnalyzer.analyze(url: url)
            }.value

            // The queue and the playback position may have moved during the analysis.
            guard ReplayGainGeneration.isEnabled, mayRewrite(url) else { return false }

            try await libraryManager.databaseManager.fileSync.writeReplayGain(tags, to: url)
            replayGainHandled.insert(url.path)
            reloadQueueEntries(for: url)
            Logger.info("Wrote ReplayGain \(tags.trackGain) to \(url.lastPathComponent)")
        } catch {
            // Not retried until the app is restarted.
            replayGainHandled.insert(url.path)
            Logger.warning("Could not add ReplayGain to \(url.lastPathComponent): \(error.localizedDescription)")
        }
        return true
    }

    func mayRewrite(_ url: URL) -> Bool {
        guard url != currentTrack?.url else { return false }
        guard let next = playlistManager.peekNextTrack(), next.track.url == url else { return true }

        let duration = audioPlayer.duration
        guard duration > 0 else { return false }
        let end = activeTrim?.trim.end ?? duration
        let remaining = (end - audioPlayer.currentPlaybackProgress) / max(Double(playbackRate), 0.1)
        let crossfade = isCrossfadeEnabled() ? getCrossfadeDuration() : 0
        return remaining > ReplayGainGeneration.transitionMargin + crossfade
    }
}
