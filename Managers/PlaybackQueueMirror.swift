//
// PlaybackManager class extension
//
// This extension owns the engine queue mirror: Aelita's queue lives in
// `PlaylistManager`, and this keeps the engine's copy of it in step so the engine
// can advance through the queue by itself. Positions are joined by entry id
// (`mirror`), never by assuming both arrays are index-aligned.
//

import Combine
import Foundation

extension PlaybackManager {
    /// Re-primes the repeat lookahead when the mode changes mid-track. Queue edits
    /// don't need it: they mutate the engine queue, which re-primes its own pre-decode.
    func observeRepeatModeForLookahead() {
        playlistManager.$repeatMode
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.currentTrack != nil else { return }
                let state = self.audioPlayer.state
                guard state == .playing || state == .paused else { return }
                self.hydrateArtworkWindow()
                self.primeRepeatLookahead()
            }
            .store(in: &queueObservers)
    }

    // MARK: - Mirror lookups

    /// Rebuilds the mirror with a fresh entry per track.
    func rebuildQueueMirror(for tracks: [Track]) {
        mirror = tracks.map { MirroredEntry(entryId: .fresh(), track: $0) }
        unmirroredTracks = [:]
        injectedNext = nil
    }

    func mirrorEntries() -> [QueueEntry] {
        mirror.map { QueueEntry(entryId: $0.entryId, track: $0.track) }
    }

    /// The track an entry plays, whether it is a queue member or a lookahead.
    func track(forEntry entryId: AudioEntryId) -> Track? {
        mirror.first { $0.entryId == entryId }?.track ?? unmirroredTracks[entryId.id]
    }

    /// The `currentQueue` position an entry maps to, or nil if it isn't mirrored.
    func queuePosition(ofEntry entryId: AudioEntryId) -> Int? {
        mirror.firstIndex { $0.entryId == entryId }
    }

    /// The engine index holding the entry mirrored at `position`, or nil if the
    /// engine has dropped it (an unplayable entry it removed itself).
    func engineIndex(ofQueuePosition position: Int) -> Int? {
        guard mirror.indices.contains(position) else { return nil }
        return audioPlayer.queueIndex(of: mirror[position].entryId)
    }

    /// Whether a queue is currently mirrored into the engine.
    var hasMirroredQueue: Bool {
        !mirror.isEmpty
    }

    /// The queue position now playing, for a caller resyncing its cursor.
    var mirroredQueuePosition: Int? {
        currentEntryId.flatMap { queuePosition(ofEntry: $0) }
    }

    /// Whether the entry mirrored at `position` is the one loaded in the engine.
    func isCurrentQueueEntry(at position: Int) -> Bool {
        mirror.indices.contains(position) && mirror[position].entryId == currentEntryId
    }

    // MARK: - Repeat lookahead

    /// Injects the successor when repeat makes it differ from the queue's natural
    /// order: repeat-one always, repeat-all at the last entry. In every other case
    /// the queue order is already right and the engine primes it unaided.
    func primeRepeatLookahead() {
        // Every queue edit ends here, so this is also where server songs are kept up.
        syncRemoteQueue()
        prefetchNextRemoteTrack()

        guard !mirror.isEmpty, let next = playlistManager.peekNextTrack() else {
            clearInjectedNext()
            return
        }

        // A song that isn't downloaded yet would be skipped by the engine.
        guard next.index != playlistManager.currentQueueIndex + 1,
              RemoteTrackCache.isReady(next.track.playbackURL) else {
            // The engine's own successor is the right one.
            clearInjectedNext()
            return
        }

        if let injected = injectedNext, injected.standsInFor == next.index {
            return
        }

        clearInjectedNext()
        let entryId = AudioEntryId.fresh()
        injectedNext = InjectedNext(entryId: entryId, track: next.track, standsInFor: next.index)
        unmirroredTracks[entryId.id] = next.track
        audioPlayer.insertNext(QueueEntry(entryId: entryId, track: next.track))
        Logger.info("Primed repeat lookahead: \(next.track.title)")
    }

    func clearInjectedNext() {
        guard let injected = injectedNext else { return }
        audioPlayer.removeQueueEntry(id: injected.entryId)
        unmirroredTracks.removeValue(forKey: injected.entryId.id)
        injectedNext = nil
    }

    /// Folds a just-started injected entry into the mirror: it replaces the entry
    /// mirrored at `standsInFor` and moves into that slot. Both engine calls happen
    /// after the audio transition, so the boundary stays gapless.
    func absorbInjectedEntry(_ injected: InjectedNext) {
        injectedNext = nil
        unmirroredTracks.removeValue(forKey: injected.entryId.id)

        let position = injected.standsInFor
        guard mirror.indices.contains(position) else { return }

        if let displacedIndex = audioPlayer.queueIndex(of: mirror[position].entryId) {
            audioPlayer.removeQueueEntry(at: displacedIndex)
        }
        mirror[position] = MirroredEntry(entryId: injected.entryId, track: injected.track)

        // Slide it into the slot it now represents, so the engine's order still
        // matches the queue and its next pre-decode is the right track.
        if let from = audioPlayer.queueIndex(of: injected.entryId), from != position {
            audioPlayer.move(from: from, to: engineMoveDestination(from: from, to: position))
        }
    }

    /// Translates an app destination index into the pre-removal index the engine's
    /// `move` expects: it removes first, then inserts at `to - 1` for a forward move.
    private func engineMoveDestination(from: Int, to: Int) -> Int {
        to > from ? to + 1 : to
    }

    // MARK: - Following the engine

    /// Syncs app state to an engine-driven advance - the engine moved to the next
    /// entry on its own. The audio is already playing.
    func handleEngineAdvance(to entryId: AudioEntryId, track: Track) {
        // Read before the current entry is replaced below.
        let outgoingEntryId = currentEntryId
        restoredUITrack = nil
        currentTrack = track
        currentFullTrack = nil
        currentEntryId = entryId
        currentTime = 0
        isPlaying = true

        if let position = queuePosition(ofEntry: entryId) {
            playlistManager.advanceQueueIndex(to: position)
            if let outgoing = outgoingEntryId.flatMap({ queuePosition(ofEntry: $0) }) {
                playlistManager.consumeQueueEntry(at: outgoing)
            }
        }

        beginListening(to: track, entryId: entryId)
        publishNowPlayingMetadata(for: track)
        beginTrim(for: track, entryId: entryId)
        loadFullTrack(for: track)
        hydrateArtworkWindow()
        primeRepeatLookahead()
        Logger.info("Advanced to: \(track.title)")
    }

    /// Fetches the full record for pause/resume and the detail UI, discarding the
    /// result if the track changed while it was in flight.
    func loadFullTrack(for track: Track) {
        Task { [weak self] in
            guard let self else { return }
            // A file opened from outside the library has no record to fetch.
            let full = track.trackId == nil
                ? FullTrack(url: track.url)
                : try? await track.fullTrack(using: self.libraryManager.databaseManager.dbQueue)
            await MainActor.run {
                if self.currentTrack?.url == track.url { self.currentFullTrack = full }
            }
        }
    }

    /// Seats `track` as the playback subject and fires the per-track side effects.
    /// The single definition of what it means for a track to become current.
    func adoptCurrentEntry(_ entryId: AudioEntryId, track: Track, at position: Double = 0) {
        pendingPlayOnRestore = false
        restoredUITrack = nil
        restoredPosition = 0
        currentTrack = track
        currentFullTrack = nil
        currentEntryId = entryId
        currentTime = position
        beginListening(to: track, entryId: entryId, at: position)
        beginTrim(for: track, entryId: entryId, at: position)
        loadFullTrack(for: track)
        hydrateArtworkWindow()
    }

    /// Keeps cover bytes on the playing entry and its neighbours only.
    func hydrateArtworkWindow() {
        guard let currentEntryId,
              let currentPosition = queuePosition(ofEntry: currentEntryId) else { return }

        var candidates: [(entryId: AudioEntryId, trackID: Int64)] = []
        // The previous entry too, so skipping back shows its cover at once.
        let positions = Set(
            [currentPosition - 1, currentPosition, playlistManager.peekNextTrack()?.index].compactMap { $0 }
        )
        releaseArtwork(outside: positions)
        for position in positions {
            guard mirror.indices.contains(position),
                  mirror[position].track.artworkData == nil,
                  let trackID = mirror[position].track.trackId else { continue }
            candidates.append((mirror[position].entryId, trackID))
        }
        guard !candidates.isEmpty else { return }

        let databaseManager = libraryManager.databaseManager
        let ids = Array(Set(candidates.map(\.trackID)))
        Task { @MainActor [weak self, candidates] in
            let hydrated = await Task.detached(priority: .utility) {
                databaseManager.getTracksWithArtwork(byIds: ids)
            }.value
            let byID = Dictionary(uniqueKeysWithValues: hydrated.compactMap { track in
                track.trackId.map { ($0, track) }
            })

            guard let self else { return }
            for candidate in candidates {
                guard let track = byID[candidate.trackID] else { continue }
                self.installHydratedTrack(track, for: candidate.entryId)
            }
        }
    }

    private func releaseArtwork(outside positions: Set<Int>) {
        for position in mirror.indices where !positions.contains(position) {
            var track = mirror[position].track
            guard track.artworkData != nil, track.artworkReference != nil else { continue }
            track.releaseArtworkData()
            installHydratedTrack(track, for: mirror[position].entryId)
        }
    }

    /// Shows a newly added cover on the playing track and on queued tracks that share it.
    func installCover(_ data: Data, trackId: Int64, albumId: Int64?) {
        func needsCover(_ track: Track) -> Bool {
            !track.hasArtwork
                && (track.trackId == trackId || (albumId != nil && track.albumId == albumId))
        }

        for entry in mirror where needsCover(entry.track) {
            var track = entry.track
            track.setArtworkData(data)
            installHydratedTrack(track, for: entry.entryId)
        }

        // The playing track is not always part of the mirror.
        if var current = currentTrack, needsCover(current) {
            current.setArtworkData(data)
            currentTrack = current
            publishNowPlayingMetadata(for: current)
        }
    }

    private func installHydratedTrack(_ track: Track, for entryId: AudioEntryId) {
        guard let position = queuePosition(ofEntry: entryId),
              mirror[position].track.trackId == track.trackId else { return }

        mirror[position] = MirroredEntry(entryId: entryId, track: track)
        if playlistManager.currentQueue.indices.contains(position) {
            playlistManager.currentQueue[position] = track
        }

        if let injected = injectedNext, injected.standsInFor == position {
            injectedNext = InjectedNext(
                entryId: injected.entryId,
                track: track,
                standsInFor: injected.standsInFor
            )
            unmirroredTracks[injected.entryId.id] = track
        }

        guard currentEntryId == entryId else { return }
        currentTrack = track
        publishNowPlayingMetadata(for: track)
    }

    // MARK: - Queue mirroring (called by PlaylistManager)

    /// Installs the current queue in the engine and starts `index`.
    ///
    /// `resumeAt` is passed explicitly rather than read from `restoredPosition`: that
    /// field is also set by every seek, so picking it up here would resume a freshly
    /// chosen track at the position of the one before it.
    func startQueue(at index: Int, resumeAt: Double = 0) {
        let tracks = playlistManager.currentQueue
        guard tracks.indices.contains(index) else { return }

        guard let startIndex = firstPlayableIndex(in: tracks, from: index) else { return }
        if startIndex != index {
            playlistManager.advanceQueueIndex(to: startIndex)
        }
        let track = tracks[startIndex]

        rebuildQueueMirror(for: tracks)
        guard RemoteTrackCache.isReady(track.playbackURL) else {
            startAfterDownload(track, entryId: mirror[startIndex].entryId, resumeAt: resumeAt)
            return
        }
        failedDownloads = []
        adoptCurrentEntry(mirror[startIndex].entryId, track: track, at: resumeAt)
        let engine = engineEntries(startingAt: startIndex)
        beginEngineSession(
            engine.entries, startingAt: engine.start, entryId: mirror[startIndex].entryId, resumeAt: resumeAt
        )
        prefetchNextRemoteTrack()
        Logger.info("Started queue at: \(track.title)")
    }

    /// The first entry from `index` onward whose file is still on disk, searched in
    /// the order the current repeat mode would play them. Each entry is tested at
    /// most once: recursing through `playNextTrack` would spin forever on repeat-one
    /// and cycle forever on repeat-all.
    private func firstPlayableIndex(in tracks: [Track], from index: Int) -> Int? {
        // Repeat-one never moves off the chosen entry, so there is nothing to fall
        // back to; repeat-all wraps to the front, repeat-off stops at the end.
        let candidates: [Int]
        switch playlistManager.repeatMode {
        case .one:
            candidates = [index]
        case .all:
            candidates = (0..<tracks.count).map { (index + $0) % tracks.count }
        case .off:
            candidates = Array(index..<tracks.count)
        }

        for candidate in candidates {
            if tracks[candidate].isRemote
                || FileManager.default.fileExists(atPath: tracks[candidate].playbackURL.path) {
                return candidate
            }
            Logger.warning("Track file does not exist: \(tracks[candidate].url.path)")
            if candidate == index {
                NotificationManager.shared.addMessage(
                    .error, String(localized: "Cannot play '\(tracks[candidate].title)': File not found")
                )
            }
        }

        if candidates.count > 1 {
            NotificationManager.shared.addMessage(
                .error, String(localized: "No playable tracks left in the queue")
            )
        }
        return nil
    }

    /// Installs a one-entry queue for a track that isn't in `currentQueue` (a restored
    /// track before any queue exists).
    func startOffQueueTrack(_ track: Track, url: URL, resumeAt: Double) {
        let entryId = AudioEntryId.fresh()
        guard RemoteTrackCache.isReady(track.playbackURL) else {
            mirror = []
            unmirroredTracks = [entryId.id: track]
            startAfterDownload(track, entryId: entryId, resumeAt: resumeAt)
            return
        }
        mirror = []
        unmirroredTracks = [entryId.id: track]
        injectedNext = nil

        adoptCurrentEntry(entryId, track: track, at: resumeAt)
        beginEngineSession(
            [offQueueEntry(entryId, track: track, url: url)], startingAt: 0, entryId: entryId, resumeAt: resumeAt
        )
        Logger.info("Started playback: \(track.title)")
    }

    private func offQueueEntry(_ entryId: AudioEntryId, track: Track, url: URL) -> QueueEntry {
        track.segment == nil ? QueueEntry(entryId: entryId, url: url) : QueueEntry(entryId: entryId, track: track)
    }

    /// Hands the engine a queue and starts it, deferring a restore resume to the
    /// `.paused` transition the paused load produces so it can't race the async open.
    private func beginEngineSession(
        _ entries: [QueueEntry], startingAt index: Int, entryId: AudioEntryId, resumeAt: Double
    ) {
        awaitingDownload = nil
        // Every library-playback path funnels through here, so this is where a playing stream gets dropped.
        let wasStreaming = currentStation != nil
        clearStation()
        // Every source adoption, not just a station's: a restore fetch still in flight must
        // not install its track over the one starting here.
        beginSourceGeneration()
        pendingRestoreResume = resumeAt > 0 ? (entryId, resumeAt) : nil
        // A stream is stopped rather than replaced in place: the engine commits a file
        // replacement only once its async open succeeds, so an unopenable track would
        // leave the stream audible with no station left in the UI to stop it.
        //
        // Replacing a *paused* session in place hands the incoming track the outgoing
        // one's transport position; while playing, in-place keeps the switch seamless.
        if wasStreaming || (resumeAt == 0 && audioPlayer.state == .paused) {
            audioPlayer.stop()
        }
        audioPlayer.setQueue(entries, startingAt: index, startPaused: resumeAt > 0)
    }

    /// Jumps to a queue position, leaving the rest of the queue in place.
    func jumpToQueueEntry(at index: Int) {
        guard let engineIndex = engineIndex(ofQueuePosition: index) else {
            // Not mirrored (or the engine dropped it) - rebuild from the queue.
            startQueue(at: index)
            return
        }

        clearInjectedNext()
        pendingRestoreResume = nil
        adoptCurrentEntry(mirror[index].entryId, track: playlistManager.currentQueue[index])
        awaitingDownload = nil
        audioPlayer.playQueueEntry(at: engineIndex)
        syncRemoteQueue()
        prefetchNextRemoteTrack()
        Logger.info("Jumped to queue entry: \(playlistManager.currentQueue[index].title)")
    }

    func queueDidInsert(_ track: Track, at index: Int) {
        guard !mirror.isEmpty else { return }
        let entryId = AudioEntryId.fresh()
        let clamped = min(max(index, 0), mirror.count)
        mirror.insert(MirroredEntry(entryId: entryId, track: track), at: clamped)

        let entry = QueueEntry(entryId: entryId, track: track)
        // Resolve the destination through the entry that follows it, so an injected
        // lookahead between them doesn't skew the index.
        if let engineIndex = engineIndex(ofQueuePosition: clamped + 1) {
            audioPlayer.insert(entry, at: engineIndex)
        } else {
            audioPlayer.append(entry)
        }
        hydrateArtworkWindow()
        primeRepeatLookahead()
    }

    func queueDidAppend(_ track: Track) {
        queueDidInsert(track, at: mirror.count)
    }

    /// Batch form of `queueDidAppend`.
    func queueDidAppend(_ tracks: [Track]) {
        guard !mirror.isEmpty, !tracks.isEmpty else { return }
        for track in tracks {
            let entryId = AudioEntryId.fresh()
            mirror.append(MirroredEntry(entryId: entryId, track: track))
            audioPlayer.append(QueueEntry(entryId: entryId, track: track))
        }
        hydrateArtworkWindow()
        primeRepeatLookahead()
    }

    /// Mirrors a batch "play next": `removed` (positions before the edit) leave the
    /// queue, then `tracks` are inserted as one block at `position`.
    func queueDidPlayNext(_ tracks: [Track], at position: Int, removing removed: IndexSet) {
        guard !mirror.isEmpty else { return }
        // Positions shift under the lookahead, so it is primed again below.
        clearInjectedNext()
        for index in removed.reversed() where mirror.indices.contains(index) {
            audioPlayer.removeQueueEntry(id: mirror.remove(at: index).entryId)
        }

        let start = min(max(position, 0), mirror.count)
        let added = tracks.map { MirroredEntry(entryId: .fresh(), track: $0) }
        mirror.insert(contentsOf: added, at: start)

        let following = engineIndex(ofQueuePosition: start + added.count)
        for (offset, mirrored) in added.enumerated() {
            let entry = QueueEntry(entryId: mirrored.entryId, track: mirrored.track)
            if let following {
                audioPlayer.insert(entry, at: following + offset)
            } else {
                audioPlayer.append(entry)
            }
        }
        hydrateArtworkWindow()
        primeRepeatLookahead()
    }

    func queueDidRemove(at index: Int) {
        guard mirror.indices.contains(index) else { return }
        // Removing the engine's current entry would make it advance or stop; the
        // callers guard against it, so refuse rather than disturb playback.
        guard mirror[index].entryId != currentEntryId else { return }
        let entryId = mirror.remove(at: index).entryId
        audioPlayer.removeQueueEntry(id: entryId)
        hydrateArtworkWindow()
        primeRepeatLookahead()
    }

    /// Removes a played entry. Its track stays resolvable by id, because the engine's
    /// finish callback (which counts the play) may not have arrived yet.
    func queueDidConsume(at index: Int) {
        guard mirror.indices.contains(index) else { return }
        unmirroredTracks[mirror[index].entryId.id] = mirror[index].track
        queueDidRemove(at: index)
    }

    /// Turns the loaded entry into an off-queue track, so it stays on screen and can
    /// be replayed after leaving the queue.
    func detachCurrentQueueEntry() {
        clearInjectedNext()
        for entry in mirror where entry.entryId != currentEntryId {
            audioPlayer.removeQueueEntry(id: entry.entryId)
        }
        mirror = []
        if let currentEntryId, let currentTrack {
            unmirroredTracks[currentEntryId.id] = currentTrack
        }
    }

    func queueDidMove(from source: Int, to destination: Int) {
        guard mirror.indices.contains(source), mirror.indices.contains(destination) else { return }
        let entry = mirror[source]
        // Read both engine indices before mutating: afterwards the destination slot
        // holds the entry being moved.
        let from = audioPlayer.queueIndex(of: entry.entryId)
        let to = engineIndex(ofQueuePosition: destination)

        mirror.remove(at: source)
        mirror.insert(entry, at: destination)

        if let from, let to {
            audioPlayer.move(from: from, to: engineMoveDestination(from: from, to: to))
        }
        hydrateArtworkWindow()
        primeRepeatLookahead()
    }

    /// Replaces the engine's entries for a file that was rewritten, so that it reads the
    /// file's tags afresh. The playing entry is left alone.
    func reloadQueueEntries(for url: URL) {
        for position in mirror.indices where mirror[position].track.url == url {
            let old = mirror[position]
            guard old.entryId != currentEntryId,
                  let engineIndex = audioPlayer.queueIndex(of: old.entryId) else { continue }
            let entryId = AudioEntryId.fresh()
            mirror[position] = MirroredEntry(entryId: entryId, track: old.track)
            audioPlayer.removeQueueEntry(id: old.entryId)
            let entry = QueueEntry(entryId: entryId, url: url)
            if engineIndex < audioPlayer.queue.count {
                audioPlayer.insert(entry, at: engineIndex)
            } else {
                audioPlayer.append(entry)
            }
        }
        if injectedNext?.track.url == url {
            clearInjectedNext()
        }
        hydrateArtworkWindow()
        primeRepeatLookahead()
    }

    /// Drops an entry the engine discarded as undecodable. Keyed by identity and
    /// applied to the mirror and the app queue together: routing it through the
    /// index-based removal path lets either side refuse and leaves the two queues
    /// differing in membership, which every later edit assumes cannot happen.
    func dropSkippedEntry(_ entryId: AudioEntryId) {
        // Not broken, just not downloaded yet: it stays queued.
        if let position = queuePosition(ofEntry: entryId),
           !RemoteTrackCache.isReady(mirror[position].track.playbackURL) { return }

        unmirroredTracks.removeValue(forKey: entryId.id)
        if injectedNext?.entryId == entryId {
            injectedNext = nil
        }
        guard let position = queuePosition(ofEntry: entryId) else { return }
        mirror.remove(at: position)
        playlistManager.dropQueueEntry(at: position)
    }

    func queueDidClear() {
        mirror = []
        unmirroredTracks = [:]
        injectedNext = nil
        audioPlayer.clearQueue()
    }

    /// Shuffles the upcoming entries engine-side and mirrors the resulting order back
    /// into the app queue. Engine-led because it is the only reordering that must not
    /// restart the playing track. Returns nil when there is no usable mirror, leaving
    /// the caller to shuffle app-side rather than silently doing nothing.
    func shuffleUpcomingQueueEntries() -> [Track]? {
        guard !mirror.isEmpty else { return nil }

        clearInjectedNext()

        // With server songs the engine holds only part of the queue, so shuffle here and
        // let the engine's copy follow.
        if mirror.contains(where: { $0.track.isRemote }),
           let position = currentEntryId.flatMap({ queuePosition(ofEntry: $0) }) {
            mirror.replaceSubrange((position + 1)..., with: mirror[(position + 1)...].shuffled())
            // Once the caller has taken the new order.
            DispatchQueue.main.async { [weak self] in self?.primeRepeatLookahead() }
            return mirror.map(\.track)
        }

        // Verify membership BEFORE shuffling: bailing afterwards would leave the
        // engine reordered while the mirror and app queue kept their old order.
        let byId = Dictionary(uniqueKeysWithValues: mirror.map { ($0.entryId, $0) })
        guard Set(audioPlayer.queue) == Set(byId.keys) else {
            Logger.error("Engine queue diverged from the mirror; skipping shuffle")
            return nil
        }

        audioPlayer.shuffleQueue()
        let reordered = audioPlayer.queue.compactMap { byId[$0] }
        guard reordered.count == mirror.count else {
            Logger.error("Shuffle read-back dropped entries; leaving the queue order untouched")
            return nil
        }

        mirror = reordered
        return reordered.map(\.track)
    }
}
