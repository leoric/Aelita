//
// PlaybackManager class extension
//
// Soft trim. The engine has no per-entry start or end points, so they are applied here:
// seek once when a track starts from the top, and move on when playback reaches the
// stop time.
//

import Combine
import Foundation
import GRDB

struct ActiveTrim {
    let entryId: AudioEntryId
    let trackId: Int64
    var trim = TrackTrim()
    var isLoaded = false
    /// The track started from the top and hasn't been moved to its start time yet.
    var needsStartSeek: Bool
    /// Where a restored or reloaded track resumes, if not from the top.
    var resumeAt: TimeInterval?
    /// The listener went past the stop time on purpose, so the track plays out.
    var ignoresEnd = false
    /// The engine may report the old position briefly after a seek.
    var settlesAt = Date.distantPast
}

extension PlaybackManager {
    /// Where "restart this track" goes.
    var trimmedStart: TimeInterval {
        activeTrim?.trim.start ?? 0
    }

    func observeTrimEdits() {
        // A track restored at launch is shown before the engine has an entry for it, so
        // the progress bar's trim follows `currentTrack`, not `activeTrim`.
        $currentTrack
            .map { $0?.trackId }
            .removeDuplicates()
            .sink { [weak self] trackId in self?.showTrim(of: trackId, isNewTrack: true) }
            .store(in: &queueObservers)

        NotificationCenter.default.publisher(for: .trackTrimChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self, let trackId = notification.userInfo?["trackId"] as? Int64 else { return }
                if trackId == self.currentTrack?.trackId { self.showTrim(of: trackId, isNewTrack: false) }
                if trackId == self.activeTrim?.trackId { self.loadTrim() }
            }
            .store(in: &queueObservers)
    }

    /// Publishes the trim of the shown track for the progress bar.
    func showTrim(of trackId: Int64?, isNewTrack: Bool) {
        // Never show the previous track's trim on the next one.
        if isNewTrack, !currentTrim.isEmpty { currentTrim = TrackTrim() }
        guard let trackId else { return }
        Task { [weak self] in
            // Held only while the lookup runs. A `let` can be used from `MainActor.run`
            // below; the weak `var` itself can't.
            guard let self, let trim = await self.storedTrim(of: trackId) else { return }
            await MainActor.run {
                guard self.currentTrack?.trackId == trackId, self.currentTrim != trim else { return }
                self.currentTrim = trim
            }
        }
    }

    private func storedTrim(of trackId: Int64) async -> TrackTrim? {
        try? await libraryManager.databaseManager.dbQueue.read { db -> TrackTrim in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT start_ms, end_ms FROM tracks WHERE id = ?", arguments: [trackId]
            ) else { return TrackTrim() }
            return TrackTrim(startMs: row["start_ms"], endMs: row["end_ms"])
        }
    }

    /// Called whenever an entry becomes current.
    func beginTrim(for track: Track, entryId: AudioEntryId, at position: TimeInterval = 0) {
        clearTrim()
        guard let trackId = track.trackId else { return }
        activeTrim = ActiveTrim(
            entryId: entryId, trackId: trackId,
            needsStartSeek: position == 0, resumeAt: position > 0 ? position : nil
        )
        loadTrim()
    }

    func clearTrim() {
        trimWork?.cancel()
        trimWork = nil
        activeTrim = nil
    }

    func noteSeekForTrim(to time: TimeInterval) {
        // Change a copy: assigning to `activeTrim?.x` while reading `activeTrim` on the right
        // is an exclusivity violation, which traps at runtime.
        guard var active = activeTrim else { return }
        active.needsStartSeek = false
        active.resumeAt = nil
        active.ignoresEnd = active.trim.end.map { time >= $0 } ?? false
        active.settlesAt = Date().addingTimeInterval(0.25)
        activeTrim = active
        scheduleTrimCheck(after: 0.25)
    }

    private func loadTrim() {
        guard let active = activeTrim else { return }
        Task { [weak self] in
            guard let self, let trim = await self.storedTrim(of: active.trackId) else { return }
            await MainActor.run {
                guard self.activeTrim?.entryId == active.entryId else { return }
                // An edit of the playing track must not make it jump to its new start.
                if self.activeTrim?.isLoaded == true {
                    self.activeTrim?.needsStartSeek = false
                } else if let resume = self.activeTrim?.resumeAt, let start = trim.start, resume < start {
                    self.activeTrim?.needsStartSeek = true
                }
                // Resumed or edited while already past the stop time: don't cut it off.
                let position = self.activeTrim?.needsStartSeek == true ? 0 : self.actualCurrentTime
                self.activeTrim?.ignoresEnd = trim.end.map { position >= $0 } ?? false
                self.activeTrim?.trim = trim
                self.activeTrim?.isLoaded = true
                self.checkTrim()
            }
        }
    }

    private func scheduleTrimCheck(after delay: TimeInterval) {
        trimWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.checkTrim() }
        trimWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Applies the trim to the playing position and schedules the next look. Untrimmed
    /// tracks schedule nothing.
    func checkTrim() {
        guard let active = activeTrim, active.isLoaded,
              active.entryId == currentEntryId, currentStation == nil else { return }
        let segment = audioPlayer.segment(of: active.entryId)
        guard !active.trim.isEmpty || segment != nil else { return }

        // Not moving. Starting to play checks again at once.
        guard audioPlayer.state == .playing else {
            scheduleTrimCheck(after: 0.5)
            return
        }
        // Not this entry's position yet: still loading, restoring or seeking.
        guard audioPlayer.currentEntryId == active.entryId, audioPlayer.duration > 0,
              pendingRestoreResume == nil, Date() >= active.settlesAt else {
            scheduleTrimCheck(after: 0.05)
            return
        }

        // However it got there, a CUE track must not play what precedes it.
        if audioPlayer.isBeforeSegment {
            seekTo(time: active.trim.start ?? 0)
            return
        }
        let position = audioPlayer.currentPlaybackProgress

        if active.needsStartSeek {
            activeTrim?.needsStartSeek = false
            if let start = active.trim.start, position < start, start < audioPlayer.duration {
                seekTo(time: start)
                return
            }
        }

        // A stop time at or past the real end is left to the normal end of file, which
        // keeps the join with the next track gapless.
        // A segment that stops before the end of its file has to be stopped here too.
        let trimEnd = active.ignoresEnd ? nil : active.trim.end.flatMap { $0 < audioPlayer.duration - 0.05 ? $0 : nil }
        guard let end = trimEnd ?? (segment?.endMs != nil ? audioPlayer.duration : nil), end > 0 else {
            scheduleTrimCheck(after: 0.5)
            return
        }

        if position >= end {
            finishAtTrimEnd(reachedSegmentEnd: trimEnd == nil)
        } else {
            scheduleTrimCheck(after: min(max((end - position) / Double(playbackRate), 0.01), 0.5))
        }
    }

    /// Reaching the stop time counts as finishing the track.
    private func finishAtTrimEnd(reachedSegmentEnd: Bool) {
        guard let track = currentTrack else { return }
        let start = trimmedStart

        if let currentEntryId { countPlayAtEnd(of: track, entryId: currentEntryId) }

        let next = hasMirroredQueue ? playlistManager.peekNextTrack() : nil
        guard let next else {
            // End of the queue: stop, ready to play this track again.
            seekTo(time: start)
            audioPlayer.pause()
            isPlaying = false
            // Pressing play again is a new listen.
            if let currentEntryId { newListen(of: track, entryId: currentEntryId) }
            playlistManager.consumeFinalQueueEntry()
            return
        }

        if next.index == playlistManager.currentQueueIndex {
            // Repeat one.
            seekTo(time: start)
            if let currentEntryId { beginListening(to: track, entryId: currentEntryId) }
        } else if !(reachedSegmentEnd && advanceContiguously(to: next)) {
            clearTrim()
            playlistManager.playNextTrack()
        }
    }
}
