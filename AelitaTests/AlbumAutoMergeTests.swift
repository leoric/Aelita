import Foundation
import GRDB
import Testing
@testable import Aelita

private func info(
    _ id: Int64,
    _ title: String = "Greatest Hits",
    artist: String? = nil,
    tracks: Int = 1,
    compilation: Bool = false
) -> AlbumMergeInfo {
    AlbumMergeInfo(
        id: id,
        title: title,
        normalizedTitle: Album.normalizeTitle(title),
        artistName: artist,
        artistKeys: artist.map { Set([$0.lowercased()]) } ?? [],
        trackCount: tracks,
        isEntirelyCompilation: compilation
    )
}

@Suite("Automated album merge release types")
struct AlbumAutoMergeReleaseTypeTests {
    @Test("a single is not merged into the album of the same name")
    func differentReleaseTypes() {
        var single = info(2, artist: "Band")
        single.releaseType = .single

        #expect(AlbumAutoMerge.groups(from: [info(1, artist: "Band"), single]).isEmpty)
    }
}

@Suite("Automated album merge grouping")
struct AlbumAutoMergeGroupingTests {
    @Test("albums with the same title and artist are grouped, the larger one wins")
    func sameTitleAndArtist() throws {
        let groups = AlbumAutoMerge.groups(from: [
            info(1, artist: "Artist A", tracks: 2),
            info(2, artist: "Artist A", tracks: 5)
        ])
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(group.winner.id == 2)
        #expect(group.members.map(\.id) == [1])
        #expect(group.members.first?.reason == .sameArtist)
    }

    @Test("same title with different artists is left alone")
    func differentArtists() {
        let groups = AlbumAutoMerge.groups(from: [
            info(1, artist: "Artist A"),
            info(2, artist: "Artist B")
        ])
        #expect(groups.isEmpty)
    }

    @Test("artists match when any spelling overlaps")
    func overlappingArtistKeys() {
        let full = AlbumMergeInfo(
            id: 1, title: "Hits", normalizedTitle: "hits", artistName: "Band & Co",
            artistKeys: ["band & co", "band"], trackCount: 1, isEntirelyCompilation: false
        )
        let first = info(2, "Hits", artist: "Band")
        #expect(AlbumAutoMerge.groups(from: [full, first]).count == 1)
    }

    @Test("same title without an album artist is not enough to match")
    func missingArtists() {
        #expect(AlbumAutoMerge.groups(from: [info(1), info(2)]).isEmpty)
    }

    @Test("different titles never group, even for the same artist")
    func differentTitles() {
        let groups = AlbumAutoMerge.groups(from: [
            info(1, "One", artist: "Artist A"),
            info(2, "Two", artist: "Artist A")
        ])
        #expect(groups.isEmpty)
    }

    @Test("titles are compared after normalisation")
    func normalisedTitles() {
        let groups = AlbumAutoMerge.groups(from: [
            info(1, "The Wall", artist: "Artist A"),
            info(2, "WALL", artist: "Artist A")
        ])
        #expect(groups.count == 1)
    }

    @Test("same-titled albums made only of compilation tracks group across artists")
    func compilations() throws {
        let groups = AlbumAutoMerge.groups(from: [
            info(1, artist: "Artist A", tracks: 3, compilation: true),
            info(2, artist: "Artist B", tracks: 2, compilation: true),
            info(3, artist: nil, tracks: 1, compilation: true)
        ])
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(group.winner.id == 1)
        #expect(Set(group.members.map(\.id)) == [2, 3])
        #expect(group.members.allSatisfy { $0.reason == .compilation })
    }

    @Test("a compilation album does not group with a different artist's regular album")
    func compilationNeedsBothSides() {
        let groups = AlbumAutoMerge.groups(from: [
            info(1, artist: "Artist A", compilation: true),
            info(2, artist: "Artist B", compilation: false)
        ])
        #expect(groups.isEmpty)
    }

    @Test("a group chains: an album matching any member joins it")
    func chaining() throws {
        let groups = AlbumAutoMerge.groups(from: [
            info(1, artist: "Artist A", tracks: 4, compilation: true),
            info(2, artist: "Artist B", tracks: 2, compilation: true),
            info(3, artist: "Artist B", tracks: 1, compilation: false)
        ])
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(Set(([group.winner] + group.members.map(\.album)).map(\.id)) == [1, 2, 3])
    }

    @Test("a tie on track count is won by the lowest album id")
    func tieBreak() throws {
        let groups = AlbumAutoMerge.groups(from: [
            info(7, artist: "Artist A", tracks: 3),
            info(4, artist: "Artist A", tracks: 3)
        ])
        #expect(try #require(groups.first).winner.id == 4)
    }

    @Test("the Unknown Album placeholder is never merged")
    func unknownAlbum() {
        let unknown = LibraryFilterType.albums.unknownPlaceholder
        let groups = AlbumAutoMerge.groups(from: [
            info(1, unknown, artist: "Artist A"),
            info(2, unknown, artist: "Artist A")
        ])
        #expect(groups.isEmpty)
    }

    @Test("independent groups are listed by title")
    func orderedByTitle() {
        let groups = AlbumAutoMerge.groups(from: [
            info(1, "Zed", artist: "A"), info(2, "Zed", artist: "A"),
            info(3, "Alpha", artist: "B"), info(4, "Alpha", artist: "B")
        ])
        #expect(groups.map(\.winner.title) == ["Alpha", "Zed"])
    }
}

extension SharedState {
    @Suite("Automated album merge in the database")
    struct AlbumAutoMergeDatabaseTests {
        private func addPrimaryArtist(_ name: String, to albumId: Int64, in library: TestLibrary) throws {
            try library.queue.write { db in
                let normalized = name.lowercased()
                try db.execute(
                    sql: "INSERT OR IGNORE INTO artists (name, normalized_name, created_at, updated_at) VALUES (?, ?, ?, ?)",
                    arguments: [name, normalized, Date(), Date()]
                )
                let artistId = try Int64.fetchOne(db, sql: "SELECT id FROM artists WHERE normalized_name = ?", arguments: [normalized])
                try db.execute(
                    sql: "INSERT INTO album_artists (album_id, artist_id, role, position) VALUES (?, ?, 'primary', 0)",
                    arguments: [albumId, artistId]
                )
            }
        }

        /// A synchronous read. Inside an `async` test, calling `library.queue.read` directly picks
        /// GRDB's async overload, which needs `await` and a non-throwing, `Sendable` closure.
        private func scalar(
            _ sql: String,
            _ arguments: StatementArguments = StatementArguments(),
            in library: TestLibrary
        ) throws -> Int {
            try library.queue.read { db in try Int.fetchOne(db, sql: sql, arguments: arguments) ?? 0 }
        }

        private func flagCompilation(albumId: Int64, in library: TestLibrary) throws {
            try library.queue.write { db in
                try db.execute(sql: "UPDATE tracks SET compilation = 1 WHERE album_id = ?", arguments: [albumId])
            }
        }

        @Test("info carries the primary artist and whether every track is a compilation track")
        func infoQuery() throws {
            let library = try TestLibrary()
            let comp = try library.addAlbum("Now", totalTracks: 2)
            let mixed = try library.addAlbum("Mixed", totalTracks: 2)
            try library.addTrack("C1", album: "Now", albumId: comp)
            try library.addTrack("C2", album: "Now", albumId: comp)
            try library.addTrack("M1", album: "Mixed", albumId: mixed)
            try library.addTrack("M2", album: "Mixed", albumId: mixed)
            try flagCompilation(albumId: comp, in: library)
            try library.queue.write { db in
                try db.execute(sql: "UPDATE tracks SET compilation = 1 WHERE title = 'M1'")
            }
            try addPrimaryArtist("Various Artists", to: comp, in: library)

            let infos = Dictionary(uniqueKeysWithValues: library.manager.getAlbumAutoMergeInfo().map { ($0.id, $0) })
            #expect(infos[comp]?.isEntirelyCompilation == true)
            #expect(infos[comp]?.artistName == "Various Artists")
            #expect(infos[comp]?.artistKeys.contains("various artists") == true)
            #expect(infos[mixed]?.isEntirelyCompilation == false)
            // No album-artist row: the artist falls back to the tracks' tags, as in the album grid.
            #expect(infos[mixed]?.artistName == "Artist")
        }

        @Test("an album without an album-artist row matches one with it when the tags agree")
        func fallbackArtistMatches() throws {
            let library = try TestLibrary()
            let linked = try library.addAlbum("Hits", totalTracks: 1)
            let unlinked = try library.addAlbum("Hits", totalTracks: 1)
            try library.addTrack("One", album: "Hits", albumId: linked, artist: "Band")
            try library.addTrack("Two", album: "Hits", albumId: unlinked, artist: "Band")
            try addPrimaryArtist("Band", to: linked, in: library)

            let groups = AlbumAutoMerge.groups(from: library.manager.getAlbumAutoMergeInfo())
            #expect(groups.count == 1)
            #expect(Set(([groups[0].winner] + groups[0].members.map(\.album)).map(\.id)) == [linked, unlinked])
        }

        @Test("merging a group moves the tracks onto the winner and removes the other albums")
        func mergeGroups() async throws {
            let library = try TestLibrary()
            let winner = try library.addAlbum("Hits", totalTracks: 2)
            let loser = try library.addAlbum("Hits", totalTracks: 1)
            try library.addTrack("One", album: "Hits", albumId: winner)
            try library.addTrack("Two", album: "Hits", albumId: winner)
            try library.addTrack("Three", album: "Hits", albumId: loser)

            let merged = try await library.manager.mergeAlbumGroups([(winnerId: winner, loserIds: [loser])])
            #expect(merged == 1)

            #expect(try scalar("SELECT COUNT(*) FROM albums", in: library) == 1)
            #expect(try scalar("SELECT COUNT(*) FROM tracks WHERE album_id = ?", [winner], in: library) == 3)
            #expect(try scalar("SELECT total_tracks FROM albums WHERE id = ?", [winner], in: library) == 3)
        }

        @Test("a group with nothing ticked changes nothing")
        func emptySelection() async throws {
            let library = try TestLibrary()
            let winner = try library.addAlbum("Hits", totalTracks: 1)
            let loser = try library.addAlbum("Hits", totalTracks: 1)
            try library.addTrack("One", album: "Hits", albumId: winner)
            try library.addTrack("Two", album: "Hits", albumId: loser)

            let merged = try await library.manager.mergeAlbumGroups([(winnerId: winner, loserIds: [])])
            #expect(merged == 0)
            #expect(try scalar("SELECT COUNT(*) FROM albums", in: library) == 2)
        }
    }
}
