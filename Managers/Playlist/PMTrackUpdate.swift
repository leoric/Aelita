//
// PlaylistManager class extension
//
// This extension contains methods for updating individual tracks based on user
// interaction events like marking as favorite, play count, last played, etc.
// The methods internally also use DatabaseManager methods to work with database.
//

import Foundation
import GRDB

extension PlaylistManager {
    func reconcileRelocatedTracks() {
        var trackIds = Set(currentQueue.compactMap(\.trackId))
        if let currentTrackId = audioPlayer?.currentTrack?.trackId {
            trackIds.insert(currentTrackId)
        }
        guard !trackIds.isEmpty else { return }

        let relocatedTracks = libraryManager?.databaseManager.getTracks(byIds: Array(trackIds)) ?? []
        let tracksById = Dictionary(uniqueKeysWithValues: relocatedTracks.compactMap { track in
            track.trackId.map { ($0, track) }
        })
        for index in currentQueue.indices {
            guard let trackId = currentQueue[index].trackId,
                  let relocatedTrack = tracksById[trackId] else { continue }
            // Rows from the database carry no artwork; keep what the queue already loaded.
            currentQueue[index] = relocatedTrack.carryingArtwork(from: currentQueue[index])
        }

        if let trackId = audioPlayer?.currentTrack?.trackId,
           let relocatedTrack = tracksById[trackId] {
            audioPlayer?.currentTrack = audioPlayer?.currentTrack.map { relocatedTrack.carryingArtwork(from: $0) }
                ?? relocatedTrack
        }
    }

    func updateTrackFavoriteStatus(track: Track, isFavorite: Bool) async {
        guard let trackId = track.trackId else {
            Logger.error("Cannot update favorite - track has no database ID")
            return
        }

        let updatedTrack = track.withFavoriteStatus(isFavorite)

        do {
            if let dbManager = libraryManager?.databaseManager {
                try await dbManager.fileSync.change(.favorite(isFavorite), trackId: trackId)

                Logger.info("Updated favorite status for track: \(track.title) to \(isFavorite)")
                
                await handleTrackPropertyUpdate(updatedTrack)
                
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .trackFavoriteStatusChanged,
                        object: nil,
                        userInfo: ["track": updatedTrack]
                    )
                }
                
                if let favoritesIndex = playlists.firstIndex(where: {
                    $0.name == DefaultPlaylists.favorites && $0.type == .smart
                }) {
                    Task.detached(priority: .background) { [weak self] in
                        guard let self = self else { return }
                        await self.loadSmartPlaylistTracks(self.playlists[favoritesIndex])
                    }
                }
            }
        } catch {
            Logger.error("Failed to update favorite status: \(error)")
        }
    }

    /// Set (1-5) or clear (nil) the rating of one or more tracks, in the database and, for
    /// if enabled, in the file's tags. See `LibraryManager.setRating`.
    func setRating(_ rating: Int?, for tracks: [Track]) {
        libraryManager?.setRating(rating, for: tracks)
    }

    func setRating(_ rating: Int?, for track: Track) {
        setRating(rating, for: [track])
    }

    /// Database side of `setRating`.
    func updateTrackRatings(_ rating: Int?, for tracks: [Track]) async {
        for track in tracks {
            await updateTrackRating(track: track, rating: rating)
        }
    }

    func updateTrackRating(track: Track, rating: Int?) async {
        guard let trackId = track.trackId else {
            Logger.error("Cannot update rating - track has no database ID")
            return
        }
        if let rating, !(1...5).contains(rating) {
            Logger.error("Ignoring out-of-range rating: \(rating)")
            return
        }
        guard let dbManager = libraryManager?.databaseManager else { return }

        let updatedTrack = track.withRating(rating)

        do {
            try await dbManager.fileSync.change(.rating(rating ?? 0), trackId: trackId)
            Logger.info("Updated rating for track: \(track.title) to \(rating.map(String.init) ?? "none")")

            await handleTrackPropertyUpdate(updatedTrack)

            await MainActor.run {
                NotificationCenter.default.post(
                    name: .trackRatingChanged,
                    object: nil,
                    userInfo: ["track": updatedTrack]
                )
            }

            updateSmartPlaylistCounts()

            // Auto-updating smart playlists that filter on rating may gain or lose this track.
            let ratingPlaylists = playlists.filter {
                $0.type == .smart
                    && ($0.smartCriteria?.autoUpdate ?? true)
                    && ($0.smartCriteria?.references(field: "rating") ?? false)
            }
            for playlist in ratingPlaylists {
                await loadSmartPlaylistTracks(playlist)
            }
        } catch {
            Logger.error("Failed to update rating: \(error)")
        }
    }

    /// Add or remove a track from any playlist (handles both regular and smart playlists)
    func updateTrackInPlaylist(track: Track, playlist: Playlist, add: Bool) {
        Task {
            do {
                guard libraryManager?.databaseManager != nil else { return }

                // Handle smart playlists differently
                if playlist.type == .smart {
                    // For smart playlists, we update the track property that controls membership
                    if playlist.name == DefaultPlaylists.favorites && !playlist.isUserEditable {
                        // Update favorite status
                        await updateTrackFavoriteStatus(track: track, isFavorite: add)
                    }
                    // Other smart playlists are read-only
                    return
                }

                // For regular playlists, add/remove from playlist
                if add {
                    await addTrackToRegularPlaylist(track: track, playlistID: playlist.id)
                } else {
                    await removeTrackFromRegularPlaylist(track: track, playlistID: playlist.id)
                }
            }
        }
    }

    /// Update play count for a track
    func incrementPlayCount(for track: Track) {
        Task {
            guard let trackId = track.trackId else {
                Logger.error("Cannot update play count - track has no database ID")
                return
            }
            
            guard let dbManager = libraryManager?.databaseManager else {
                Logger.error("Cannot update play count - no database manager")
                return
            }

            do {
                let stats = try await dbManager.fileSync.change(.played(Date()), trackId: trackId)
                let newPlayCount = stats?.playCount ?? track.playCount + 1

                Logger.info("Incremented play count for track: \(track.title) (now: \(newPlayCount))")

                // The rows held by lists, playlists and the queue are copies made before this
                // play; bring them up to date so they agree with the database (and with the
                // info panel, which reads it directly).
                await MainActor.run {
                    var userInfo: [String: Any] = ["trackId": trackId]
                    if let stats {
                        self.applyPlayStats(stats, toTrackId: trackId)
                        userInfo["playCount"] = stats.playCount
                        if let lastPlayed = stats.lastPlayed { userInfo["lastPlayed"] = lastPlayed }
                    }
                    // Lets listening-history-derived views know their contents are stale.
                    NotificationCenter.default.post(
                        name: .trackPlayCountUpdated,
                        object: nil,
                        userInfo: userInfo
                    )
                }

                updateSmartPlaylistCounts()

                // A play changes "play count" and "last played", so auto-updating smart
                // playlists that filter or sort on either may gain or lose this track.
                // Counts alone are not enough: a loaded playlist keeps showing its old rows.
                let historyPlaylists = playlists.filter { playlist in
                    guard playlist.type == .smart,
                          let criteria = playlist.smartCriteria,
                          criteria.autoUpdate else { return false }
                    if !playlist.isUserEditable,
                       playlist.name == DefaultPlaylists.mostPlayed
                        || playlist.name == DefaultPlaylists.recentlyPlayed {
                        return true
                    }
                    return criteria.references(field: "playCount")
                        || criteria.references(field: "lastPlayedDate")
                }
                for playlist in historyPlaylists {
                    await loadSmartPlaylistTracks(playlist)
                }
            } catch {
                Logger.error("Failed to update play count: \(error)")
            }
        }
    }

    /// Writes a play's new statistics into every in-memory copy of the track.
    @MainActor
    func applyPlayStats(_ stats: LibraryStats, toTrackId trackId: Int64) {
        // Assign back only where the track occurs, so the @Published lists don't publish
        // a change for every play.
        func patch(_ tracks: inout [Track]) {
            guard tracks.contains(where: { $0.trackId == trackId }) else { return }
            for index in tracks.indices where tracks[index].trackId == trackId {
                tracks[index].playCount = stats.playCount
                tracks[index].lastPlayedDate = stats.lastPlayed ?? tracks[index].lastPlayedDate
            }
        }

        patch(&currentQueue)
        if var current = audioPlayer?.currentTrack, current.trackId == trackId {
            current.playCount = stats.playCount
            current.lastPlayedDate = stats.lastPlayed ?? current.lastPlayedDate
            audioPlayer?.currentTrack = current
        }
        for index in playlists.indices where playlists[index].type != .stations {
            patch(&playlists[index].tracks)
        }
        if let library = libraryManager {
            patch(&library.tracks)
            patch(&library.searchResults)
            patch(&library.discoverTracks)
        }
    }

    /// Handle track property updates to refresh smart playlists and other dependent data
    internal func handleTrackPropertyUpdate(_ track: Track) async {
        // Update current queue if the track is in it
        await MainActor.run {
            if let queueIndex = self.currentQueue.firstIndex(where: { $0.trackId == track.trackId }) {
                self.currentQueue[queueIndex] = track
            }
        }

        // Update current track if it's the one being updated
        if let currentTrack = audioPlayer?.currentTrack, currentTrack.trackId == track.trackId {
            await MainActor.run {
                self.audioPlayer?.currentTrack = track
            }
        }
    }
}
