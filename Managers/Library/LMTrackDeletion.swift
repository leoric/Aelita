//
// LibraryManager class extension
//
// Deleting tracks from the library, optionally moving their files to the Bin.
//

import Foundation

extension LibraryManager {
    @MainActor
    func deleteTracks(_ tracks: [Track], mode: TrackDeletionMode) async {
        var seen = Set<Int64>()
        let targets = tracks.filter { track in
            guard let trackId = track.trackId else { return false }
            return seen.insert(trackId).inserted
        }
        guard !targets.isEmpty else { return }

        var removable = targets
        var failedCount = 0
        var keptCount = 0
        if mode == .moveToBin {
            let outcome = await Task.detached(priority: .userInitiated) {
                Self.moveFilesToBin(targets)
            }.value
            removable = outcome.removable
            failedCount = outcome.failedCount
            keptCount = outcome.keptCount
        }

        if !removable.isEmpty {
            let ids = Set(removable.compactMap(\.trackId))
            do {
                try await databaseManager.cleanupAfterTrackRemoval(removable)
            } catch {
                Logger.error("Failed to delete \(ids.count) track(s) from the database: \(error)")
                NotificationManager.shared.addMessage(.error, String(localized: "Couldn't delete the tracks"))
                return
            }
            await applyRemoval(of: removable, ids: ids)
        }

        if failedCount > 0 {
            NotificationManager.shared.addMessage(
                .error,
                String(localized: "Couldn't move \(failedCount) files to the Bin; those tracks were kept")
            )
        }
        if !removable.isEmpty {
            let message = removable.count == 1
                ? String(localized: "Deleted 1 track")
                : String(localized: "Deleted \(removable.count) tracks")
            NotificationManager.shared.addMessage(.info, message)
        }
        if keptCount > 0 {
            NotificationManager.shared.addMessage(
                .info,
                String(localized: "Kept \(keptCount) CUE or server tracks: Move to Bin doesn't apply to them")
            )
        }
    }

    /// Files already missing count as removed: there is nothing left to keep.
    nonisolated private static func moveFilesToBin(
        _ tracks: [Track]
    ) -> (removable: [Track], failedCount: Int, keptCount: Int) {
        var removable: [Track] = []
        var failed = 0
        var kept = 0
        for track in tracks {
            // A virtual track has no file of its own to bin; it stays.
            guard track.isWritable else {
                kept += 1
                continue
            }
            guard FileManager.default.fileExists(atPath: track.url.path) else {
                removable.append(track)
                continue
            }
            do {
                try FileManager.default.trashItem(at: track.url, resultingItemURL: nil)
                removable.append(track)
            } catch {
                Logger.error("Failed to move \(track.url.path) to the Bin: \(error)")
                failed += 1
            }
        }
        return (removable, failed, kept)
    }

    @MainActor
    private func applyRemoval(of removed: [Track], ids: Set<Int64>) async {
        // Playback and playlists first, so nothing keeps pointing at a deleted row.
        AppCoordinator.shared?.playlistManager.forgetDeletedTracks(withIds: ids)

        tracks.removeAll { $0.trackId.map(ids.contains) ?? false }
        searchResults.removeAll { $0.trackId.map(ids.contains) ?? false }
        discoverTracks.removeAll { $0.trackId.map(ids.contains) ?? false }

        let affectedFolders = Set(removed.compactMap(\.folderId))
        for folder in folders where folder.id.map(affectedFolders.contains) ?? false {
            try? await databaseManager.updateFolderTrackCount(folder)
        }

        NotificationCenter.default.post(
            name: .tracksRemovedFromLibrary,
            object: nil,
            userInfo: ["trackIds": ids]
        )
        scheduleLibraryReload(delay: 0)
        NotificationCenter.default.post(name: .libraryDataDidChange, object: nil)
        await reresolveStickyDiscoverSections()
        await reloadDiscoverRecentlyPlayed()
    }
}
