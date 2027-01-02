//
// DatabaseManager class extension
//
// Supports consolidating the library: reads what the filename template needs and records the
// new locations of files that were moved. Tracks keep their rows, so play counts, ratings,
// playlists and favorites follow them.
//

import Foundation
import GRDB

struct ConsolidationRecord {
    let trackId: Int64
    let path: String
    let folderId: Int64
    let tags: FilenameTagValues
}

enum ConsolidationError: Error, LocalizedError {
    case rowNotUpdated(trackId: Int64, path: String)

    var errorDescription: String? {
        switch self {
        case let .rowNotUpdated(trackId, path): return "Track \(trackId) wasn't updated for \(path)"
        }
    }
}

extension DatabaseManager {
    /// Every track with the tags a filename template can use.
    func consolidationRecords() async throws -> [ConsolidationRecord] {
        try await dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, path, folder_id, title, artist, album, album_artist, composer, genre, year,
                       release_date, track_number, total_tracks, disc_number, total_discs, bpm, compilation
                FROM tracks
                WHERE source_type = 'file'
                """
            )
            return rows.map { row in
                var tags = FilenameTagValues()
                tags.title = row["title"]
                tags.artist = row["artist"]
                tags.album = row["album"]
                tags.albumArtist = row["album_artist"]
                tags.composer = row["composer"]
                tags.genre = row["genre"]
                tags.year = row["year"]
                tags.releaseDate = row["release_date"]
                tags.trackNumber = row["track_number"]
                tags.totalTracks = row["total_tracks"]
                tags.discNumber = row["disc_number"]
                tags.totalDiscs = row["total_discs"]
                tags.bpm = row["bpm"]
                let isCompilation: Bool? = row["compilation"]
                tags.compilation = isCompilation ?? false
                return ConsolidationRecord(
                    trackId: row["id"],
                    path: row["path"],
                    folderId: row["folder_id"],
                    tags: tags
                )
            }
        }
    }

    /// What consolidation has to keep clear of: the number of tracks with no file of their
    /// own to move, and the folders holding a CUE sheet in use.
    func consolidationExclusions() async throws -> (leftAlone: Int, cueFolders: Set<String>) {
        try await dbQueue.read { db in
            let leftAlone = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tracks WHERE source_type != 'file'") ?? 0
            // A CUE track's path is `<folder>/<sheet>.cue/<number>.<extension>`.
            let paths = try String.fetchAll(db, sql: "SELECT path FROM tracks WHERE source_type = 'cue'")
            let folders = paths.map { path in
                URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent()
                    .standardizedFileURL.path.lowercased()
            }
            return (leftAlone, Set(folders))
        }
    }

    /// Points tracks at the files' new locations (and library folders), all or nothing.
    func applyRelocatedPaths(_ moves: [ConsolidationJournal.Move]) async throws {
        guard !moves.isEmpty else { return }
        try await dbQueue.write { db in
            try Self.updatePaths(moves, in: db)
        }
    }

    /// Same as `applyRelocatedPaths`, for startup recovery before anything else touches the library.
    func applyRelocatedPathsSync(_ moves: [ConsolidationJournal.Move]) throws {
        guard !moves.isEmpty else { return }
        try dbQueue.write { db in
            try Self.updatePaths(moves, in: db)
        }
    }

    private static func updatePaths(_ moves: [ConsolidationJournal.Move], in db: Database) throws {
        for move in moves {
            try db.execute(
                sql: "UPDATE tracks SET path = ?, filename = ?, folder_id = ? WHERE id = ?",
                arguments: [move.destination, (move.destination as NSString).lastPathComponent, move.folderId, move.trackId]
            )
            // A row that wasn't updated would be left pointing at a file that is gone, so the
            // whole batch is refused (and its files put back) rather than recorded in part.
            guard db.changesCount == 1 else {
                throw ConsolidationError.rowNotUpdated(trackId: move.trackId, path: move.destination)
            }
        }
        try refreshFolderTrackCounts(in: db)
    }

    /// Folder counts only change when tracks switch library folders, but recounting is cheap.
    private static func refreshFolderTrackCounts(in db: Database) throws {
        try db.execute(
            sql: "UPDATE folders SET track_count = (SELECT COUNT(*) FROM tracks WHERE tracks.folder_id = folders.id)"
        )
    }
}
