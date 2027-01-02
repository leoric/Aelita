//
// DatabaseManager class extension
//
// Albums without a cover, and storing the covers found for them.
//

import Foundation
import GRDB

extension DatabaseManager {
    struct AlbumArtworkCandidate {
        let id: Int64
        let title: String
        /// Nil when the album has no known artist, so it can't be looked up online.
        let artist: String?
        /// One of the album's tracks, for refreshing the player.
        let trackId: Int64
        /// The folders holding the album's files; empty for server-only albums.
        let folders: Set<URL>
    }

    /// Albums with no cover of their own or on any track, not looked up since `retryBefore`.
    func getAlbumsNeedingArtwork(retryBefore: Date) -> [AlbumArtworkCandidate] {
        do {
            return try dbQueue.read { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT a.id AS album_id, a.title, ar.name AS artist,
                           t.id AS track_id, t.path, t.source_type, t.source_ref
                    FROM albums a
                    JOIN tracks t ON t.album_id = a.id
                    LEFT JOIN album_artists aa
                        ON aa.album_id = a.id AND aa.role = 'primary' AND aa.position = 0
                    LEFT JOIN artists ar ON ar.id = aa.artist_id
                    WHERE a.artwork_id IS NULL
                      AND (a.cover_art_checked_at IS NULL OR a.cover_art_checked_at < ?)
                      AND NOT EXISTS (
                          SELECT 1 FROM tracks x
                          WHERE x.album_id = a.id AND x.track_artwork_id IS NOT NULL
                      )
                    ORDER BY a.id
                    """, arguments: [retryBefore])

                return Dictionary(grouping: rows) { $0["album_id"] as Int64 }
                    .sorted { $0.key < $1.key }
                    .map { albumId, tracks in
                        let folders = tracks.compactMap { row -> URL? in
                            let path: String?
                            switch row["source_type"] as String {
                            case "file": path = row["path"]
                            case "cue": path = row["source_ref"]
                            default: path = nil
                            }
                            return path.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
                        }
                        return AlbumArtworkCandidate(
                            id: albumId,
                            title: tracks[0]["title"],
                            artist: tracks[0]["artist"],
                            trackId: tracks[0]["track_id"],
                            folders: Set(folders)
                        )
                    }
            }
        } catch {
            Logger.error("Failed to get albums needing artwork: \(error)")
            return []
        }
    }

    /// Stores a cover unless the album gained one in the meantime. Returns whether it was stored.
    func storeMissingAlbumArtwork(_ data: Data, albumId: Int64, url: String?) -> Bool {
        do {
            return try dbQueue.write { db in
                let missing = Album
                    .filter(Album.Columns.id == albumId && Album.Columns.artworkId == nil)
                guard try missing.fetchCount(db) == 1 else { return false }
                if let url {
                    try missing.updateAll(db, Album.Columns.coverArtUrl.set(to: url))
                }
                try updateAlbumArtwork(albumId, artworkData: data, in: db)
                return true
            }
        } catch {
            Logger.error("Failed to store artwork for album ID \(albumId): \(error)")
            return false
        }
    }

    func markAlbumArtworkChecked(albumId: Int64) {
        do {
            try dbQueue.write { db in
                try db.execute(
                    sql: "UPDATE albums SET cover_art_checked_at = ? WHERE id = ?",
                    arguments: [Date(), albumId]
                )
            }
        } catch {
            Logger.error("Failed to mark artwork lookup for album ID \(albumId): \(error)")
        }
    }
}
