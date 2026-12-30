import Foundation
import GRDB
import Testing
@testable import Aelita

// Merging rewrites relationships, records aliases so the merge survives a rescan, and deletes the
// merged-away rows, so a mistake here silently loses or mixes up library data. These tests run the
// real merge code against an in-memory database with the app's real schema.

// MARK: - Fixture helpers

private extension TestLibrary {
    /// Synchronous database access. Inside an `async` test, calling `queue.read`/`queue.write`
    /// directly picks GRDB's async overloads, which need `await` and `Sendable` closures.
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

    func scalar(_ sql: String, _ arguments: StatementArguments = StatementArguments()) throws -> Int {
        try queue.read { db in try Int.fetchOne(db, sql: sql, arguments: arguments) ?? 0 }
    }

    func string(_ sql: String, _ arguments: StatementArguments = StatementArguments()) throws -> String? {
        try queue.read { db in try String.fetchOne(db, sql: sql, arguments: arguments) }
    }

    func strings(_ sql: String) throws -> [String] {
        try queue.read { db in try String.fetchAll(db, sql: sql) }
    }

    @discardableResult
    func addArtist(_ name: String) throws -> Int64 {
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO artists (name, normalized_name, created_at, updated_at) VALUES (?, ?, ?, ?)",
                arguments: [name, ArtistParser.normalizeArtistName(name), Date(), Date()]
            )
            return db.lastInsertedRowID
        }
    }

    func linkTrack(_ track: Int64, to artist: Int64, role: String = "artist") throws {
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO track_artists (track_id, artist_id, role, position) VALUES (?, ?, ?, 0)",
                arguments: [track, artist, role]
            )
        }
    }

    func linkAlbum(_ album: Int64, to artist: Int64, role: String = "primary") throws {
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO album_artists (album_id, artist_id, role, position) VALUES (?, ?, ?, 0)",
                arguments: [album, artist, role]
            )
        }
    }

    @discardableResult
    func addArtwork(_ bytes: [UInt8]) throws -> Int64 {
        try queue.write { db in
            let data = Data(bytes)
            try db.execute(
                sql: "INSERT INTO artwork (hash, data) VALUES (?, ?)",
                arguments: [ArtworkStore.hash(of: data), data]
            )
            return db.lastInsertedRowID
        }
    }

    func addLibraryPin(type: String, value: String, albumId: Int64? = nil) throws {
        try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO pinned_items (item_type, filter_type, filter_value, album_id, display_name, sort_order, date_added)
                    VALUES ('library', ?, ?, ?, ?, 0, ?)
                    """,
                arguments: [type, value, albumId, value, Date()]
            )
        }
    }

    func pins() throws -> [String] {
        try strings("SELECT filter_type || ':' || filter_value || ':' || display_name FROM pinned_items ORDER BY id")
    }
}

extension SharedState {
    // MARK: - Artists

    @Suite("Artist merge")
    struct ArtistMergeTests {
        @Test("losers are folded into the winner: tracks move, the loser row goes, an alias is recorded")
        func basicMerge() async throws {
            let library = try TestLibrary.withoutSeededData()
            let winner = try library.addArtist("Winner Band")
            let loser = try library.addArtist("Loser Band")
            let first = try library.addTrack("One")
            let second = try library.addTrack("Two")
            try library.linkTrack(first, to: winner)
            try library.linkTrack(second, to: loser)

            let result = try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: ["Loser Band"], newName: nil)

            #expect(result.mergedCount == 1)
            #expect(result.canonicalName == "Winner Band")
            #expect(try library.scalar("SELECT COUNT(*) FROM artists") == 1)
            #expect(try library.scalar("SELECT COUNT(*) FROM track_artists WHERE artist_id = ?", [winner]) == 2)
            #expect(try library.scalar("SELECT COUNT(*) FROM track_artists WHERE artist_id = ?", [loser]) == 0)
            #expect(try library.scalar("SELECT total_tracks FROM artists WHERE id = ?", [winner]) == 2)

            let aliasName = ArtistParser.normalizeArtistName("Loser Band")
            #expect(try library.string("SELECT display_name FROM artist_aliases WHERE normalized_alias = ?", [aliasName]) == "Loser Band")
            #expect(try library.scalar("SELECT canonical_artist_id FROM artist_aliases WHERE normalized_alias = ?", [aliasName]) == Int(winner))
        }

        @Test("a track credited to both artists ends up with a single credit")
        func sharedTrack() async throws {
            let library = try TestLibrary.withoutSeededData()
            let winner = try library.addArtist("Winner Band")
            let loser = try library.addArtist("Loser Band")
            let track = try library.addTrack("Duet")
            try library.linkTrack(track, to: winner)
            try library.linkTrack(track, to: loser)

            try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: ["Loser Band"], newName: nil)

            #expect(try library.scalar("SELECT COUNT(*) FROM track_artists WHERE track_id = ?", [track]) == 1)
            #expect(try library.scalar("SELECT artist_id FROM track_artists WHERE track_id = ?", [track]) == Int(winner))
        }

        @Test("credits keep their role when they move to the winner")
        func rolesArePreserved() async throws {
            let library = try TestLibrary.withoutSeededData()
            let winner = try library.addArtist("Winner Band")
            let loser = try library.addArtist("Loser Band")
            let track = try library.addTrack("Song")
            try library.linkTrack(track, to: loser, role: "composer")

            try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: ["Loser Band"], newName: nil)

            #expect(try library.scalar(
                "SELECT COUNT(*) FROM track_artists WHERE track_id = ? AND artist_id = ? AND role = 'composer'",
                [track, winner]
            ) == 1)
        }

        @Test("album credits move to the winner too")
        func albumCreditsMove() async throws {
            let library = try TestLibrary.withoutSeededData()
            let winner = try library.addArtist("Winner Band")
            let loser = try library.addArtist("Loser Band")
            let album = try library.addAlbum("Album", totalTracks: 1)
            try library.linkAlbum(album, to: loser)

            try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: ["Loser Band"], newName: nil)

            #expect(try library.scalar("SELECT COUNT(*) FROM album_artists WHERE album_id = ?", [album]) == 1)
            #expect(try library.scalar("SELECT artist_id FROM album_artists WHERE album_id = ?", [album]) == Int(winner))
            #expect(try library.scalar("SELECT total_albums FROM artists WHERE id = ?", [winner]) == 1)
        }

        @Test("several losers are merged at once and losers can be given by a differently written name")
        func multipleLosers() async throws {
            let library = try TestLibrary.withoutSeededData()
            let winner = try library.addArtist("Winner Band")
            try library.addArtist("Loser One")
            try library.addArtist("Loser Two")

            let result = try await library.manager.mergeArtists(
                winnerName: "Winner Band", loserNames: ["LOSER ONE", "Loser Two"], newName: nil
            )

            #expect(result.mergedCount == 2)
            #expect(try library.scalar("SELECT COUNT(*) FROM artists") == 1)
            #expect(try library.scalar("SELECT COUNT(*) FROM artist_aliases WHERE canonical_artist_id = ?", [winner]) == 2)
        }

        @Test("a winner with no bio, image or artwork inherits them from a loser, but never overwrites its own")
        func metadataCarryOver() async throws {
            let library = try TestLibrary.withoutSeededData()
            let winner = try library.addArtist("Winner Band")
            let loser = try library.addArtist("Loser Band")
            let artwork = try library.addArtwork([1, 2, 3])
            try library.dbWrite { db in
                try db.execute(sql: "UPDATE artists SET bio = 'Winner bio', bio_source = 'winner-src' WHERE id = ?", arguments: [winner])
                try db.execute(
                    sql: """
                        UPDATE artists SET bio = 'Loser bio', bio_source = 'loser-src',
                            image_url = 'https://example.com/a.png', image_source = 'img-src', artwork_id = ?
                        WHERE id = ?
                        """,
                    arguments: [artwork, loser]
                )
            }

            try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: ["Loser Band"], newName: nil)

            #expect(try library.string("SELECT bio FROM artists WHERE id = ?", [winner]) == "Winner bio")
            #expect(try library.string("SELECT bio_source FROM artists WHERE id = ?", [winner]) == "winner-src")
            #expect(try library.string("SELECT image_url FROM artists WHERE id = ?", [winner]) == "https://example.com/a.png")
            #expect(try library.string("SELECT image_source FROM artists WHERE id = ?", [winner]) == "img-src")
            #expect(try library.scalar("SELECT artwork_id FROM artists WHERE id = ?", [winner]) == Int(artwork))
        }

        @Test("a bio is inherited when the winner has none")
        func bioInherited() async throws {
            let library = try TestLibrary.withoutSeededData()
            let winner = try library.addArtist("Winner Band")
            let loser = try library.addArtist("Loser Band")
            try library.dbWrite { db in
                try db.execute(sql: "UPDATE artists SET bio = 'Loser bio', bio_source = 'src' WHERE id = ?", arguments: [loser])
            }

            try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: ["Loser Band"], newName: nil)

            #expect(try library.string("SELECT bio FROM artists WHERE id = ?", [winner]) == "Loser bio")
            #expect(try library.string("SELECT bio_source FROM artists WHERE id = ?", [winner]) == "src")
        }

        @Test("aliases that pointed at a loser are redirected to the winner so chains stay flat")
        func aliasChainsStayFlat() async throws {
            let library = try TestLibrary.withoutSeededData()
            let winner = try library.addArtist("Winner Band")
            let loser = try library.addArtist("Loser Band")
            try library.dbWrite { db in
                try db.execute(
                    sql: """
                        INSERT INTO artist_aliases (normalized_alias, display_name, canonical_artist_id, created_at)
                        VALUES ('ghost', 'Ghost', ?, ?)
                        """,
                    arguments: [loser, Date()]
                )
            }

            try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: ["Loser Band"], newName: nil)

            #expect(try library.scalar("SELECT canonical_artist_id FROM artist_aliases WHERE normalized_alias = 'ghost'") == Int(winner))
        }

        @Test("pins for merged-away artists are dropped, and pins of other kinds are left alone")
        func pinsOfLosers() async throws {
            let library = try TestLibrary.withoutSeededData()
            try library.addArtist("Winner Band")
            try library.addArtist("Loser Band")
            try library.addLibraryPin(type: LibraryFilterType.artists.rawValue, value: "Loser Band")
            try library.addLibraryPin(type: LibraryFilterType.composers.rawValue, value: "Loser Band")
            try library.addLibraryPin(type: LibraryFilterType.albums.rawValue, value: "Loser Band")
            try library.addLibraryPin(type: LibraryFilterType.artists.rawValue, value: "Winner Band")

            try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: ["Loser Band"], newName: nil)

            #expect(try library.pins() == ["Albums:Loser Band:Loser Band", "Artists:Winner Band:Winner Band"])
        }

        // MARK: Renaming

        @Test("renaming without losers changes the name, keeps the old name resolvable and reports no merges")
        func renameOnly() async throws {
            let library = try TestLibrary.withoutSeededData()
            let winner = try library.addArtist("Winner Band")
            try library.addLibraryPin(type: LibraryFilterType.artists.rawValue, value: "Winner Band")

            let result = try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: [], newName: "  Better Name ")

            #expect(result.mergedCount == 0)
            #expect(result.canonicalName == "Better Name")
            #expect(try library.string("SELECT name FROM artists WHERE id = ?", [winner]) == "Better Name")
            #expect(try library.string("SELECT sort_name FROM artists WHERE id = ?", [winner]) == "Better Name")
            let normalized = ArtistParser.normalizeArtistName("Better Name")
            #expect(try library.string("SELECT normalized_name FROM artists WHERE id = ?", [winner]) == normalized)

            let oldKey = ArtistParser.normalizeArtistName("Winner Band")
            #expect(try library.scalar("SELECT canonical_artist_id FROM artist_aliases WHERE normalized_alias = ?", [oldKey]) == Int(winner))
            #expect(try library.pins() == ["Artists:Better Name:Better Name"])
        }

        @Test("renaming onto an existing artist folds that artist in instead of breaking the unique name")
        func renameOntoExistingArtist() async throws {
            let library = try TestLibrary.withoutSeededData()
            let winner = try library.addArtist("Winner Band")
            let other = try library.addArtist("Other Band")
            let track = try library.addTrack("Song")
            try library.linkTrack(track, to: other)

            let result = try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: [], newName: "Other Band")

            #expect(result.mergedCount == 1)
            #expect(result.canonicalName == "Other Band")
            #expect(try library.scalar("SELECT COUNT(*) FROM artists") == 1)
            #expect(try library.string("SELECT name FROM artists WHERE id = ?", [winner]) == "Other Band")
            #expect(try library.scalar("SELECT artist_id FROM track_artists WHERE track_id = ?", [track]) == Int(winner))
            #expect(try library.scalar("SELECT COUNT(*) FROM artists WHERE id = ?", [other]) == 0)

            // The winner now carries the new name, so only its previous name remains as an alias.
            let oldKey = ArtistParser.normalizeArtistName("Winner Band")
            let newKey = ArtistParser.normalizeArtistName("Other Band")
            #expect(try library.scalar("SELECT COUNT(*) FROM artist_aliases WHERE normalized_alias = ?", [oldKey]) == 1)
            #expect(try library.scalar("SELECT COUNT(*) FROM artist_aliases WHERE normalized_alias = ?", [newKey]) == 0)
        }

        // MARK: No-ops and errors

        @Test("nothing happens for a blank or unchanged new name, unknown losers or the winner listed as a loser")
        func noOps() async throws {
            let library = try TestLibrary.withoutSeededData()
            let winner = try library.addArtist("Winner Band")

            let cases: [([String], String?)] = [
                ([], "   "),
                ([], "Winner Band"),
                ([], nil),
                (["Nobody"], nil),
                (["Winner Band"], nil),
                (["Nobody", "Nobody"], nil)
            ]
            for (losers, newName) in cases {
                let result = try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: losers, newName: newName)
                #expect(result.mergedCount == 0)
                #expect(result.canonicalName == "Winner Band")
            }
            #expect(try library.string("SELECT name FROM artists WHERE id = ?", [winner]) == "Winner Band")
            #expect(try library.scalar("SELECT COUNT(*) FROM artist_aliases") == 0)
        }

        @Test("the 'Unknown' placeholder artists are never merged away")
        func placeholdersAreProtected() async throws {
            let library = try TestLibrary.withoutSeededData()
            try library.addArtist("Winner Band")
            let placeholder = LibraryFilterType.artists.unknownPlaceholder
            try library.addArtist(placeholder)

            let result = try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: [placeholder], newName: nil)

            #expect(result.mergedCount == 0)
            #expect(try library.scalar("SELECT COUNT(*) FROM artists WHERE name = ?", [placeholder]) == 1)
        }

        @Test("a missing winner is reported with its name")
        func missingWinner() async throws {
            let library = try TestLibrary.withoutSeededData()
            await #expect(throws: EntityMergeError.self) {
                _ = try await library.manager.mergeArtists(winnerName: "Ghost", loserNames: [], newName: nil)
            }
            #expect(EntityMergeError.entityNotFound("Ghost").errorDescription == "Could not find the entity to merge: Ghost")
        }
    }

    // MARK: - Unmerge

    @Suite("Artist unmerge")
    struct ArtistUnmergeTests {
        private func credits(_ library: TestLibrary, track: Int64, role: String = "artist") throws -> [String] {
            try library.queue.read { db in
                try String.fetchAll(db, sql: """
                    SELECT a.name FROM track_artists ta JOIN artists a ON a.id = ta.artist_id
                    WHERE ta.track_id = ? AND ta.role = ? ORDER BY ta.position
                    """, arguments: [track, role])
            }
        }

        private func albumCredits(_ library: TestLibrary, album: Int64) throws -> [String] {
            try library.queue.read { db in
                try String.fetchAll(db, sql: """
                    SELECT a.name || ':' || aa.role FROM album_artists aa JOIN artists a ON a.id = aa.artist_id
                    WHERE aa.album_id = ? ORDER BY aa.position
                    """, arguments: [album])
            }
        }

        /// One track and one album each for a "Winner Band" and another artist.
        private func makeSetup(
            otherName: String = "Loser Band"
        ) throws -> (library: TestLibrary, tracks: [Int64], albums: [Int64]) {
            ArtistParser.setLibraryArtists([:])
            let library = try TestLibrary.withoutSeededData()
            var tracks: [Int64] = []
            var albums: [Int64] = []
            for name in ["Winner Band", otherName] {
                let artist = try library.addArtist(name)
                let album = try library.addAlbum("\(name) Album", totalTracks: 1)
                let track = try library.addTrack("\(name) Song", album: "\(name) Album", albumId: album, artist: name)
                try library.linkTrack(track, to: artist)
                try library.linkTrack(track, to: artist, role: "album_artist")
                try library.linkAlbum(album, to: artist)
                tracks.append(track)
                albums.append(album)
            }
            return (library, tracks, albums)
        }

        @Test("merge then unmerge restores track and album credits and forgets the alias")
        func roundTrip() async throws {
            let (library, tracks, albums) = try makeSetup()
            try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: ["Loser Band"], newName: nil)
            #expect(library.manager.getMergedArtistNames() == ["Winner Band": ["Loser Band"]])

            let result = try await library.manager.unmergeArtist(mergedName: "Loser Band")

            #expect(result.trackCount == 1)
            #expect(try credits(library, track: tracks[0]) == ["Winner Band"])
            #expect(try credits(library, track: tracks[1]) == ["Loser Band"])
            #expect(try credits(library, track: tracks[1], role: "album_artist") == ["Loser Band"])
            #expect(try albumCredits(library, album: albums[0]) == ["Winner Band:primary"])
            #expect(try albumCredits(library, album: albums[1]) == ["Loser Band:primary"])
            #expect(library.manager.getMergedArtistNames().isEmpty)
        }

        @Test("a restored name containing a separator is not split")
        func separatorName() async throws {
            let (library, tracks, _) = try makeSetup(otherName: "Salt & Pepper")
            try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: ["Salt & Pepper"], newName: nil)

            try await library.manager.unmergeArtist(mergedName: "Salt & Pepper")

            #expect(try credits(library, track: tracks[1]) == ["Salt & Pepper"])
        }

        @Test("an album that collected both artists' tracks is split")
        func sharedAlbum() async throws {
            let (library, _, albums) = try makeSetup()
            try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: ["Loser Band"], newName: nil)
            let added = try library.addTrack(
                "Added later", album: "Winner Band Album", albumId: albums[0], artist: "Loser Band"
            )
            let winnerId = try library.scalar("SELECT id FROM artists WHERE name = 'Winner Band'")
            try library.linkTrack(added, to: Int64(winnerId))

            try await library.manager.unmergeArtist(mergedName: "Loser Band")

            let target = try library.scalar("SELECT album_id FROM tracks WHERE id = ?", [added])
            #expect(target != Int(albums[0]))
            #expect(try albumCredits(library, album: Int64(target)) == ["Loser Band:primary"])
            #expect(try albumCredits(library, album: albums[0]) == ["Winner Band:primary"])
        }

        @Test("unmerging the old name of a renamed artist brings the name back")
        func rename() async throws {
            let (library, tracks, _) = try makeSetup()
            try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: [], newName: "Better Name")

            try await library.manager.unmergeArtist(mergedName: "Winner Band")

            #expect(try credits(library, track: tracks[0]) == ["Winner Band"])
            #expect(try library.scalar("SELECT COUNT(*) FROM artists WHERE name = 'Better Name'") == 0)
        }

        @Test("a name that no tag mentions any more leaves no empty artist")
        func staleAlias() async throws {
            let (library, tracks, _) = try makeSetup()
            try await library.manager.mergeArtists(winnerName: "Winner Band", loserNames: ["Loser Band"], newName: nil)
            try library.dbWrite { db in
                try db.execute(sql: "UPDATE tracks SET artist = 'Winner Band' WHERE id = ?", arguments: [tracks[1]])
            }

            let result = try await library.manager.unmergeArtist(mergedName: "Loser Band")

            #expect(result.trackCount == 0)
            #expect(try library.scalar("SELECT COUNT(*) FROM artists") == 1)
        }

        @Test("unmerging an unknown name is an error")
        func unknownName() async throws {
            let library = try TestLibrary.withoutSeededData()

            await #expect(throws: EntityMergeError.self) {
                try await library.manager.unmergeArtist(mergedName: "Nobody")
            }
        }
    }

    // MARK: - Albums

    @Suite("Album merge")
    struct AlbumMergeTests {
        /// Two albums by the same artist, three tracks in the winner and one in the loser.
        private struct Setup {
            let library: TestLibrary
            let winner: Int64
            let loser: Int64
        }

        private func makeSetup() throws -> Setup {
            let library = try TestLibrary.withoutSeededData()
            let artist = try library.addArtist("Artist A")
            let winner = try library.addAlbum("Winner Album", totalTracks: 2)
            let loser = try library.addAlbum("Loser Album", totalTracks: 1)
            try library.linkAlbum(winner, to: artist)
            try library.linkAlbum(loser, to: artist)
            try library.addTrack("W1", album: "Winner Album", albumId: winner)
            try library.addTrack("W2", album: "Winner Album", albumId: winner)
            try library.addTrack("L1", album: "Loser Album", albumId: loser)
            return Setup(library: library, winner: winner, loser: loser)
        }

        @Test("tracks move to the winner, take its title, and the loser is deleted with an alias recorded")
        func basicMerge() async throws {
            let setup = try makeSetup()
            let library = setup.library

            let result = try await library.manager.mergeAlbums(winnerId: setup.winner, loserIds: [setup.loser], newTitle: nil)

            #expect(result.mergedCount == 1)
            #expect(result.canonicalName == "Winner Album")
            #expect(try library.scalar("SELECT COUNT(*) FROM albums") == 1)
            #expect(try library.scalar("SELECT COUNT(*) FROM tracks WHERE album_id = ?", [setup.winner]) == 3)
            #expect(try library.scalar("SELECT COUNT(*) FROM tracks WHERE album = 'Winner Album'") == 3)
            #expect(try library.scalar("SELECT total_tracks FROM albums WHERE id = ?", [setup.winner]) == 3)
            #expect(try library.scalar("SELECT COUNT(*) FROM album_artists WHERE album_id = ?", [setup.winner]) == 1)

            let key = ScanLookupCache.albumKey(Album.normalizeTitle("Loser Album"), ArtistParser.normalizeArtistName("Artist A"))
            #expect(try library.string("SELECT display_title FROM album_aliases WHERE normalized_key = ?", [key]) == "Loser Album")
            #expect(try library.scalar("SELECT canonical_album_id FROM album_aliases WHERE normalized_key = ?", [key]) == Int(setup.winner))
        }

        @Test("a loser by a different artist adds that artist to the winner")
        func differentArtistIsKept() async throws {
            let library = try TestLibrary.withoutSeededData()
            let artistA = try library.addArtist("Artist A")
            let artistB = try library.addArtist("Artist B")
            let winner = try library.addAlbum("Shared Title", totalTracks: 1)
            let loser = try library.addAlbum("Shared Title", totalTracks: 1)
            try library.linkAlbum(winner, to: artistA)
            try library.linkAlbum(loser, to: artistB)
            try library.addTrack("A", album: "Shared Title", albumId: winner)
            try library.addTrack("B", album: "Shared Title", albumId: loser)

            try await library.manager.mergeAlbums(winnerId: winner, loserIds: [loser], newTitle: nil)

            #expect(try library.scalar("SELECT COUNT(*) FROM album_artists WHERE album_id = ?", [winner]) == 2)
            #expect(try library.scalar("SELECT COUNT(*) FROM albums") == 1)
        }

        @Test("renaming updates the title everywhere and keeps the old title resolvable")
        func rename() async throws {
            let setup = try makeSetup()
            let library = setup.library

            let result = try await library.manager.mergeAlbums(winnerId: setup.winner, loserIds: [setup.loser], newTitle: " Brand New ")

            #expect(result.canonicalName == "Brand New")
            #expect(try library.string("SELECT title FROM albums WHERE id = ?", [setup.winner]) == "Brand New")
            #expect(try library.string("SELECT sort_title FROM albums WHERE id = ?", [setup.winner]) == "Brand New")
            let normalized = Album.normalizeTitle("Brand New")
            #expect(try library.string("SELECT normalized_title FROM albums WHERE id = ?", [setup.winner]) == normalized)
            #expect(try library.scalar("SELECT COUNT(*) FROM tracks WHERE album = 'Brand New'") == 3)

            let oldKey = ScanLookupCache.albumKey(Album.normalizeTitle("Winner Album"), ArtistParser.normalizeArtistName("Artist A"))
            #expect(try library.scalar("SELECT canonical_album_id FROM album_aliases WHERE normalized_key = ?", [oldKey]) == Int(setup.winner))
        }

        @Test("renaming with no losers merges nothing but still renames")
        func renameOnly() async throws {
            let setup = try makeSetup()
            let library = setup.library

            let result = try await library.manager.mergeAlbums(winnerId: setup.winner, loserIds: [], newTitle: "Renamed")

            #expect(result.mergedCount == 0)
            #expect(result.canonicalName == "Renamed")
            #expect(try library.scalar("SELECT COUNT(*) FROM albums") == 2)
            #expect(try library.scalar("SELECT COUNT(*) FROM tracks WHERE album = 'Renamed'") == 2)
            #expect(try library.scalar("SELECT COUNT(*) FROM tracks WHERE album = 'Loser Album'") == 1)
        }

        @Test("listing the winner among the losers, or giving a blank or unchanged title, does nothing")
        func noOps() async throws {
            let setup = try makeSetup()
            let library = setup.library

            let cases: [([Int64], String?)] = [
                ([setup.winner], nil),
                ([setup.winner, setup.winner], "  "),
                ([], "Winner Album"),
                ([], nil)
            ]
            for (losers, title) in cases {
                let result = try await library.manager.mergeAlbums(winnerId: setup.winner, loserIds: losers, newTitle: title)
                #expect(result.mergedCount == 0)
                #expect(result.canonicalName == "Winner Album")
            }
            #expect(try library.scalar("SELECT COUNT(*) FROM albums") == 2)
            #expect(try library.scalar("SELECT COUNT(*) FROM album_aliases") == 0)
        }

        @Test("a missing winner is an error")
        func missingWinner() async throws {
            let library = try TestLibrary.withoutSeededData()
            await #expect(throws: EntityMergeError.self) {
                _ = try await library.manager.mergeAlbums(winnerId: 12345, loserIds: [], newTitle: nil)
            }
        }

        @Test("the winner takes a loser's cover only when it has none of its own")
        func coverDonation() async throws {
            let setup = try makeSetup()
            let library = setup.library
            let loserCover = try library.addArtwork([9, 9, 9])
            try library.dbWrite { db in
                try db.execute(sql: "UPDATE albums SET artwork_id = ? WHERE id = ?", arguments: [loserCover, setup.loser])
            }

            try await library.manager.mergeAlbums(winnerId: setup.winner, loserIds: [setup.loser], newTitle: nil)
            #expect(try library.scalar("SELECT artwork_id FROM albums WHERE id = ?", [setup.winner]) == Int(loserCover))

            // With its own cover, the winner keeps it.
            let other = try makeSetup()
            let own = try other.library.addArtwork([1])
            let donor = try other.library.addArtwork([2])
            try other.library.dbWrite { db in
                try db.execute(sql: "UPDATE albums SET artwork_id = ? WHERE id = ?", arguments: [own, other.winner])
                try db.execute(sql: "UPDATE albums SET artwork_id = ? WHERE id = ?", arguments: [donor, other.loser])
            }
            try await other.library.manager.mergeAlbums(winnerId: other.winner, loserIds: [other.loser], newTitle: nil)
            #expect(try other.library.scalar("SELECT artwork_id FROM albums WHERE id = ?", [other.winner]) == Int(own))
        }

        @Test("aliases that pointed at a loser are redirected to the winner")
        func aliasRedirect() async throws {
            let setup = try makeSetup()
            let library = setup.library
            try library.dbWrite { db in
                try db.execute(
                    sql: """
                        INSERT INTO album_aliases (normalized_key, display_title, canonical_album_id, created_at)
                        VALUES ('ghost|x', 'Ghost', ?, ?)
                        """,
                    arguments: [setup.loser, Date()]
                )
            }

            try await library.manager.mergeAlbums(winnerId: setup.winner, loserIds: [setup.loser], newTitle: nil)

            #expect(try library.scalar("SELECT canonical_album_id FROM album_aliases WHERE normalized_key = 'ghost|x'") == Int(setup.winner))
        }

        // MARK: Pins

        @Test("pins to a merged-away album go, and so do title-only pins when no album of that title is left")
        func pinsOfLosers() async throws {
            let setup = try makeSetup()
            let library = setup.library
            try library.addLibraryPin(type: LibraryFilterType.albums.rawValue, value: "Loser Album", albumId: setup.loser)
            try library.addLibraryPin(type: LibraryFilterType.albums.rawValue, value: "Loser Album")
            try library.addLibraryPin(type: LibraryFilterType.albums.rawValue, value: "Winner Album", albumId: setup.winner)
            try library.addLibraryPin(type: LibraryFilterType.albums.rawValue, value: "Unrelated")

            try await library.manager.mergeAlbums(winnerId: setup.winner, loserIds: [setup.loser], newTitle: nil)

            #expect(try library.pins() == ["Albums:Winner Album:Winner Album", "Albums:Unrelated:Unrelated"])
        }

        @Test("a title-only pin survives when an album with that title remains")
        func titleOnlyPinSurvivesSameTitle() async throws {
            let library = try TestLibrary.withoutSeededData()
            let winner = try library.addAlbum("Same Title", totalTracks: 1)
            let loser = try library.addAlbum("Same Title", totalTracks: 1)
            try library.addTrack("A", album: "Same Title", albumId: winner)
            try library.addTrack("B", album: "Same Title", albumId: loser)
            try library.addLibraryPin(type: LibraryFilterType.albums.rawValue, value: "Same Title")

            try await library.manager.mergeAlbums(winnerId: winner, loserIds: [loser], newTitle: nil)

            #expect(try library.pins() == ["Albums:Same Title:Same Title"])
        }

        @Test("renaming updates the winner's own pin")
        func renamedWinnerPin() async throws {
            let setup = try makeSetup()
            let library = setup.library
            try library.addLibraryPin(type: LibraryFilterType.albums.rawValue, value: "Winner Album", albumId: setup.winner)

            try await library.manager.mergeAlbums(winnerId: setup.winner, loserIds: [], newTitle: "Renamed")

            #expect(try library.pins() == ["Albums:Renamed:Renamed"])
        }

        // MARK: Candidates

        @Test("merge candidates list albums that have tracks, ordered by title, with their primary artist")
        func candidates() throws {
            let library = try TestLibrary.withoutSeededData()
            let artist = try library.addArtist("Artist A")
            let beta = try library.addAlbum("Beta", totalTracks: 2)
            let alpha = try library.addAlbum("alpha", totalTracks: 1)
            try library.addAlbum("Empty", totalTracks: 0)
            try library.linkAlbum(beta, to: artist)

            let candidates = library.manager.getAlbumMergeCandidates()

            #expect(candidates.map(\.title) == ["alpha", "Beta"])
            #expect(candidates.map(\.id) == [alpha, beta])
            #expect(candidates.map(\.trackCount) == [1, 2])
            #expect(candidates.map(\.artistName) == [nil, "Artist A"])
        }

        @Test("there are no candidates in an empty library")
        func noCandidates() throws {
            #expect(try TestLibrary.withoutSeededData().manager.getAlbumMergeCandidates().isEmpty)
        }
    }
}
