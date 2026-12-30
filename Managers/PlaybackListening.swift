//
// PlaybackManager class extension
//
// Follows how much of the current track is heard, for scrobbling and play counts.
//

import Foundation

extension PlaybackManager {
    /// Remembers across a relaunch that the current track has already been counted.
    private static let countedTrackKey = "countedPlayTrackId"

    /// Called whenever a library track starts, or resumes under a new engine entry.
    func beginListening(to track: Track, entryId: AudioEntryId, at position: TimeInterval = 0) {
        // A reload of the same track mid-way carries on, so it can't be submitted twice.
        if position > 0, let session = listenSession, session.track.url == track.url {
            listenSession = session.moved(to: entryId)
            if session.isPlayCounted { countedEntryIds.insert(entryId) }
        } else {
            let wasCounted = position > 0 && track.trackId != nil
                && UserDefaults.standard.object(forKey: Self.countedTrackKey) as? Int64 == track.trackId
            let history = position > 0 ? storedHistoryEntry(for: track) : nil
            newListen(of: track, entryId: entryId)
            if let history {
                listenSession?.continueHistory(key: history.key, startedAt: history.playedAt)
            }
            if wasCounted { markCounted(track, entryId: entryId) }
        }
        scrobbleManager?.trackStarted(track)
    }

    func newListen(of track: Track, entryId: AudioEntryId) {
        savePlayHistory(force: true)
        forgetHistoryEntry()
        listenSession = ListenSession(track: track, entryId: entryId)
        countedEntryIds.remove(entryId)
        UserDefaults.standard.removeObject(forKey: Self.countedTrackKey)
    }

    private func markCounted(_ track: Track, entryId: AudioEntryId) {
        listenSession?.markPlayCounted()
        countedEntryIds.insert(entryId)
        UserDefaults.standard.set(track.trackId, forKey: Self.countedTrackKey)
    }

    /// A track reaching its end counts as a play, unless it was already counted early.
    func countPlayAtEnd(of track: Track, entryId: AudioEntryId) {
        if countedEntryIds.remove(entryId) == nil {
            playlistManager.incrementPlayCount(for: track)
        }
        // A finished play must not mark the next one after a relaunch.
        if listenSession?.entryId == entryId {
            UserDefaults.standard.removeObject(forKey: Self.countedTrackKey)
            forgetHistoryEntry()
        }
    }

    /// Driven by the progress timer while a library track plays.
    func sampleListening(at position: TimeInterval) {
        // The engine can still be on the previous entry right after a change of track.
        guard var session = listenSession, audioPlayer.currentEntryId == session.entryId else { return }
        session.sample(position: position, at: Date(), rate: Double(playbackRate))

        let trim = activeTrim?.entryId == session.entryId ? activeTrim?.trim : nil
        let length = trim?.playDuration(of: session.track.duration) ?? session.track.duration
        if session.claimSubmission(length: length), let startedAt = session.startedAt {
            scrobbleManager?.trackListened(session.track, startedAt: startedAt)
        }
        let countsNow = PlayCountRule.current().map { session.claimPlayCount(length: length, rule: $0) } ?? false
        listenSession = session
        if countsNow {
            markCounted(session.track, entryId: session.entryId)
            playlistManager.incrementPlayCount(for: session.track)
        }
        savePlayHistory()
    }
}
