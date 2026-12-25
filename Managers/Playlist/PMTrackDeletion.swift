//
// PlaylistManager class extension
//
// Keeps playback and in-memory playlists consistent after tracks are deleted from the
// library. The database rows (including playlist membership) are removed by the caller.
//

import Foundation

extension PlaylistManager {
    func forgetDeletedTracks(withIds ids: Set<Int64>) {
        func isDeleted(_ track: Track) -> Bool {
            track.trackId.map(ids.contains) ?? false
        }

        if let restored = audioPlayer?.restoredUITrack, isDeleted(restored) {
            AppCoordinator.shared?.cancelPlaybackRestoration()
            audioPlayer?.abandonSessionRestoration()
        }

        if let current = audioPlayer?.currentTrack, isDeleted(current) {
            // Stop, leaving the rest of the queue as a standby queue with no cursor.
            currentQueue.removeAll(where: isDeleted)
            currentQueueIndex = -1
            audioPlayer?.stop()
            audioPlayer?.currentTrack = nil
            audioPlayer?.queueDidClear()
        } else {
            for index in currentQueue.indices.reversed() where isDeleted(currentQueue[index]) {
                removeFromQueue(at: index)
            }
        }

        var needsCountRefresh = false
        for index in playlists.indices where playlists[index].type != .stations {
            if playlists[index].tracks.isEmpty {
                needsCountRefresh = needsCountRefresh || playlists[index].type == .regular
                continue
            }
            playlists[index].tracks.removeAll(where: isDeleted)
            playlists[index].trackCount = playlists[index].tracks.count
        }

        // Playlists that were never opened only carry a count; re-read it.
        guard needsCountRefresh, let dbManager = libraryManager?.databaseManager else { return }
        Task {
            let fresh = await Task.detached { dbManager.loadAllPlaylists() }.value
            await MainActor.run {
                for playlist in fresh where playlist.type == .regular {
                    guard let index = self.playlists.firstIndex(where: { $0.id == playlist.id }),
                          self.playlists[index].tracks.isEmpty else { continue }
                    self.playlists[index].trackCount = playlist.trackCount
                }
            }
        }
    }
}
