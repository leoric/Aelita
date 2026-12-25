import Foundation
import GRDB
import Testing
@testable import Aelita

extension SharedState {
    @Suite("Library pinned items")
    struct LibraryPinnedItemsTests {
        /// A library with no pins at all, so each test sees only what it pins.
        private func fresh() throws -> (library: TestLibrary, manager: LibraryManager) {
            let library = try TestLibrary()
            try library.libClearPins()
            let manager = library.libraryManager()
            manager.pinnedItems = []
            return (library, manager)
        }

        private func pin(_ manager: LibraryManager, itemType: PinnedItem.ItemType) -> PinnedItem? {
            manager.pinnedItems.first { $0.itemType == itemType }
        }

        // MARK: - Library items

        @Test("pinning a library item saves it, loads it back and can be undone")
        func pinLibraryItem() async throws {
            let (_, manager) = try fresh()

            await manager.pinLibraryItem(filterType: .genres, filterValue: "Jazz")

            let pin = try #require(manager.pinnedItems.first)
            #expect(manager.pinnedItems.count == 1)
            #expect(pin.itemType == .library)
            #expect(pin.filterType == .genres)
            #expect(pin.filterValue == "Jazz")
            #expect(pin.displayName == "Jazz")
            #expect(manager.isLibraryItemPinned(filterType: .genres, filterValue: "Jazz"))
            #expect(!manager.isLibraryItemPinned(filterType: .genres, filterValue: "Folk"))
            #expect(!manager.isLibraryItemPinned(filterType: .artists, filterValue: "Jazz"))

            await manager.unpinLibraryItem(filterType: .genres, filterValue: "Jazz")
            #expect(manager.pinnedItems.isEmpty)
            #expect(!manager.isLibraryItemPinned(filterType: .genres, filterValue: "Jazz"))
        }

        @Test("pinning the same item twice keeps one pin, and an empty value pins nothing")
        func pinTwiceAndEmpty() async throws {
            let (_, manager) = try fresh()

            await manager.pinLibraryItem(filterType: .genres, filterValue: "Jazz")
            await manager.pinLibraryItem(filterType: .genres, filterValue: "Jazz")
            await manager.pinLibraryItem(filterType: .genres, filterValue: "")

            #expect(manager.pinnedItems.count == 1)
        }

        @Test("an album pin is matched by its id and never by its title")
        func albumPinsMatchById() async throws {
            let (_, manager) = try fresh()

            await manager.pinLibraryItem(filterType: .albums, filterValue: "Greatest Hits", albumId: 5)

            #expect(manager.isLibraryItemPinned(filterType: .albums, filterValue: "Renamed since", albumId: 5))
            #expect(!manager.isLibraryItemPinned(filterType: .albums, filterValue: "Greatest Hits", albumId: 6))

            await manager.unpinLibraryItem(filterType: .albums, filterValue: "Greatest Hits", albumId: 5)
            #expect(manager.pinnedItems.isEmpty)
        }

        // MARK: - Categories

        @Test("a whole category can be pinned and unpinned")
        func categories() async throws {
            let (_, manager) = try fresh()
            #expect(!manager.isCategoryPinned(.artists))

            await manager.pinCategory(.artists)
            await manager.pinCategory(.albums)

            #expect(manager.isCategoryPinned(.artists))
            #expect(manager.isCategoryPinned(.albums))
            #expect(!manager.isCategoryPinned(.genres))
            #expect(manager.pinnedItems.allSatisfy { $0.itemType == .category })

            await manager.unpinCategory(.artists)
            #expect(!manager.isCategoryPinned(.artists))
            #expect(manager.isCategoryPinned(.albums))

            // Unpinning something that is not pinned changes nothing.
            await manager.unpinCategory(.genres)
            #expect(manager.pinnedItems.count == 1)
        }

        // MARK: - Entities

        @Test("artists and albums are pinned as entities and found again by identity")
        func entities() async throws {
            let (library, manager) = try fresh()
            try library.libSeedAlbum("Revolver", artist: "Beatles", trackCount: 1)
            let artist = ArtistEntity(name: "Beatles", tracks: [])
            let album = AlbumEntity(name: "Revolver", tracks: [])
            let other = ArtistEntity(name: "Stones", tracks: [])

            await manager.pinArtistEntity(artist)
            await manager.pinAlbumEntity(album)

            #expect(manager.pinnedItems.count == 2)
            #expect(manager.isEntityPinned(artist))
            #expect(manager.isEntityPinned(album))
            #expect(!manager.isEntityPinned(other))

            await manager.unpinEntity(other)
            #expect(manager.pinnedItems.count == 2)

            await manager.unpinEntity(artist)
            #expect(!manager.isEntityPinned(artist))
            #expect(manager.isEntityPinned(album))
        }

        // MARK: - Folders

        @Test("folders are pinned by path, and an empty path is ignored")
        func folders() async throws {
            let (_, manager) = try fresh()

            await manager.pinFolder(path: "/Music/Rock", name: "Rock")
            await manager.pinFolder(path: "", name: "Nothing")

            #expect(manager.pinnedItems.count == 1)
            #expect(manager.isFolderPinned(path: "/Music/Rock"))
            #expect(!manager.isFolderPinned(path: "/Music/Jazz"))
            #expect(pin(manager, itemType: .folder)?.displayName == "Rock")

            await manager.unpinFolder(path: "/Music/Jazz")
            #expect(manager.pinnedItems.count == 1)

            await manager.unpinFolder(path: "/Music/Rock")
            #expect(manager.pinnedItems.isEmpty)
        }

        // MARK: - Removing and ordering

        @Test("a pin can be removed directly")
        func removePinnedItem() async throws {
            let (_, manager) = try fresh()
            await manager.pinFolder(path: "/a", name: "a")
            await manager.pinFolder(path: "/b", name: "b")
            let first = try #require(manager.pinnedItems.first { $0.filterValue == "/a" })

            await manager.removePinnedItem(first)

            #expect(manager.pinnedItems.map(\.filterValue) == ["/b"])
        }

        @Test("reordering shows at once and is what loads next time")
        func reorder() async throws {
            let (_, manager) = try fresh()
            for name in ["a", "b", "c"] { await manager.pinFolder(path: "/\(name)", name: name) }
            #expect(manager.pinnedItems.map(\.filterValue) == ["/a", "/b", "/c"])

            await manager.reorderPinnedItems(Array(manager.pinnedItems.reversed()))
            #expect(manager.pinnedItems.map(\.filterValue) == ["/c", "/b", "/a"])

            await manager.loadPinnedItems()
            #expect(manager.pinnedItems.map(\.filterValue) == ["/c", "/b", "/a"])
        }

        // MARK: - Tracks and counts

        @Test("a pin resolves to its tracks, except categories and playlists")
        func tracksForPin() async throws {
            let (library, manager) = try fresh()
            try library.addTrack("Jazz One", genre: "Jazz")
            try library.addTrack("Jazz Two", genre: "Jazz")
            try library.addTrack("Folk One", genre: "Folk")
            await manager.pinLibraryItem(filterType: .genres, filterValue: "Jazz")
            await manager.pinCategory(.genres)
            let library1 = try #require(pin(manager, itemType: .library))
            let category = try #require(pin(manager, itemType: .category))

            HideDuplicatesSetting.with(false) {
                #expect(manager.getTracksForPinnedItem(library1).count == 2)
            }
            #expect(manager.getTracksForPinnedItem(category).isEmpty)
            #expect(manager.getTracksForPinnedItem(PinnedItem(playlist: Playlist(name: "Mix"))).isEmpty)
        }

        @Test("counts are per pin: tracks for items, entities for categories, immediate tracks for folders")
        func trackCounts() async throws {
            let (library, manager) = try fresh()
            try library.addTrack("Jazz One", genre: "Jazz")
            try library.addTrack("Jazz Two", genre: "Jazz")
            try library.addTrack("Folk One", genre: "Folk")
            try library.libInsertTrack(path: "/Music/Rock/a.mp3")
            try library.libInsertTrack(path: "/Music/Rock/b.mp3")
            try library.libInsertTrack(path: "/Music/Rock/Deep/c.mp3")

            let stored = HideDuplicatesSetting.with(false) { library.manager.getAllTracks() }
            let playlist = Playlist(name: "Mix", tracks: Array(stored.prefix(2)))
            try library.manager.savePlaylist(playlist)

            await manager.pinLibraryItem(filterType: .genres, filterValue: "Jazz")
            await manager.pinCategory(.genres)
            await manager.pinFolder(path: "/Music/Rock", name: "Rock")
            try await library.manager.savePinnedItem(PinnedItem(playlist: playlist))
            await manager.loadPinnedItems()
            #expect(manager.pinnedItems.count == 4)

            let counts = await HideDuplicatesSetting.withAsync(false) {
                await manager.getTrackCountForPinnedItems(manager.pinnedItems)
            }

            func count(_ type: PinnedItem.ItemType) -> Int? {
                pin(manager, itemType: type)?.id.flatMap { counts[$0] }
            }
            let genreCount = await HideDuplicatesSetting.withAsync(false) { await manager.libraryFilterItems(for: .genres).count }
            #expect(count(.library) == 2)
            // Jazz, Folk and the genre of the rows inserted at exact paths.
            #expect(count(.category) == genreCount)
            #expect(genreCount >= 3)
            #expect(count(.folder) == 2)
            #expect(count(.playlist) == 2)
        }

        @Test("no pins means no counts")
        func noCounts() async throws {
            let (_, manager) = try fresh()
            #expect(await manager.getTrackCountForPinnedItems([]).isEmpty)
        }

        // MARK: - Menus

        @Test("pin menu items offer the opposite of the current state")
        func menuTitles() async throws {
            let (_, manager) = try fresh()
            let pin = String(localized: "Pin to Home")
            let unpin = String(localized: "Remove from Home")

            #expect(menuTitle(manager.createPinContextMenuItem(for: .genres, filterValue: "Jazz")) == pin)
            #expect(menuTitle(manager.createCategoryPinContextMenuItem(for: .genres)) == pin)
            #expect(menuTitle(manager.pinToggleMenuItem(isPinned: true) {}) == unpin)
            #expect(menuTitle(manager.pinToggleMenuItem(isPinned: false) {}) == pin)

            await manager.pinLibraryItem(filterType: .genres, filterValue: "Jazz")
            await manager.pinCategory(.genres)
            #expect(menuTitle(manager.createPinContextMenuItem(for: .genres, filterValue: "Jazz")) == unpin)
            #expect(menuTitle(manager.createCategoryPinContextMenuItem(for: .genres)) == unpin)
        }

        @Test("pressing a pin menu item toggles the pin")
        func menuActions() async throws {
            let (_, manager) = try fresh()

            press(manager.createPinContextMenuItem(for: .genres, filterValue: "Jazz"))
            let pinned = await waitUntil { manager.isLibraryItemPinned(filterType: .genres, filterValue: "Jazz") }
            #expect(pinned)

            press(manager.createPinContextMenuItem(for: .genres, filterValue: "Jazz"))
            let unpinned = await waitUntil { !manager.isLibraryItemPinned(filterType: .genres, filterValue: "Jazz") }
            #expect(unpinned)

            press(manager.createCategoryPinContextMenuItem(for: .years))
            let categoryPinned = await waitUntil { manager.isCategoryPinned(.years) }
            #expect(categoryPinned)

            press(manager.createCategoryPinContextMenuItem(for: .years))
            let categoryUnpinned = await waitUntil { !manager.isCategoryPinned(.years) }
            #expect(categoryUnpinned)
        }

        @Test("an entity menu item pins whatever kind of entity it is given")
        func entityMenuActions() async throws {
            let (_, manager) = try fresh()
            let artist = ArtistEntity(name: "Beatles", tracks: [])
            let album = AlbumEntity(name: "Revolver", tracks: [])
            let category = CategoryEntity(name: "Jazz", trackCount: 3, filterType: .genres)

            for entity in [artist as any Entity, album, category] {
                press(manager.createPinContextMenuItem(for: entity))
            }
            let allPinned = await waitUntil { manager.pinnedItems.count == 3 }
            #expect(allPinned)
            #expect(manager.isEntityPinned(artist))
            #expect(manager.isEntityPinned(album))
            #expect(manager.isLibraryItemPinned(filterType: .genres, filterValue: "Jazz"))

            press(manager.createPinContextMenuItem(for: artist))
            let artistUnpinned = await waitUntil { !manager.isEntityPinned(artist) }
            #expect(artistUnpinned)
        }
    }
}
