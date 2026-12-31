//
// PlaybackManager class extension
//
// Playback of virtual tracks.
//
// CUE: the engine plays the whole file; `PlaybackEngine` translates positions into the
// track's segment and `PlaybackTrim` ends it. When the next queued track carries straight
// on in the same file, the audio is left alone and only the queue moves on.
//
// Server songs: the engine drops an entry it cannot open, so it is only given entries that
// are already downloaded. The app's mirror holds the whole queue; the engine's copy stops
// short of the first song still missing after the current one.
//

import Foundation

extension PlaybackManager {
    // MARK: - CUE

    /// Moves to `next` without touching the audio. Returns false if it doesn't carry
    /// straight on from the current track, and must be started the ordinary way.
    func advanceContiguously(to next: (track: Track, index: Int)) -> Bool {
        guard let playing = currentEntryId,
              let from = queuePosition(ofEntry: playing),
              next.index == from + 1, mirror.indices.contains(next.index),
              mirror[next.index].track.url == next.track.url,
              let outgoing = currentTrack, outgoing.isContinued(by: next.track),
              audioPlayer.currentEntryId == playing else { return false }

        clearInjectedNext()
        // The two rows swap entry ids: the entry that is playing now stands for the next
        // track, and the one never started stands for the finished one.
        let spare = mirror[next.index].entryId
        mirror[from] = MirroredEntry(entryId: spare, track: mirror[from].track)
        mirror[next.index] = MirroredEntry(entryId: playing, track: next.track)
        if let playingIndex = audioPlayer.queueIndex(of: playing),
           let spareIndex = audioPlayer.queueIndex(of: spare), spareIndex > playingIndex {
            audioPlayer.move(from: spareIndex, to: playingIndex)
        }
        audioPlayer.setSegment(next.track.segment, for: playing)
        audioPlayer.setSegment(outgoing.segment, for: spare)

        // From here it is an ordinary advance away from the spare entry.
        currentEntryId = spare
        handleEngineAdvance(to: playing, track: next.track)
        return true
    }

    // MARK: - Server songs

    private var mirrorsRemoteTracks: Bool {
        mirror.contains { $0.track.isRemote }
    }

    private func isReady(_ entry: MirroredEntry) -> Bool {
        RemoteTrackCache.isReady(entry.track.playbackURL)
    }

    /// The entries the engine may be given when `index` is current, and where it then sits.
    func engineEntries(startingAt index: Int) -> (entries: [QueueEntry], start: Int) {
        guard mirrorsRemoteTracks else { return (mirrorEntries(), index) }
        let before = mirror[..<index].filter(isReady)
        let after = mirror[(index + 1)...].prefix(while: isReady)
        let entries = (before + [mirror[index]] + after).map { QueueEntry(entryId: $0.entryId, track: $0.track) }
        return (entries, before.count)
    }

    /// Brings the engine's queue back in line after a queue edit or a finished download.
    func syncRemoteQueue() {
        guard awaitingDownload == nil, mirrorsRemoteTracks,
              let currentEntryId, let position = queuePosition(ofEntry: currentEntryId) else { return }

        let wanted = engineEntries(startingAt: position)
        let ids = Set(mirror.map(\.entryId))
        let present = audioPlayer.queue.filter(ids.contains)
        let wantedIds = wanted.entries.map(\.entryId)

        if present == Array(wantedIds.prefix(present.count)) {
            wanted.entries.dropFirst(present.count).forEach(audioPlayer.append)
            return
        }
        for id in present where id != currentEntryId {
            audioPlayer.removeQueueEntry(id: id)
        }
        for (index, entry) in wanted.entries.enumerated() where index != wanted.start {
            if index < wanted.start {
                audioPlayer.insert(entry, at: index)
            } else {
                audioPlayer.append(entry)
            }
        }
    }

    /// Downloads the song that plays after the current one.
    func prefetchNextRemoteTrack() {
        guard let position = currentEntryId.flatMap({ queuePosition(ofEntry: $0) }) else { return }
        var upcoming: [Track] = []
        if mirror.indices.contains(position + 1) { upcoming.append(mirror[position + 1].track) }
        if let next = playlistManager.peekNextTrack()?.track { upcoming.append(next) }
        let current = Set([currentTrack?.playbackURL].compactMap { $0 })

        for track in upcoming where track.isRemote {
            let url = track.playbackURL
            guard !RemoteTrackCache.isReady(url), !failedDownloads.contains(url),
                  pendingPrefetches.insert(url).inserted else { continue }
            Task { @MainActor [weak self] in
                do {
                    try await RemoteTrackCache.shared.fetch(url, keeping: current)
                    self?.pendingPrefetches.remove(url)
                    self?.primeRepeatLookahead()
                } catch {
                    self?.pendingPrefetches.remove(url)
                    // Not retried until playback is started again, or this would loop.
                    self?.failedDownloads.insert(url)
                    Logger.error("Failed to download '\(track.title)': \(error)")
                }
            }
        }
    }

    /// Downloads the current song, then starts it.
    func startAfterDownload(_ track: Track, entryId: AudioEntryId, resumeAt: Double) {
        clearStation()
        let generation = beginSourceGeneration()
        pendingRestoreResume = nil
        failedDownloads = []
        audioPlayer.stop()
        adoptCurrentEntry(entryId, track: track, at: resumeAt)
        awaitingDownload = entryId
        // After the engine's own "stopped" callbacks, which are queued behind this call.
        DispatchQueue.main.async { [weak self] in
            guard self?.awaitingDownload == entryId else { return }
            self?.isPlaying = true
            self?.isBuffering = true
        }

        Task { @MainActor [weak self] in
            let failure: Error?
            do {
                try await RemoteTrackCache.shared.fetch(track.playbackURL, keeping: [track.playbackURL])
                failure = nil
            } catch {
                failure = error
            }
            // Superseded if something else was started, or playback was paused or stopped.
            guard let self, self.awaitingDownload == entryId, self.sourceGeneration == generation else { return }
            self.awaitingDownload = nil
            self.isBuffering = false

            if let failure {
                self.isPlaying = false
                Logger.error("Failed to download '\(track.title)': \(failure)")
                NotificationManager.shared.addMessage(
                    .error,
                    String(localized: "Cannot play '\(track.title)': \(failure.localizedDescription)")
                )
            } else if let position = self.queuePosition(ofEntry: entryId) {
                self.startQueue(at: position, resumeAt: resumeAt)
            } else {
                self.startOffQueueTrack(track, url: track.playbackURL, resumeAt: resumeAt)
            }
        }
    }
}
