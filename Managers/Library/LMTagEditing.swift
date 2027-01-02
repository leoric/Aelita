//
// LibraryManager class extension
//
// Writes user tag edits into audio files and brings the library back in sync.
// Which formats can be edited is decided by `TagWriter`.
//
// Editing one track and editing many go through the same function. The UI is updated
// first, from a prediction of what the files will say, and persisting follows in the
// background. A batch is all or nothing: the originals of every touched frame are kept in
// memory, and if anything fails the files already written are put back and the UI is
// re-read from the database. The same snapshots back a single level of undo.
//

import Foundation

struct TagEditResult {
    var updatedCount = 0
    var skippedCount = 0
    var errorMessage: String?

    var succeeded: Bool { errorMessage == nil }
}

extension LibraryManager {
    static func canEditTags(_ track: Track) -> Bool {
        track.isWritable && TagWriter.supports(url: track.url)
    }

    // MARK: - Tag edits

    /// Accepts a tag edit: the UI shows the result at once and the work of persisting it
    /// continues in the background, one edit after another.
    ///
    /// In order: the Track Info panel, Now Playing, the track lists and selection (all in
    /// one main-thread pass, with no I/O), then the files, then the database (re-imported
    /// from the files, so its relationships are built exactly as a scan would), then the
    /// entity lists. If persisting fails, the files are put back and the UI is re-read from
    /// the database, with an error message.
    @discardableResult
    func applyTagEdit(_ edit: TagEdit, to tracks: [Track]) async -> TagEditResult {
        var result = TagEditResult()
        let editable = tracks.filter(Self.canEditTags)
        result.skippedCount = tracks.count - editable.count
        guard !edit.isEmpty, !editable.isEmpty else {
            await reportTagEdit(result)
            return result
        }

        let ids = Set(editable.compactMap(\.trackId))
        let originals = await MainActor.run { self.showTagEdit(edit, trackIds: ids, fallback: editable) }
        result.updatedCount = editable.count
        await reportTagEdit(result)

        await enqueueTagWork { [self] in
            var written: [TagUndoState.Entry] = []
            do {
                written = try await databaseManager.fileSync.writeTags(edit, to: editable)
                try await databaseManager.reimportTracks(editable)
                await reconcileAfterTagWork(trackIds: ids)

                // Undo shows the tracks as they were before, not as they were handed in.
                let entries = written.map { entry in
                    TagUndoState.Entry(
                        track: entry.track.trackId.flatMap { originals[$0] } ?? entry.track,
                        snapshot: entry.snapshot
                    )
                }
                await MainActor.run { self.lastTagEdit = TagUndoState(entries: entries) }
            } catch {
                Logger.error("Tag edit failed: \(error)")
                await failTagWork(error, writtenFiles: written, trackIds: ids)
            }
        }
        return result
    }

    /// Reverts the last tag edit. There is a single level of undo and no redo.
    @discardableResult
    func undoLastTagEdit() async -> TagEditResult {
        var result = TagEditResult()
        guard let state = lastTagEdit else { return result }

        let tracks = state.entries.map(\.track)
        let ids = Set(tracks.compactMap(\.trackId))
        await MainActor.run {
            self.lastTagEdit = nil
            self.show(originals: tracks)
        }
        result.updatedCount = tracks.count

        await enqueueTagWork { [self] in
            do {
                try await databaseManager.fileSync.restoreTags(state.entries)
                try await databaseManager.reimportTracks(tracks)
                await reconcileAfterTagWork(trackIds: ids)
                // The panel was showing the edited values.
                await MainActor.run {
                    NotificationCenter.default.post(name: .trackTagsReloadNeeded, object: nil)
                }
            } catch {
                Logger.error("Undo of tag edit failed: \(error)")
                await failTagWork(error, writtenFiles: [], trackIds: ids)
            }
        }
        return result
    }

    // MARK: - Ratings

    /// Sets (1-5) or clears (nil) the rating of tracks, through `MetadataSyncService`.
    func setRating(_ rating: Int?, for tracks: [Track]) {
        guard let playlistManager = AppCoordinator.shared?.playlistManager else { return }
        Task {
            await playlistManager.updateTrackRatings(rating, for: tracks)
        }
    }

    // MARK: - Statistics

    /// Writes the selected metadata into the files and reports how it went.
    @MainActor
    func forceWriteStatistics(options: MetadataCopyOptions = MetadataCopyOptions()) {
        guard !isWritingStatistics else { return }
        isWritingStatistics = true
        statisticsWriteStatus = ""
        NotificationManager.shared.startActivity(String(localized: "Copying metadata to files…"))

        Task {
            var outcome: LibraryRefreshOutcome?
            defer {
                isWritingStatistics = false
                // Set once the progress popup is gone, so that the row's flash is visible.
                lastStatisticsWriteOutcome = outcome
                NotificationManager.shared.stopActivity()
            }
            do {
                let result = try await databaseManager.fileSync.forceWriteStats(options: options) { current, total in
                    Task { @MainActor in
                        self.statisticsWriteStatus = String(localized: "\(current) of \(total)")
                        NotificationManager.shared.updateActivityProgress(current: current, total: total)
                    }
                }
                guard let result else { return }
                outcome = LibraryRefreshOutcome(hadErrors: result.failed > 0 || result.artworkFailed > 0)
                if !result.changedIds.isEmpty {
                    await showStoredStatistics(trackIds: result.changedIds)
                }
                if options.copiesStats {
                    NotificationManager.shared.addMessage(
                        .info,
                        String(localized: "Updated statistics in \(result.written) files")
                    )
                }
                if options.artwork {
                    reportArtworkCopy(result, to: options.destination)
                }
                if result.skipped > 0 {
                    NotificationManager.shared.addMessage(
                        .info,
                        String(localized: "Skipped \(result.skipped) tracks: their format can't be edited")
                    )
                }
                if result.failed > 0 {
                    NotificationManager.shared.addMessage(
                        .error,
                        String(localized: "Could not write statistics of \(result.failed) tracks")
                    )
                }
            } catch {
                Logger.error("Copying metadata to files failed: \(error)")
                outcome = LibraryRefreshOutcome(hadErrors: true)
                NotificationManager.shared.addMessage(
                    .error,
                    String(localized: "Could not copy metadata: \(error.localizedDescription)")
                )
            }
        }
    }

    @MainActor
    private func reportArtworkCopy(
        _ result: MetadataSyncService.ForceWriteResult,
        to destination: MetadataCopyOptions.ArtworkDestination
    ) {
        let written = destination == .albumFolder
            ? String(localized: "Saved cover.jpg in \(result.artworkWritten) folders")
            : String(localized: "Added artwork to \(result.artworkWritten) files")
        NotificationManager.shared.addMessage(.info, written)

        if result.artworkKept > 0 {
            NotificationManager.shared.addMessage(
                .info, String(localized: "Left existing artwork in place: \(result.artworkKept)")
            )
        }
        if result.mixedFolders > 0 {
            NotificationManager.shared.addMessage(
                .info,
                String(localized: "Skipped \(result.mixedFolders) folders whose tracks have different covers")
            )
        }
        if result.artworkSkipped > 0 {
            NotificationManager.shared.addMessage(
                .info,
                String(localized: "Skipped artwork of \(result.artworkSkipped) tracks: their format can't be edited")
            )
        }
        if result.artworkFailed > 0 {
            NotificationManager.shared.addMessage(
                .error, String(localized: "Could not copy artwork: \(result.artworkFailed) failures")
            )
        }
    }

    /// Brings the lists in line with statistics that were taken over from files.
    private func showStoredStatistics(trackIds: [Int64]) async {
        let loaded = await Task.detached {
            trackIds.chunked(into: 500).flatMap { self.databaseManager.getTracks(byIds: $0) }
        }.value
        let byId = Dictionary(loaded.compactMap { track in track.trackId.map { ($0, track) } }) { first, _ in first }

        await MainActor.run {
            if let playbackManager = AppCoordinator.shared?.playbackManager,
               var current = playbackManager.currentTrack,
               let id = current.trackId, let stored = byId[id] {
                current.adoptDatabaseFields(from: stored)
                playbackManager.currentTrack = current
            }

            replaceTracks(Set(byId.keys)) { old in
                guard let id = old.trackId, let stored = byId[id] else { return old }
                var track = old
                track.adoptDatabaseFields(from: stored)
                return track.renewed()
            }
        }
        await refreshAfterTagEdit()
    }

    // MARK: - Background work

    /// Runs `work` after every earlier tag edit has finished persisting.
    @MainActor
    private func enqueueTagWork(_ work: @escaping () async -> Void) {
        let previous = tagEditTail
        tagEditTail = Task {
            await previous?.value
            await work()
        }
    }

    /// Puts the files back, re-reads the database and shows what is really there.
    private func failTagWork(_ error: Error, writtenFiles: [TagUndoState.Entry], trackIds: Set<Int64>) async {
        if !writtenFiles.isEmpty {
            do {
                try await databaseManager.fileSync.restoreTags(writtenFiles)
                try await databaseManager.reimportTracks(writtenFiles.map(\.track))
            } catch {
                Logger.error("Rolling back tag edit failed: \(error)")
            }
        }
        await syncListsWithDatabase(trackIds: trackIds)
        await MainActor.run {
            NotificationCenter.default.post(name: .trackTagsReloadNeeded, object: nil)
        }
        await reportTagEdit(TagEditResult(errorMessage: error.localizedDescription))
    }

    /// The database is up to date: bring the lists in line with it and refresh the views
    /// that are derived from the whole library.
    private func reconcileAfterTagWork(trackIds: Set<Int64>) async {
        await syncListsWithDatabase(trackIds: trackIds)
        await refreshAfterTagEdit()
    }

    // MARK: - In-memory lists

    /// Step one of an edit, all on the main thread and without I/O. Returns the tracks as
    /// they were, keyed by database id.
    @MainActor
    private func showTagEdit(_ edit: TagEdit, trackIds: Set<Int64>, fallback: [Track]) -> [Int64: Track] {
        let playbackManager = AppCoordinator.shared?.playbackManager

        // 1. The Track Info panel.
        NotificationCenter.default.post(
            name: .trackTagsEdited,
            object: nil,
            userInfo: ["edit": edit, "trackIds": Array(trackIds)]
        )

        // 2. Now Playing.
        if let playbackManager, let current = playbackManager.currentTrack,
           let id = current.trackId, trackIds.contains(id) {
            let updated = current.applying(edit)
            playbackManager.currentTrack = updated
            playbackManager.currentFullTrack = playbackManager.currentFullTrack?.applying(edit)
            playbackManager.publishNowPlayingMetadata(for: updated)
        }

        // 3. Track lists and selection.
        var originals: [Int64: Track] = [:]
        replaceTracks(trackIds) { old in
            if let id = old.trackId, originals[id] == nil { originals[id] = old }
            return old.applying(edit).renewed()
        }
        for track in fallback {
            if let id = track.trackId, originals[id] == nil { originals[id] = track }
        }
        return originals
    }

    /// The same for an undo, which knows the earlier tracks rather than an edit.
    @MainActor
    private func show(originals: [Track]) {
        let byId = Dictionary(originals.compactMap { track in track.trackId.map { ($0, track) } }) { first, _ in first }
        let playbackManager = AppCoordinator.shared?.playbackManager

        if let playbackManager, let current = playbackManager.currentTrack,
           let id = current.trackId, let original = byId[id] {
            var updated = current
            updated.adoptDatabaseFields(from: original)
            playbackManager.currentTrack = updated
            playbackManager.publishNowPlayingMetadata(for: updated)
        }

        replaceTracks(Set(byId.keys)) { old in
            guard let id = old.trackId, let original = byId[id] else { return old }
            var track = old
            track.adoptDatabaseFields(from: original)
            return track.renewed()
        }
    }

    /// Replaces every copy of the given tracks in the library, search results, discover,
    /// playlists and the play queue, then tells the views which `Track.id` became which,
    /// so a table can keep its selection.
    @MainActor
    @discardableResult
    private func replaceTracks(_ trackIds: Set<Int64>, _ transform: (Track) -> Track) -> [UUID: UUID] {
        var identityMap: [UUID: UUID] = [:]
        var replacements: [Track] = []

        func replace(in list: inout [Track]) {
            for index in list.indices {
                guard let id = list[index].trackId, trackIds.contains(id) else { continue }
                let old = list[index]
                let new = transform(old)
                guard new != old else { continue }
                list[index] = new
                if new.id != old.id { identityMap[old.id] = new.id }
                replacements.append(new)
            }
        }

        replace(in: &tracks)
        replace(in: &searchResults)
        replace(in: &discoverTracks)
        if let playlistManager = AppCoordinator.shared?.playlistManager {
            for index in playlistManager.playlists.indices {
                var list = playlistManager.playlists[index].tracks
                let before = replacements.count
                replace(in: &list)
                if replacements.count != before {
                    playlistManager.playlists[index].tracks = list
                }
            }
            replace(in: &playlistManager.currentQueue)
        }

        guard !replacements.isEmpty else { return identityMap }
        NotificationCenter.default.post(
            name: .tracksReplaced,
            object: nil,
            userInfo: ["tracks": replacements, "identityMap": identityMap]
        )
        return identityMap
    }

    /// Re-reads the given tracks from the database. A row whose visible tags already match
    /// is only completed in place (album id, ...); one that differs is swapped for the
    /// database's version.
    private func syncListsWithDatabase(trackIds: Set<Int64>) async {
        let loaded = await Task.detached { self.databaseManager.getTracks(byIds: Array(trackIds)) }.value
        let byId = Dictionary(loaded.compactMap { track in track.trackId.map { ($0, track) } }) { first, _ in first }

        await MainActor.run {
            let playbackManager = AppCoordinator.shared?.playbackManager
            if let playbackManager, var current = playbackManager.currentTrack,
               let id = current.trackId, let stored = byId[id], current.tagFields != stored.tagFields {
                current.adoptDatabaseFields(from: stored)
                playbackManager.currentTrack = current
                playbackManager.publishNowPlayingMetadata(for: current)
            }

            replaceTracks(trackIds) { old in
                guard let id = old.trackId, let stored = byId[id] else { return old }
                var track = old
                track.adoptDatabaseFields(from: stored)
                return old.tagFields == stored.tagFields ? track : track.renewed()
            }
        }
    }

    // MARK: - Refresh

    /// Views derived from the whole library: lists, entities, search, smart playlists.
    @MainActor
    private func refreshAfterTagEdit() async {
        refreshLibraryCategories()
        updateTotalCounts()
        if entitiesLoaded {
            await refreshEntitiesAsync(updateCounts: false)
        }
        updateSearchResults()

        if let playlistManager = AppCoordinator.shared?.playlistManager {
            // Not `reconcileRelocatedTracks()`: it swaps the whole queue and the playing track
            // for database rows without artwork. The edited tracks were already updated in
            // place by `syncListsWithDatabase`, keeping their artwork.
            playlistManager.updateSmartPlaylists()
        }

        NotificationCenter.default.post(name: .libraryDataDidChange, object: nil)
    }

    @MainActor
    private func reportTagEdit(_ result: TagEditResult) {
        if let message = result.errorMessage {
            NotificationManager.shared.addMessage(
                .error,
                String(localized: "Could not edit tags: \(message)")
            )
        }
        if result.skippedCount > 0 {
            NotificationManager.shared.addMessage(
                .info,
                String(localized: "Skipped \(result.skippedCount) tracks: their format can't be edited")
            )
        }
    }
}
