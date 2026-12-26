//
// DatabaseManager class extension
//
// Playback history: one row per listen, kept for `PlayHistory.retentionDays`.
//

import Foundation
import GRDB

enum PlayHistory {
    static let enabledKey = "playHistoryEnabled"
    static let retentionDays = 30
    /// A track is listed once this much of it was heard, or half of a shorter one.
    static let minimumListening: TimeInterval = 30

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    static var cutoff: Date {
        Calendar.current.date(byAdding: .day, value: -retentionDays, to: Date()) ?? .distantPast
    }
}

struct PlayHistoryEntry: Identifiable {
    let id: Int64
    let trackId: Int64?
    let path: String
    let title: String
    let artist: String
    let album: String
    let playedAt: Date
    let position: Double
    let duration: Double

    /// Stopped early enough to be worth resuming.
    var isUnfinished: Bool {
        duration > 0 && position > 0 && duration - position > max(15, duration * 0.05)
    }

    var progress: Double { duration > 0 ? min(max(position / duration, 0), 1) : 0 }
}

extension Notification.Name {
    static let playHistoryDidChange = Notification.Name("PlayHistoryDidChange")
}

extension DatabaseManager {
    /// Adds the entry for one listen, or moves its position forward.
    func savePlayHistory(
        key: UUID,
        track: Track,
        playedAt: Date,
        position: Double,
        waitUntilDone: Bool
    ) {
        let arguments: StatementArguments = [
            key.uuidString, track.trackId, track.url.path, track.title, track.artist, track.album,
            playedAt, position, track.duration
        ]
        let write: @Sendable (Database) throws -> Void = { db in
            try db.execute(sql: """
                INSERT INTO play_history
                    (session_key, track_id, path, title, artist, album, played_at, position, duration)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(session_key) DO UPDATE SET position = excluded.position
                """, arguments: arguments)
            try db.execute(sql: "DELETE FROM play_history WHERE played_at < ?", arguments: [PlayHistory.cutoff])
        }
        let finished: @Sendable (Result<Void, Error>) -> Void = { result in
            if case .failure(let error) = result {
                Logger.error("Failed to save playback history: \(error)")
                return
            }
            NotificationCenter.default.post(name: .playHistoryDidChange, object: nil)
        }

        if waitUntilDone {
            finished(Result { try dbQueue.write(write) })
        } else {
            dbQueue.asyncWrite(write) { _, result in finished(result) }
        }
    }

    /// Newest first.
    func playHistory() async -> [PlayHistoryEntry] {
        do {
            return try await dbQueue.read { db in
                try Row.fetchAll(
                    db,
                    sql: "SELECT * FROM play_history WHERE played_at >= ? ORDER BY played_at DESC",
                    arguments: [PlayHistory.cutoff]
                ).map { row in
                    PlayHistoryEntry(
                        id: row["id"],
                        trackId: row["track_id"],
                        path: row["path"],
                        title: row["title"],
                        artist: row["artist"],
                        album: row["album"],
                        playedAt: row["played_at"],
                        position: row["position"],
                        duration: row["duration"]
                    )
                }
            }
        } catch {
            Logger.error("Failed to load playback history: \(error)")
            return []
        }
    }

    /// The library track behind an entry. The path finds a track that was re-added under a new ID.
    func track(for entry: PlayHistoryEntry) -> Track? {
        do {
            return try dbQueue.read { db in
                var found: Track?
                if let id = entry.trackId {
                    found = try Track.filter(Track.Columns.trackId == id).fetchOne(db)
                }
                // A deleted track's ID can be reused, so check it is still the same one.
                if found?.url.path != entry.path && found?.title != entry.title {
                    found = try Track.filter(Track.Columns.path == entry.path).fetchOne(db)
                }
                guard let found else { return nil }
                var tracks = [found]
                try populateAlbumArtworkForTracks(&tracks, db: db)
                return tracks.first
            }
        } catch {
            Logger.error("Failed to find a track from playback history: \(error)")
            return nil
        }
    }

    func prunePlayHistory() {
        deletePlayHistory(before: PlayHistory.cutoff)
    }

    func clearPlayHistory() {
        deletePlayHistory(before: .distantFuture)
    }

    private func deletePlayHistory(before date: Date) {
        do {
            try dbQueue.write { db in
                try db.execute(sql: "DELETE FROM play_history WHERE played_at < ?", arguments: [date])
            }
            NotificationCenter.default.post(name: .playHistoryDidChange, object: nil)
        } catch {
            Logger.error("Failed to delete playback history: \(error)")
        }
    }
}
