import Foundation
import GRDB
import Testing
@testable import Aelita

private extension TestLibrary {
    /// Synchronous database access. Inside an `async` test, calling `queue.read`/`queue.write`
    /// directly picks GRDB's async overloads, which need `await` and `Sendable` closures.
    func dbRead<T>(_ body: (Database) throws -> T) throws -> T { try queue.read(body) }
    func dbWrite<T>(_ body: (Database) throws -> T) throws -> T { try queue.write(body) }

    /// A fresh library minus the pins and playlists a new database is seeded with, so tests
    /// see only the rows they create.
    static func withoutSeededData() throws -> TestLibrary {
        let library = try TestLibrary()
        try library.dbWrite { db in
            try db.execute(sql: "DELETE FROM pinned_items")
            try db.execute(sql: "DELETE FROM playlists")
        }
        return library
    }
}

// Cleanup deletes rows, so these tests check both halves: what must go, and what must stay.
extension SharedState {
    @Suite("Database cleanup")
    struct DatabaseCleanupTests {
        // MARK: - Helpers

        private func count(_ library: TestLibrary, _ table: String, where clause: String = "1") throws -> Int {
            try library.dbRead { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE \(clause)") ?? 0
            }
        }

        @discardableResult
        private func addArtist(_ library: TestLibrary, _ name: String) throws -> Int64 {
            try library.dbWrite { db in
                try db.execute(
                    sql: """
                        INSERT INTO artists (name, normalized_name, created_at, updated_at)
                        VALUES (?, ?, ?, ?)
                        """,
                    arguments: [name, name.lowercased(), Date(), Date()]
                )
                return db.lastInsertedRowID
            }
        }

        @discardableResult
        private func addGenre(_ library: TestLibrary, _ name: String) throws -> Int64 {
            try library.dbWrite { db in
                try db.execute(sql: "INSERT INTO genres (name) VALUES (?)", arguments: [name])
                return db.lastInsertedRowID
            }
        }

        private func link(_ library: TestLibrary, track: Int64, artist: Int64) throws {
            try library.dbWrite { db in
                try db.execute(
                    sql: "INSERT INTO track_artists (track_id, artist_id, role, position) VALUES (?, ?, 'artist', 0)",
                    arguments: [track, artist]
                )
            }
        }

        private func link(_ library: TestLibrary, track: Int64, genre: Int64) throws {
            try library.dbWrite { db in
                try db.execute(sql: "INSERT INTO track_genres (track_id, genre_id) VALUES (?, ?)", arguments: [track, genre])
            }
        }

        private func link(_ library: TestLibrary, album: Int64, artist: Int64) throws {
            try library.dbWrite { db in
                try db.execute(
                    sql: "INSERT INTO album_artists (album_id, artist_id, role, position) VALUES (?, ?, 'primary', 0)",
                    arguments: [album, artist]
                )
            }
        }

        private func addPin(
            _ library: TestLibrary,
            name: String,
            type: String = "library",
            artistId: Int64? = nil,
            albumId: Int64? = nil,
            playlistId: String? = nil
        ) throws {
            try library.dbWrite { db in
                try db.execute(
                    sql: """
                        INSERT INTO pinned_items (item_type, artist_id, album_id, playlist_id, display_name, sort_order, date_added)
                        VALUES (?, ?, ?, ?, ?, 0, ?)
                        """,
                    arguments: [type, artistId, albumId, playlistId, name, Date()]
                )
            }
        }

        private func addPlaylist(_ library: TestLibrary, id: String) throws {
            try library.dbWrite { db in
                try db.execute(
                    sql: """
                        INSERT INTO playlists (id, name, type, is_user_editable, is_content_editable, date_created, date_modified, sort_order)
                        VALUES (?, ?, 'regular', 1, 1, ?, ?, 0)
                        """,
                    arguments: [id, "Playlist \(id)", Date(), Date()]
                )
            }
        }

        private func addArtwork(_ library: TestLibrary, bytes: [UInt8]) throws -> Int64 {
            try library.dbWrite { db in
                let data = Data(bytes)
                try db.execute(
                    sql: "INSERT INTO artwork (hash, data) VALUES (?, ?)",
                    arguments: [ArtworkStore.hash(of: data), data]
                )
                return db.lastInsertedRowID
            }
        }

        /// Inserts rows that violate foreign keys, which the schema normally prevents, to stand in for
        /// the orphans an interrupted write or an older version of the app could leave behind.
        private func insertWithoutForeignKeys(_ library: TestLibrary, _ statements: [(String, StatementArguments)]) throws {
            try library.queue.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA foreign_keys = OFF")
                defer { try? db.execute(sql: "PRAGMA foreign_keys = ON") }
                for (sql, arguments) in statements {
                    try db.execute(sql: sql, arguments: arguments)
                }
            }
        }

        // MARK: - Full cleanup

        @Test("an album with no tracks is removed and one with tracks is kept")
        func orphanAlbums() async throws {
            let library = try TestLibrary.withoutSeededData()
            let used = try library.addAlbum("Used", totalTracks: 1)
            try library.addAlbum("Empty", totalTracks: 0)
            try library.addTrack("Song", album: "Used", albumId: used)

            try await library.manager.cleanupOrphanedData()

            #expect(try count(library, "albums") == 1)
            #expect(try count(library, "albums", where: "id = \(used)") == 1)
            #expect(try count(library, "tracks") == 1)
        }

        @Test("artists survive only while a track or an album still references them")
        func orphanArtists() async throws {
            let library = try TestLibrary.withoutSeededData()
            let album = try library.addAlbum("Album", totalTracks: 1)
            let track = try library.addTrack("Song", album: "Album", albumId: album)
            let onTrack = try addArtist(library, "On Track")
            let onAlbum = try addArtist(library, "On Album")
            let orphan = try addArtist(library, "Nobody")
            try link(library, track: track, artist: onTrack)
            try link(library, album: album, artist: onAlbum)

            try await library.manager.cleanupOrphanedData()

            #expect(try count(library, "artists", where: "id = \(onTrack)") == 1)
            #expect(try count(library, "artists", where: "id = \(onAlbum)") == 1)
            #expect(try count(library, "artists", where: "id = \(orphan)") == 0)
        }

        @Test("an artist known only through a deleted album goes too, because albums are cleaned first")
        func artistOfDeletedAlbum() async throws {
            let library = try TestLibrary.withoutSeededData()
            let emptyAlbum = try library.addAlbum("Empty", totalTracks: 0)
            let artist = try addArtist(library, "Album Only")
            try link(library, album: emptyAlbum, artist: artist)

            try await library.manager.cleanupOrphanedData()

            #expect(try count(library, "albums") == 0)
            #expect(try count(library, "artists") == 0)
            #expect(try count(library, "album_artists") == 0)
        }

        @Test("genres with no track are removed and used genres are kept")
        func orphanGenres() async throws {
            let library = try TestLibrary.withoutSeededData()
            let track = try library.addTrack("Song")
            let used = try addGenre(library, "Used")
            let unused = try addGenre(library, "Unused")
            try link(library, track: track, genre: used)

            try await library.manager.cleanupOrphanedData()

            #expect(try count(library, "genres", where: "id = \(used)") == 1)
            #expect(try count(library, "genres", where: "id = \(unused)") == 0)
        }

        @Test("junction rows that point at deleted tracks or albums are removed, valid ones stay")
        func orphanJunctionRows() async throws {
            let library = try TestLibrary.withoutSeededData()
            let album = try library.addAlbum("Album", totalTracks: 1)
            let track = try library.addTrack("Song", album: "Album", albumId: album)
            let artist = try addArtist(library, "Artist")
            let genre = try addGenre(library, "Genre")
            try link(library, track: track, artist: artist)
            try link(library, track: track, genre: genre)
            try link(library, album: album, artist: artist)
            try addPlaylist(library, id: "P1")
            try library.dbWrite { db in
                try db.execute(
                    sql: "INSERT INTO playlist_tracks (playlist_id, track_id, position, date_added) VALUES ('P1', ?, 0, ?)",
                    arguments: [track, Date()]
                )
            }

            try insertWithoutForeignKeys(library, [
                ("INSERT INTO track_artists (track_id, artist_id, role, position) VALUES (9999, ?, 'artist', 0)", [artist]),
                ("INSERT INTO track_genres (track_id, genre_id) VALUES (9999, ?)", [genre]),
                ("INSERT INTO album_artists (album_id, artist_id, role, position) VALUES (9999, ?, 'primary', 0)", [artist]),
                ("INSERT INTO playlist_tracks (playlist_id, track_id, position, date_added) VALUES ('P1', 9999, 1, ?)", [Date()])
            ])
            #expect(try count(library, "track_artists") == 2)

            try await library.manager.cleanupOrphanedData()

            #expect(try count(library, "track_artists") == 1)
            #expect(try count(library, "track_artists", where: "track_id = \(track)") == 1)
            #expect(try count(library, "track_genres") == 1)
            #expect(try count(library, "album_artists") == 1)
            #expect(try count(library, "album_artists", where: "album_id = \(album)") == 1)
            #expect(try count(library, "playlist_tracks") == 1)
            #expect(try count(library, "playlist_tracks", where: "track_id = \(track)") == 1)
        }

        @Test("pins to deleted artists, albums or playlists are removed; valid and library-wide pins stay")
        func orphanPins() async throws {
            let library = try TestLibrary.withoutSeededData()
            let album = try library.addAlbum("Album", totalTracks: 1)
            try library.addTrack("Song", album: "Album", albumId: album)
            let artist = try addArtist(library, "Artist")
            let track = try library.dbRead { db in try Int64.fetchOne(db, sql: "SELECT id FROM tracks") ?? 0 }
            try link(library, track: track, artist: artist)
            try addPlaylist(library, id: "P1")

            try addPin(library, name: "Good artist", artistId: artist)
            try addPin(library, name: "Good album", albumId: album)
            try addPin(library, name: "Good playlist", type: "playlist", playlistId: "P1")
            try addPin(library, name: "Plain library pin")
            try addPin(library, name: "Dead artist", artistId: 9999)
            try addPin(library, name: "Dead album", albumId: 9999)
            try addPin(library, name: "Dead playlist", type: "playlist", playlistId: "missing")

            try await library.manager.cleanupOrphanedData()

            let remaining = try library.dbRead { db in
                try String.fetchAll(db, sql: "SELECT display_name FROM pinned_items ORDER BY display_name")
            }
            #expect(remaining == ["Good album", "Good artist", "Good playlist", "Plain library pin"])
        }

        @Test("stored images nothing uses are removed and referenced ones are kept")
        func orphanArtwork() async throws {
            let library = try TestLibrary.withoutSeededData()
            let used = try addArtwork(library, bytes: [1, 2, 3])
            let unused = try addArtwork(library, bytes: [4, 5, 6])
            let album = try library.addAlbum("Album", totalTracks: 1)
            try library.addTrack("Song", album: "Album", albumId: album)
            try library.dbWrite { db in
                try db.execute(sql: "UPDATE albums SET artwork_id = ? WHERE id = ?", arguments: [used, album])
            }

            try await library.manager.cleanupOrphanedData()

            #expect(try count(library, "artwork", where: "id = \(used)") == 1)
            #expect(try count(library, "artwork", where: "id = \(unused)") == 0)
        }

        @Test("cleaning an already clean library changes nothing and can be repeated")
        func idempotent() async throws {
            let library = try TestLibrary.withoutSeededData()
            let ids = try library.seedGreatestHits()
            let artist = try addArtist(library, "Artist C")
            let track = try library.dbRead { db in try Int64.fetchOne(db, sql: "SELECT id FROM tracks LIMIT 1") ?? 0 }
            try link(library, track: track, artist: artist)

            try await library.manager.cleanupOrphanedData()
            try await library.manager.cleanupOrphanedData()

            #expect(try count(library, "albums") == 3)
            #expect(try count(library, "tracks") == 4)
            #expect(try count(library, "artists") == 1)
            #expect(try count(library, "albums", where: "id = \(ids.other)") == 1)
        }

        @Test("cleaning an empty library is a no-op")
        func emptyLibrary() async throws {
            let library = try TestLibrary.withoutSeededData()
            try await library.manager.cleanupOrphanedData()
            #expect(try count(library, "tracks") == 0)
        }

        // MARK: - Cleanup after removing tracks

        private func storedTrack(id: Int64, title: String) -> Track {
            var track = makeTrack(title: title)
            track.trackId = id
            return track
        }

        @Test("removing the last track of an album removes the album, its artist and its genre")
        func removeLastTrackOfAlbum() async throws {
            let library = try TestLibrary.withoutSeededData()
            let album = try library.addAlbum("Solo", totalTracks: 1)
            let trackId = try library.addTrack("Only", album: "Solo", albumId: album)
            let artist = try addArtist(library, "Solo Artist")
            let genre = try addGenre(library, "Solo Genre")
            try link(library, track: trackId, artist: artist)
            try link(library, track: trackId, genre: genre)
            try link(library, album: album, artist: artist)
            try addPin(library, name: "Pinned album", albumId: album)
            try addPin(library, name: "Pinned artist", artistId: artist)

            try await library.manager.cleanupAfterTrackRemoval([storedTrack(id: trackId, title: "Only")])

            #expect(try count(library, "tracks") == 0)
            #expect(try count(library, "albums") == 0)
            #expect(try count(library, "artists") == 0)
            #expect(try count(library, "genres") == 0)
            #expect(try count(library, "pinned_items") == 0)
        }

        @Test("removing one track keeps the album, artist and pins that other tracks still use")
        func removeOneOfTwoTracks() async throws {
            let library = try TestLibrary.withoutSeededData()
            let album = try library.addAlbum("Pair", totalTracks: 2)
            let first = try library.addTrack("First", album: "Pair", albumId: album)
            let second = try library.addTrack("Second", album: "Pair", albumId: album)
            let artist = try addArtist(library, "Pair Artist")
            try link(library, track: first, artist: artist)
            try link(library, track: second, artist: artist)
            try addPin(library, name: "Pinned album", albumId: album)

            try await library.manager.cleanupAfterTrackRemoval([storedTrack(id: first, title: "First")])

            #expect(try count(library, "tracks") == 1)
            #expect(try count(library, "tracks", where: "id = \(second)") == 1)
            #expect(try count(library, "albums") == 1)
            #expect(try count(library, "artists") == 1)
            #expect(try count(library, "pinned_items") == 1)
        }

        @Test("tracks that were never stored are ignored")
        func unstoredTracks() async throws {
            let library = try TestLibrary.withoutSeededData()
            try library.addTrack("Keep")

            try await library.manager.cleanupAfterTrackRemoval([makeTrack(title: "Not stored")])
            try await library.manager.cleanupAfterTrackRemoval([])

            #expect(try count(library, "tracks") == 1)
        }

        @Test("a large batch of removals is processed in chunks")
        func largeBatch() async throws {
            let library = try TestLibrary.withoutSeededData()
            var removed: [Track] = []
            for index in 0..<1_100 {
                let id = try library.addTrack("Bulk \(index)")
                removed.append(storedTrack(id: id, title: "Bulk \(index)"))
            }
            let kept = try library.addTrack("Survivor")

            try await library.manager.cleanupAfterTrackRemoval(removed)

            #expect(try count(library, "tracks") == 1)
            #expect(try count(library, "tracks", where: "id = \(kept)") == 1)
        }
    }
}
