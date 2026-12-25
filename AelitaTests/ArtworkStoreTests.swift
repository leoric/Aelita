import Foundation
import GRDB
import Testing
@testable import Aelita

// Cover art is stored once per distinct image in the `artwork` table; albums, artists and tracks
// only hold an id. These tests run against the app's real schema and migrations.
extension SharedState {
    @Suite("Artwork storage")
    struct ArtworkStoreTests {
        private let cover = Data(repeating: 0xA1, count: 2_048)
        private let otherCover = Data(repeating: 0xB2, count: 2_048)

        private func addArtist(_ name: String, in library: TestLibrary) throws -> Int64 {
            try library.queue.write { db in
                try db.execute(
                    sql: "INSERT INTO artists (name, normalized_name, created_at, updated_at) VALUES (?, ?, ?, ?)",
                    arguments: [name, name.lowercased(), Date(), Date()]
                )
                return db.lastInsertedRowID
            }
        }

        private func artworkCount(_ library: TestLibrary) throws -> Int {
            try library.queue.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM artwork") ?? 0 }
        }

        @Test("identical bytes are stored once, different bytes get their own row")
        func internDeduplicates() throws {
            let library = try TestLibrary()
            let (first, second, third) = try library.queue.write { db in
                (
                    try ArtworkStore.intern(cover, in: db),
                    try ArtworkStore.intern(cover, in: db),
                    try ArtworkStore.intern(otherCover, in: db)
                )
            }
            #expect(first == second)
            #expect(first != third)
            #expect(try artworkCount(library) == 2)
        }

        @Test("an album cover reused as the artist image and a track override is one stored image")
        func sharedCoverIsStoredOnce() throws {
            let library = try TestLibrary()
            let albumId = try library.addAlbum("Album", totalTracks: 1)
            let artistId = try addArtist("Artist", in: library)

            try library.queue.write { db in
                try library.manager.updateAlbumArtwork(albumId, artworkData: cover, in: db)
                try library.manager.updateArtistArtwork(artistId, artworkData: cover, in: db)
            }

            #expect(try artworkCount(library) == 1)
            let ids = try library.queue.read { db in
                (try ArtworkStore.albumArtworkId(albumId, in: db), try ArtworkStore.artistArtworkId(artistId, in: db))
            }
            #expect(ids.0 != nil)
            #expect(ids.0 == ids.1)
        }

        @Test("replacing an album cover frees the old image once nothing else uses it")
        func replacingCoverReleasesOldImage() throws {
            let library = try TestLibrary()
            let albumId = try library.addAlbum("Album", totalTracks: 0)

            try library.queue.write { db in
                try library.manager.updateAlbumArtwork(albumId, artworkData: cover, in: db)
                try library.manager.updateAlbumArtwork(albumId, artworkData: otherCover, replacingExisting: true, in: db)
            }

            #expect(try artworkCount(library) == 1)
            let stored = try library.queue.read { db in
                try ArtworkStore.albumArtworkId(albumId, in: db).flatMap { try ArtworkStore.data(id: $0, in: db) }
            }
            #expect(stored == otherCover)
        }

        @Test("without replacingExisting an album keeps its cover and stores nothing new")
        func existingCoverIsKept() throws {
            let library = try TestLibrary()
            let albumId = try library.addAlbum("Album", totalTracks: 0)

            try library.queue.write { db in
                try library.manager.updateAlbumArtwork(albumId, artworkData: cover, in: db)
                try library.manager.updateAlbumArtwork(albumId, artworkData: otherCover, in: db)
            }

            #expect(try artworkCount(library) == 1)
        }

        @Test("replacing a cover leaves the old one on tracks that relied on it")
        func replacingCoverPreservesTrackCovers() throws {
            let library = try TestLibrary()
            let albumId = try library.addAlbum("Album", totalTracks: 1)
            try library.addTrack("One", album: "Album", albumId: albumId, artist: "A", albumArtist: "A", trackNumber: 1)

            try library.queue.write { db in
                try library.manager.updateAlbumArtwork(albumId, artworkData: cover, in: db)
                try library.manager.updateAlbumArtwork(albumId, artworkData: otherCover, replacingExisting: true, in: db)
            }

            #expect(try artworkCount(library) == 2)
            let trackCover = try library.queue.read { db in
                try Int64.fetchOne(db, sql: "SELECT track_artwork_id FROM tracks WHERE album_id = ?", arguments: [albumId])
                    .flatMap { try ArtworkStore.data(id: $0, in: db) }
            }
            #expect(trackCover == cover)
        }

        @Test("orphaned images are swept and referenced ones are kept")
        func orphansAreSwept() throws {
            let library = try TestLibrary()
            let albumId = try library.addAlbum("Album", totalTracks: 0)

            let removed = try library.queue.write { db -> Int in
                try library.manager.updateAlbumArtwork(albumId, artworkData: cover, in: db)
                try ArtworkStore.intern(otherCover, in: db)
                return try ArtworkStore.deleteOrphans(in: db)
            }

            #expect(removed == 1)
            #expect(try artworkCount(library) == 1)
        }

        @Test("recompression that makes two images identical folds them into one row")
        func mergeDuplicatesFoldsRows() throws {
            let library = try TestLibrary()
            let albumId = try library.addAlbum("Album", totalTracks: 0)
            let artistId = try addArtist("Artist", in: library)

            try library.queue.write { db in
                let first = try ArtworkStore.intern(cover, in: db)
                let second = try ArtworkStore.intern(otherCover, in: db)
                try db.execute(sql: "UPDATE albums SET artwork_id = ? WHERE id = ?", arguments: [first, albumId])
                try db.execute(sql: "UPDATE artists SET artwork_id = ? WHERE id = ?", arguments: [second, artistId])

                // The second image is recompressed into the same bytes as the first.
                try ArtworkStore.replaceData(id: second, with: cover, in: db)
                try ArtworkStore.mergeDuplicates(in: db)
            }

            #expect(try artworkCount(library) == 1)
            let ids = try library.queue.read { db in
                (try ArtworkStore.albumArtworkId(albumId, in: db), try ArtworkStore.artistArtworkId(artistId, in: db))
            }
            #expect(ids.0 != nil)
            #expect(ids.0 == ids.1)
        }

        @Test("inline blobs from the old schema are moved into one shared row and the columns dropped")
        func migratesInlineBlobs() throws {
            let queue = try DatabaseQueue()
            try queue.write { db in
                try db.execute(sql: """
                    CREATE TABLE albums (id INTEGER PRIMARY KEY AUTOINCREMENT, artwork_data BLOB);
                    CREATE TABLE artists (id INTEGER PRIMARY KEY AUTOINCREMENT, artwork_data BLOB);
                    CREATE TABLE tracks (id INTEGER PRIMARY KEY AUTOINCREMENT, track_artwork_data BLOB);
                    """)
                try db.execute(sql: "INSERT INTO albums (artwork_data) VALUES (?), (NULL)", arguments: [cover])
                try db.execute(sql: "INSERT INTO artists (artwork_data) VALUES (?)", arguments: [cover])
                try db.execute(sql: "INSERT INTO tracks (track_artwork_data) VALUES (?), (?)", arguments: [cover, otherCover])
            }

            let moved = try queue.write { db in try ArtworkStore.migrateInlineBlobs(in: db) }

            #expect(moved == 4)
            try queue.read { db in
                #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM artwork") == 2)
                #expect(try db.columns(in: "albums").map(\.name) == ["id", "artwork_id"])
                #expect(try db.columns(in: "tracks").map(\.name) == ["id", "track_artwork_id"])

                let albumId = try Int64.fetchOne(db, sql: "SELECT artwork_id FROM albums WHERE id = 1")
                let artistId = try Int64.fetchOne(db, sql: "SELECT artwork_id FROM artists WHERE id = 1")
                #expect(albumId != nil)
                #expect(albumId == artistId)
                #expect(try ArtworkStore.data(id: try #require(albumId), in: db) == cover)
            }
        }

        @Test("the migration is a no-op on a schema that already uses artwork ids")
        func migrationIsIdempotent() throws {
            let library = try TestLibrary()
            let moved = try library.queue.write { db in try ArtworkStore.migrateInlineBlobs(in: db) }
            #expect(moved == 0)
        }
    }
}
