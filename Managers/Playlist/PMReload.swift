//
// PlaylistManager class extension
//
// Forced re-read of a playlist's tracks from the database.
//

import Foundation

extension PlaylistManager {
    /// Re-reads the playlist's tracks even though they are already loaded, so an open
    /// detail view shows what is in the database now. Station collections are untouched:
    /// they follow the radio manager.
    @MainActor
    func reloadPlaylistTracks(id playlistId: UUID) {
        guard let playlist = playlists.first(where: { $0.id == playlistId }) else { return }

        switch playlist.type {
        case .smart:
            Task { await loadSmartPlaylistTracks(playlist) }
        case .regular:
            guard let dbManager = libraryManager?.databaseManager else { return }
            let tracks = dbManager.loadTracksForPlaylist(playlistId)
            if let index = playlists.firstIndex(where: { $0.id == playlistId }) {
                playlists[index].tracks = tracks
                playlists[index].trackCount = tracks.count
            }
        default:
            break
        }
    }
}
