import Foundation
import GRDB
import Testing
@testable import Aelita

extension SharedState {
    @Suite("Library merging")
    struct LibraryMergeTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        private func fresh() throws -> (library: TestLibrary, manager: LibraryManager) {
            let library = try TestLibrary()
            try library.libClearPins()
            let manager = library.libraryManager()
            manager.pinnedItems = []
            return (library, manager)
        }

        private let mergeTitle = String(localized: "Merge with...")

        // MARK: - Requests and menus

        @Test("asking for a merge opens it")
        func requestMerge() throws {
            let (_, manager) = try fresh()
            let request = MergeRequest(kind: .artist, name: "Beatles")

            manager.requestMerge(request)

            #expect(manager.pendingMergeRequest == request)
        }

        @Test("artist and album entities get a merge item after the pin item")
        func entityMenuItems() throws {
            let (_, manager) = try fresh()

            let artist = manager.contextMenuItems(for: ArtistEntity(name: "Beatles", tracks: []))
            #expect(artist.count == 2)
            #expect(menuTitle(artist[1]) == mergeTitle)

            let album = manager.contextMenuItems(for: AlbumEntity(name: "Revolver", tracks: []))
            #expect(album.count == 2)
            #expect(menuTitle(album[1]) == mergeTitle)
        }

        @Test("placeholders and categories cannot be merged")
        func entityMenuItemsNotMergeable() throws {
            let (_, manager) = try fresh()
            let unknownArtist = ArtistEntity(name: LibraryFilterType.artists.unknownPlaceholder, tracks: [])
            let unknownAlbum = AlbumEntity(name: LibraryFilterType.albums.unknownPlaceholder, tracks: [])
            let category = CategoryEntity(name: "Jazz", trackCount: 3, filterType: .genres)

            #expect(manager.contextMenuItems(for: unknownArtist).count == 1)
            #expect(manager.contextMenuItems(for: unknownAlbum).count == 1)
            #expect(manager.contextMenuItems(for: category).count == 1)
        }

        @Test("sidebar items offer a merge for artists, composers and albums only")
        func sidebarMenuItems() throws {
            let (_, manager) = try fresh()

            #expect(manager.contextMenuItems(filterType: .artists, filterValue: "Beatles").count == 2)
            #expect(manager.contextMenuItems(filterType: .albumArtists, filterValue: "Beatles").count == 2)
            #expect(manager.contextMenuItems(filterType: .composers, filterValue: "Lennon").count == 2)
            #expect(manager.contextMenuItems(filterType: .albums, filterValue: "Revolver", albumId: 4).count == 2)

            #expect(manager.contextMenuItems(filterType: .genres, filterValue: "Rock").count == 1)
            #expect(manager.contextMenuItems(filterType: .decades, filterValue: "1960s").count == 1)
            #expect(manager.contextMenuItems(filterType: .years, filterValue: "1966").count == 1)
            #expect(manager.contextMenuItems(filterType: .artists, filterValue: LibraryFilterType.artists.unknownPlaceholder).count == 1)
        }

        @Test("pressing the merge item opens a request for that entity")
        func mergeItemOpensRequest() throws {
            let (_, manager) = try fresh()

            press(manager.contextMenuItems(filterType: .albums, filterValue: "Revolver", albumId: 4)[1])
            #expect(manager.pendingMergeRequest?.kind == .album)
            #expect(manager.pendingMergeRequest?.name == "Revolver")
            #expect(manager.pendingMergeRequest?.albumId == 4)

            press(manager.contextMenuItems(for: ArtistEntity(name: "Beatles", tracks: []))[1])
            #expect(manager.pendingMergeRequest?.kind == .artist)
            #expect(manager.pendingMergeRequest?.name == "Beatles")
        }

        // MARK: - Candidates

        @Test("artist candidates are the other artists, never the placeholder or the one invoked")
        func artistCandidates() throws {
            let (library, manager) = try fresh()
            try library.libSeedAlbum("Revolver", artist: "Beatles", trackCount: 2)
            try library.libSeedAlbum("Help", artist: "The Beatles", trackCount: 1)
            try library.libSeedAlbum("Exile", artist: "Stones", trackCount: 1)
            let placeholder = try library.libArtist(LibraryFilterType.artists.unknownPlaceholder)
            let stray = try library.addTrack("Stray")
            try library.libLinkTrack(stray, toArtist: placeholder)

            let candidates = HideDuplicatesSetting.with(false) {
                manager.mergeCandidates(for: MergeRequest(kind: .artist, name: "Beatles"), winnerAlbumId: nil)
            }

            #expect(Set(candidates.map(\.name)) == ["The Beatles", "Stones"])
            let theBeatles = try #require(candidates.first { $0.name == "The Beatles" })
            #expect(theBeatles.id == "artist:The Beatles")
            #expect(theBeatles.trackCount == 1)
            #expect(theBeatles.artistName == "The Beatles")
            #expect(theBeatles.albumId == nil)
            #expect(theBeatles.subtitle == nil)
        }

        @Test("composer and album artist requests read their own lists")
        func otherArtistRoleCandidates() throws {
            let (library, manager) = try fresh()
            try library.libSeedAlbum("Revolver", artist: "Beatles", trackCount: 1)

            HideDuplicatesSetting.with(false) {
                // The fixture links artists only, so the other roles have nobody to offer.
                #expect(manager.mergeCandidates(for: MergeRequest(kind: .composer, name: "Lennon"), winnerAlbumId: nil).isEmpty)
                #expect(manager.mergeCandidates(for: MergeRequest(kind: .albumArtist, name: "Beatles"), winnerAlbumId: nil).isEmpty)
            }
        }

        @Test("album candidates are the other albums, described by their artist")
        func albumCandidates() throws {
            let (library, manager) = try fresh()
            let big = try library.libSeedAlbum("Greatest", artist: "Band", trackCount: 3)
            let small = try library.libSeedAlbum("Greatest", artist: "Band", trackCount: 1)
            let other = try library.libSeedAlbum("Other", artist: "Someone", trackCount: 2)

            let candidates = manager.mergeCandidates(
                for: MergeRequest(kind: .album, name: "Greatest", albumId: big.albumId), winnerAlbumId: big.albumId
            )

            #expect(Set(candidates.map(\.id)) == ["album:\(small.albumId)", "album:\(other.albumId)"])
            let smallCandidate = try #require(candidates.first { $0.albumId == small.albumId })
            #expect(smallCandidate.name == "Greatest")
            #expect(smallCandidate.subtitle == "Band")
            #expect(smallCandidate.trackCount == 1)
            #expect(smallCandidate.artistName == nil)
        }

        @Test("the winning album is the one asked for, or else the fullest album with that title")
        func albumWinner() throws {
            let (library, manager) = try fresh()
            let big = try library.libSeedAlbum("Greatest", artist: "Band", trackCount: 3)
            let small = try library.libSeedAlbum("Greatest", artist: "Band", trackCount: 1)

            #expect(manager.albumWinnerId(for: MergeRequest(kind: .album, name: "Greatest")) == big.albumId)
            #expect(manager.albumWinnerId(for: MergeRequest(kind: .album, name: "Greatest", albumId: small.albumId)) == small.albumId)
            #expect(manager.albumWinnerId(for: MergeRequest(kind: .album, name: "Missing")) == nil)
        }

        // MARK: - Performing merges

        @Test("merging artists folds the losers into the winner and closes the request")
        func performArtistMerge() async throws {
            let (library, manager) = try fresh()
            try library.libSeedAlbum("Revolver", artist: "Beatles", trackCount: 2)
            try library.libSeedAlbum("Help", artist: "The Beatles", trackCount: 1)
            let request = MergeRequest(kind: .artist, name: "Beatles")
            manager.requestMerge(request)
            let selected = HideDuplicatesSetting.with(false) {
                manager.mergeCandidates(for: request, winnerAlbumId: nil)
            }
            #expect(selected.count == 1)

            await HideDuplicatesSetting.withAsync(false) {
                await manager.performMerge(request, selected: selected, newName: "", winnerAlbumId: nil)
            }

            #expect(manager.pendingMergeRequest == nil)
            let artists = HideDuplicatesSetting.with(false) { library.manager.getArtistFilterItems() }
            #expect(artists.map(\.name) == ["Beatles"])
            #expect(artists.first?.count == 3)
            #expect(manager.entitiesLoaded)
        }

        @Test("a new name is applied trimmed")
        func performArtistMergeRename() async throws {
            let (library, manager) = try fresh()
            try library.libSeedAlbum("Revolver", artist: "Beatles", trackCount: 1)
            try library.libSeedAlbum("Help", artist: "The Beatles", trackCount: 1)
            let request = MergeRequest(kind: .artist, name: "Beatles")
            let selected = HideDuplicatesSetting.with(false) {
                manager.mergeCandidates(for: request, winnerAlbumId: nil)
            }

            await HideDuplicatesSetting.withAsync(false) {
                await manager.performMerge(request, selected: selected, newName: "  The Fab Four \n", winnerAlbumId: nil)
            }

            let artists = HideDuplicatesSetting.with(false) { library.manager.getArtistFilterItems() }
            #expect(artists.map(\.name) == ["The Fab Four"])
        }

        @Test("merging albums keeps the winner and moves every track into it")
        func performAlbumMerge() async throws {
            let (library, manager) = try fresh()
            let winner = try library.libSeedAlbum("Greatest", artist: "Band", trackCount: 3)
            let loser = try library.libSeedAlbum("Greatest", artist: "Band", trackCount: 1)
            let request = MergeRequest(kind: .album, name: "Greatest", albumId: winner.albumId)
            manager.requestMerge(request)
            let selected = manager.mergeCandidates(for: request, winnerAlbumId: winner.albumId)
            #expect(selected.map(\.albumId) == [loser.albumId])

            await HideDuplicatesSetting.withAsync(false) {
                await manager.performMerge(request, selected: selected, newName: "", winnerAlbumId: winner.albumId)
            }

            #expect(manager.pendingMergeRequest == nil)
            let albums = HideDuplicatesSetting.with(false) { library.manager.getAlbumFilterItems() }.filter { $0.name == "Greatest" }
            #expect(albums.count == 1)
            #expect(albums.first?.count == 4)
            #expect(try library.libInt("SELECT COUNT(*) FROM albums WHERE title = 'Greatest'") == 1)
        }

        @Test("an album merge needs a winner, and a failed merge leaves the request open")
        func failedMerges() async throws {
            let (library, manager) = try fresh()
            try library.libSeedAlbum("Greatest", artist: "Band", trackCount: 1)

            let albumRequest = MergeRequest(kind: .album, name: "Greatest")
            manager.requestMerge(albumRequest)
            await manager.performMerge(albumRequest, selected: [], newName: "", winnerAlbumId: nil)
            #expect(manager.pendingMergeRequest == albumRequest)

            let artistRequest = MergeRequest(kind: .artist, name: "Nobody")
            manager.requestMerge(artistRequest)
            let loser = MergeCandidate(id: "artist:Band", name: "Band", subtitle: nil, trackCount: 1, artistName: "Band", albumId: nil)
            await manager.performMerge(artistRequest, selected: [loser], newName: "", winnerAlbumId: nil)
            #expect(manager.pendingMergeRequest == artistRequest)
            #expect(try library.libInt("SELECT COUNT(*) FROM artists WHERE name = 'Band'") == 1)
        }

        // MARK: - Automatic album merge

        @Test("an automatic merge with nothing ticked changes nothing")
        func autoMergeNothingSelected() async throws {
            let (_, manager) = try fresh()
            let request = AutoAlbumMergeRequest(groups: [])
            manager.pendingAutoAlbumMerge = request

            await manager.performAutoAlbumMerge([], selectedAlbumIds: [])

            #expect(manager.pendingAutoAlbumMerge == request)
        }

        @Test("a library without split albums opens the preview empty")
        func autoMergeNothingFound() async throws {
            let (library, manager) = try fresh()
            try library.libSeedAlbum("Solo", artist: "Band", trackCount: 2)

            manager.requestAutoAlbumMerge()

            let opened = await waitUntil { manager.pendingAutoAlbumMerge != nil }
            #expect(opened)
            #expect(manager.pendingAutoAlbumMerge?.groups.isEmpty == true)
        }

        @Test("split albums are found, previewed and merged")
        func autoMergeEndToEnd() async throws {
            let (library, manager) = try fresh()
            try library.libSeedAlbum("Greatest", artist: "Band", trackCount: 3)
            try library.libSeedAlbum("Greatest", artist: "Band", trackCount: 1)
            try library.libSeedAlbum("Untouched", artist: "Band", trackCount: 2)

            manager.requestAutoAlbumMerge()
            let opened = await waitUntil { manager.pendingAutoAlbumMerge != nil }
            #expect(opened)
            let groups = try #require(manager.pendingAutoAlbumMerge?.groups)
            #expect(groups.count == 1)
            let selected = Set(groups.flatMap { $0.members.map(\.album.id) })
            #expect(!selected.isEmpty)

            await HideDuplicatesSetting.withAsync(false) {
                await manager.performAutoAlbumMerge(groups, selectedAlbumIds: selected)
            }

            #expect(manager.pendingAutoAlbumMerge == nil)
            let titles = HideDuplicatesSetting.with(false) { library.manager.getAlbumFilterItems() }.map(\.name)
            #expect(titles.filter { $0 == "Greatest" }.count == 1)
            #expect(titles.contains("Untouched"))
        }
    }
}
