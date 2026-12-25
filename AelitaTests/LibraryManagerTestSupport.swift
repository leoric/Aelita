import Foundation
import GRDB
import Testing
@testable import Aelita

// Helpers for tests that drive `LibraryManager` against an in-memory library. Everything here is
// synchronous, so it is safe to call from `async` tests (calling `queue.read`/`queue.write`
// directly from one picks GRDB's async overloads). Names carry a `lib` prefix so they can never
// collide with the private helpers other test files define on `TestLibrary`.

extension TestLibrary {
    /// A library manager over this library's database that starts no background work.
    func libraryManager() -> LibraryManager {
        LibraryManager(databaseManager: manager)
    }

    func libExec(_ sql: String, _ arguments: StatementArguments = StatementArguments()) throws {
        try queue.write { db in try db.execute(sql: sql, arguments: arguments) }
    }

    func libInt(_ sql: String) throws -> Int {
        try queue.read { db in try Int.fetchOne(db, sql: sql) ?? 0 }
    }

    /// The library as a new install leaves it, minus the pins it is seeded with.
    func libClearPins() throws {
        try libExec("DELETE FROM pinned_items")
    }

    /// The artist with this name, created when it does not exist yet.
    @discardableResult
    func libArtist(_ name: String) throws -> Int64 {
        try queue.write { db in
            if let existing = try Int64.fetchOne(db, sql: "SELECT id FROM artists WHERE name = ?", arguments: [name]) {
                return existing
            }
            try db.execute(
                sql: "INSERT INTO artists (name, normalized_name, created_at, updated_at) VALUES (?, ?, ?, ?)",
                arguments: [name, name.lowercased(), Date(), Date()]
            )
            return db.lastInsertedRowID
        }
    }

    func libLinkTrack(_ trackId: Int64, toArtist artistId: Int64) throws {
        try libExec(
            "INSERT INTO track_artists (track_id, artist_id, role, position) VALUES (?, ?, 'artist', 0)",
            [trackId, artistId]
        )
    }

    func libLinkAlbum(_ albumId: Int64, toPrimaryArtist artistId: Int64) throws {
        try libExec(
            "INSERT INTO album_artists (album_id, artist_id, role, position) VALUES (?, ?, 'primary', 0)",
            [albumId, artistId]
        )
    }

    /// An album of `trackCount` tracks, all by `artist`, linked the way a scan links them.
    @discardableResult
    func libSeedAlbum(
        _ title: String,
        artist: String,
        trackCount: Int,
        genre: String = "Rock",
        year: String = "2000"
    ) throws -> (albumId: Int64, trackIds: [Int64], artistId: Int64) {
        let albumId = try addAlbum(title, totalTracks: trackCount)
        let artistId = try libArtist(artist)
        try libLinkAlbum(albumId, toPrimaryArtist: artistId)
        var trackIds: [Int64] = []
        for index in 0..<trackCount {
            let id = try addTrack(
                "\(title) \(index)",
                album: title,
                albumId: albumId,
                artist: artist,
                albumArtist: artist,
                genre: genre,
                year: year,
                trackNumber: index + 1
            )
            try libLinkTrack(id, toArtist: artistId)
            trackIds.append(id)
        }
        return (albumId, trackIds, artistId)
    }

    /// A track row at an exact path, for tests that care where a file lives.
    @discardableResult
    func libInsertTrack(path: String, folderId: Int64? = nil) throws -> Int64 {
        let folder = folderId ?? self.folderId
        return try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO tracks (
                        folder_id, path, filename, title, artist, album, composer, genre, year,
                        duration, format, date_added, is_duplicate
                    ) VALUES (?, ?, ?, 'Title', 'Artist', 'Album', 'Composer', 'Genre', '2000', 180.0, 'mp3', ?, 0)
                    """,
                arguments: [folder, path, URL(fileURLWithPath: path).lastPathComponent, Date()]
            )
            return db.lastInsertedRowID
        }
    }
}

/// Polls until `condition` holds or the timeout passes, for work the manager starts in a `Task`.
@discardableResult
func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

/// The title of a menu item, when it is a button.
func menuTitle(_ item: ContextMenuItem) -> String? {
    if case .button(let title, _, _, _) = item { return title }
    return nil
}

/// Presses a menu button the way the UI does.
func press(_ item: ContextMenuItem) {
    if case .button(_, _, _, let action) = item { action() }
}
