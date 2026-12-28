import Foundation
import GRDB
import Testing
@testable import Aelita

// MARK: - Serial execution

/// Parent of every suite that touches process-wide state: `ArtistParser`'s lookup tables and
/// `UserDefaults` (`hideDuplicateTracks`). Swift Testing runs suites in parallel by default;
/// nesting them here makes them run one at a time, recursively, so they cannot see each other's
/// changes. Pure value-type suites do not need it.
@Suite(.serialized)
enum SharedState {}

// MARK: - Track builder

/// A `Track` with sensible defaults; only what a test cares about needs to be passed.
func makeTrack(
    title: String = "Song",
    artist: String = "Artist",
    album: String = "Album",
    albumArtist: String? = nil,
    composer: String = "Composer",
    genre: String = "Genre",
    year: String = "2000",
    albumId: Int64? = nil,
    trackNumber: Int? = nil,
    discNumber: Int? = nil,
    duration: Double = 180
) -> Track {
    var track = Track(url: URL(fileURLWithPath: "/tmp/aelita-tests/\(UUID().uuidString)/\(title).mp3"))
    track.title = title
    track.artist = artist
    track.album = album
    track.albumArtist = albumArtist
    track.composer = composer
    track.genre = genre
    track.year = year
    track.albumId = albumId
    track.trackNumber = trackNumber
    track.discNumber = discNumber
    track.duration = duration
    return track
}

// MARK: - UserDefaults

/// `hideDuplicateTracks` is read straight from `UserDefaults.standard` by the queries, so tests
/// that depend on it set it for the duration of the body and put back whatever was there.
enum HideDuplicatesSetting {
    static let key = "hideDuplicateTracks"

    static func with<T>(_ hide: Bool, _ body: () throws -> T) rethrows -> T {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defaults.set(hide, forKey: key)
        defer {
            if let previous {
                defaults.set(previous, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        return try body()
    }

    static func withAsync<T>(_ hide: Bool, _ body: () async throws -> T) async rethrows -> T {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defaults.set(hide, forKey: key)
        defer {
            if let previous {
                defaults.set(previous, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        return try await body()
    }
}

// MARK: - In-memory library

/// A throwaway library backed by an in-memory SQLite database, built with the app's real schema
/// and migrations. Rows are inserted with plain SQL so the fixtures do not depend on the model
/// layer that the tests are exercising.
struct TestLibrary {
    let manager: DatabaseManager
    let folderId: Int64

    var queue: any DatabaseWriter { manager.dbQueue }

    init() throws {
        let manager = try DatabaseManager(dbQueue: DatabaseQueue())
        let folderId = try manager.dbQueue.write { db -> Int64 in
            try db.execute(
                sql: """
                    INSERT INTO folders (name, path, track_count, date_added, date_updated)
                    VALUES (?, ?, 0, ?, ?)
                    """,
                arguments: ["Music", "/Music", Date(), Date()]
            )
            return db.lastInsertedRowID
        }
        self.manager = manager
        self.folderId = folderId
    }

    @discardableResult
    func addAlbum(_ title: String, totalTracks: Int?) throws -> Int64 {
        try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO albums (title, normalized_title, sort_title, total_tracks, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                arguments: [title, Album.normalizeTitle(title), title, totalTracks, Date(), Date()]
            )
            return db.lastInsertedRowID
        }
    }

    @discardableResult
    func addTrack(
        _ title: String,
        album: String = "Unknown Album",
        albumId: Int64? = nil,
        artist: String = "Artist",
        albumArtist: String? = nil,
        genre: String = "Rock",
        year: String = "2000",
        isDuplicate: Bool = false,
        trackNumber: Int? = nil
    ) throws -> Int64 {
        let path = "/Music/\(UUID().uuidString)/\(title).mp3"
        return try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO tracks (
                        folder_id, album_id, path, filename, title, artist, album, composer, genre, year,
                        duration, format, date_added, is_duplicate, album_artist, track_number
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    folderId, albumId, path, "\(title).mp3", title, artist, album, "Composer", genre, year,
                    180.0, "mp3", Date(), isDuplicate, albumArtist, trackNumber
                ]
            )
            return db.lastInsertedRowID
        }
    }

    /// Two different albums that share a title (artist A: 2 tracks, artist B: 1 track) plus one
    /// unrelated album, which is the shape that triggered the "same name" selection bug.
    func seedGreatestHits() throws -> GreatestHits {
        let hitsA = try addAlbum("Greatest Hits", totalTracks: 2)
        let hitsB = try addAlbum("Greatest Hits", totalTracks: 1)
        let other = try addAlbum("Other Album", totalTracks: 1)

        try addTrack("A One", album: "Greatest Hits", albumId: hitsA, artist: "Artist A", albumArtist: "Artist A", trackNumber: 1)
        try addTrack("A Two", album: "Greatest Hits", albumId: hitsA, artist: "Artist A", albumArtist: "Artist A", trackNumber: 2)
        try addTrack("B One", album: "Greatest Hits", albumId: hitsB, artist: "Artist B", albumArtist: "Artist B", trackNumber: 1)
        try addTrack("C One", album: "Other Album", albumId: other, artist: "Artist C", albumArtist: "Artist C", trackNumber: 1)

        return GreatestHits(hitsA: hitsA, hitsB: hitsB, other: other)
    }

    struct GreatestHits {
        let hitsA: Int64
        let hitsB: Int64
        let other: Int64
    }
}
