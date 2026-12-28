import Foundation
import GRDB
import Testing
@testable import Aelita

extension SharedState {
    @Suite("Library manager")
    struct LibraryManagerCoreTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        // MARK: - Starting state and readiness

        @Test("a manager starts empty, with the pins a new database is seeded with")
        func startsEmpty() throws {
            let library = try TestLibrary()
            let manager = library.libraryManager()

            #expect(manager.tracks.isEmpty)
            #expect(manager.folders.isEmpty)
            #expect(manager.searchResults.isEmpty)
            #expect(!manager.pinnedItems.isEmpty)
            #expect(manager.pinnedItems.count == library.manager.getPinnedItemsSync().count)
            #expect(manager.isLoadingDiscoverTracks)
            #expect(!manager.hasLocalMusic)
            #expect(!manager.entitiesLoaded)
        }

        @Test("typing searches after a pause, clearing the field takes effect at once")
        @MainActor
        func searchAfterPause() async throws {
            let manager = try TestLibrary().libraryManager()
            let before = manager.searchRevision

            manager.globalSearchText = "so"
            manager.globalSearchText = "song"
            #expect(manager.isSearchPending)
            #expect(manager.searchRevision == before)

            await manager.searchTask?.value
            #expect(!manager.isSearchPending)
            #expect(manager.searchRevision == before + 1)

            manager.globalSearchText = ""
            #expect(manager.searchResults.isEmpty)
            #expect(manager.searchRevision == before + 2)
        }

        @Test("the library is ready once it has folders, and during onboarding once enough has been found")
        func readiness() throws {
            let manager = try TestLibrary().libraryManager()
            #expect(!manager.isLocalLibraryReady)

            manager.folders = [Folder(url: URL(fileURLWithPath: "/Music", isDirectory: true))]
            #expect(manager.isLocalLibraryReady)
            #expect(!manager.isInitialLibraryScanBlocking)

            manager.isInitialOnboardingScan = true
            #expect(!manager.isLocalLibraryReady)
            #expect(manager.isInitialLibraryScanBlocking)

            manager.hasReachedInitialScanThreshold = true
            #expect(manager.isLocalLibraryReady)
            #expect(!manager.isInitialLibraryScanBlocking)
        }

        @Test("the initial scan state resets both flags")
        func resetInitialScan() throws {
            let manager = try TestLibrary().libraryManager()
            manager.isInitialOnboardingScan = true
            manager.hasReachedInitialScanThreshold = true

            manager.resetInitialScanState()

            #expect(!manager.isInitialOnboardingScan)
            #expect(!manager.hasReachedInitialScanThreshold)
        }

        // MARK: - Counts

        @Test("totals come from the database and announce themselves")
        func updateTotalCounts() throws {
            final class Box: @unchecked Sendable { var posts = 0 }
            let box = Box()
            let observer = NotificationCenter.default.addObserver(forName: .libraryDataDidChange, object: nil, queue: nil) { _ in
                box.posts += 1
            }
            defer { NotificationCenter.default.removeObserver(observer) }

            let library = try TestLibrary()
            try library.libSeedAlbum("First", artist: "Band", trackCount: 2)
            try library.libSeedAlbum("Second", artist: "Other", trackCount: 1)
            let manager = library.libraryManager()

            HideDuplicatesSetting.with(false) { manager.updateTotalCounts() }

            #expect(manager.totalTrackCount == 3)
            #expect(manager.albumCount == library.manager.getAlbumCount())
            #expect(manager.artistCount == library.manager.getArtistCount())
            #expect(manager.hasLocalMusic)
            #expect(box.posts >= 1)
        }

        // MARK: - Loading

        @Test("loading the library reads the folders, empties the track cache and refreshes the totals")
        func loadMusicLibrary() throws {
            final class Box: @unchecked Sendable { var loaded = false }
            let box = Box()
            let observer = NotificationCenter.default.addObserver(
                forName: NSNotification.Name("LibraryDidLoad"), object: nil, queue: nil
            ) { _ in box.loaded = true }
            defer { NotificationCenter.default.removeObserver(observer) }

            let library = try TestLibrary()
            try library.addTrack("One")
            try library.addTrack("Two")
            let manager = library.libraryManager()
            manager.tracks = [makeTrack(title: "Stale")]
            manager.folderTrackCounts = [1: 9]

            HideDuplicatesSetting.with(false) { manager.loadMusicLibrary() }

            #expect(manager.folders.map(\.name) == ["Music"])
            #expect(manager.tracks.isEmpty)
            #expect(manager.folderTrackCounts.isEmpty)
            #expect(manager.totalTrackCount == 2)
            #expect(box.loaded)
        }

        @Test("all tracks load once and are not reloaded while they are in memory")
        func loadAllTracks() async throws {
            let library = try TestLibrary()
            try library.addTrack("One")
            try library.addTrack("Two")
            let manager = library.libraryManager()

            await HideDuplicatesSetting.withAsync(false) { await manager.loadAllTracks() }
            #expect(manager.tracks.count == 2)

            try library.addTrack("Three")
            await HideDuplicatesSetting.withAsync(false) { await manager.loadAllTracks() }
            #expect(manager.tracks.count == 2)
        }

        @Test("the entity lists load on demand and hold the library's artists and albums")
        func refreshEntities() async throws {
            let library = try TestLibrary()
            try library.libSeedAlbum("Revolver", artist: "Beatles", trackCount: 2)
            let manager = library.libraryManager()

            await HideDuplicatesSetting.withAsync(false) { await manager.refreshEntitiesAsync() }

            #expect(manager.entitiesLoaded)
            #expect(manager.cachedArtistEntities.map(\.name).contains("Beatles"))
            #expect(manager.albumEntities.map(\.name).contains("Revolver"))
            #expect(manager.totalTrackCount == 2)
        }

        @Test("refreshing entities forgets the previous load and reads again")
        func refreshEntitiesReloads() async throws {
            let library = try TestLibrary()
            try library.libSeedAlbum("First", artist: "Band", trackCount: 1)
            let manager = library.libraryManager()
            await HideDuplicatesSetting.withAsync(false) { await manager.refreshEntitiesAsync() }
            let generation = manager.entityLoadGeneration

            try library.libSeedAlbum("Second", artist: "Other", trackCount: 1)
            await HideDuplicatesSetting.withAsync(false) { await manager.refreshEntitiesAsync() }

            #expect(manager.entityLoadGeneration > generation)
            #expect(manager.albumEntities.map(\.name).contains("Second"))
        }

        @Test("invalidating a pending load moves the generation on")
        func invalidatePendingLoad() throws {
            let manager = try TestLibrary().libraryManager()
            let before = manager.entityLoadGeneration
            manager.invalidatePendingEntityLoad()
            #expect(manager.entityLoadGeneration == before + 1)
        }

        @Test("an artist's artwork is swapped in place and unknown artists are ignored")
        func updateArtistArtwork() throws {
            let manager = try TestLibrary().libraryManager()
            manager.cachedArtistEntities = [
                ArtistEntity(name: "Beatles", trackCount: 3),
                ArtistEntity(name: "Other", trackCount: 1)
            ]

            manager.updateArtistEntityArtwork(name: "Beatles", artworkData: Data([1, 2]))
            manager.updateArtistEntityArtwork(name: "Nobody", artworkData: Data([9]))

            #expect(manager.cachedArtistEntities[0].artworkData == Data([1, 2]))
            #expect(manager.cachedArtistEntities[0].trackCount == 3)
            #expect(manager.cachedArtistEntities[1].artworkData == nil)
        }

        @Test("toggling duplicate visibility reloads the tracks and the category cache")
        func duplicateVisibilityChange() async throws {
            let library = try TestLibrary()
            try library.addTrack("One", genre: "Jazz")
            try library.addTrack("Two", genre: "Jazz")
            let manager = library.libraryManager()

            HideDuplicatesSetting.with(false) { manager.reloadForDuplicateVisibilityChange() }

            let tracksLoaded = await waitUntil { manager.tracks.count == 2 }
            let categoriesLoaded = await waitUntil { manager.libraryCategoriesLoaded }
            #expect(tracksLoaded)
            #expect(categoriesLoaded)
        }

        // MARK: - Initial scan threshold

        @Test("the threshold only counts during the onboarding scan")
        func thresholdOnlyDuringOnboarding() throws {
            let library = try TestLibrary()
            for index in 0..<Self.threshold { try library.addTrack("T\(index)") }
            let manager = library.libraryManager()

            HideDuplicatesSetting.with(false) { manager.checkInitialScanThreshold() }

            #expect(!manager.hasReachedInitialScanThreshold)
        }

        @Test("the threshold is reached at the track count and not before")
        func thresholdReached() throws {
            let library = try TestLibrary()
            for index in 0..<(Self.threshold - 1) { try library.addTrack("T\(index)") }
            let manager = library.libraryManager()
            manager.isInitialOnboardingScan = true

            HideDuplicatesSetting.with(false) { manager.checkInitialScanThreshold() }
            #expect(!manager.hasReachedInitialScanThreshold)

            try library.addTrack("One more")
            HideDuplicatesSetting.with(false) { manager.checkInitialScanThreshold() }
            #expect(manager.hasReachedInitialScanThreshold)
        }

        private static var threshold: Int { LibraryManager.initialScanTrackThreshold }

        // MARK: - Debounced reload

        @Test("a burst of reload requests collapses into one reload")
        func scheduledReload() async throws {
            let library = try TestLibrary()
            let manager = library.libraryManager()
            #expect(manager.folders.isEmpty)

            manager.scheduleLibraryReload(delay: 0.01)
            manager.scheduleLibraryReload(delay: 0.01)

            let reloaded = await waitUntil { manager.folders.count == 1 }
            #expect(reloaded)
        }

        // MARK: - Category cache

        @Test("categories load in the background and are cached by type")
        func loadCategories() async throws {
            let library = try TestLibrary()
            try library.addTrack("One", genre: "Jazz", year: "1995")
            try library.addTrack("Two", genre: "Folk", year: "1995")
            let manager = library.libraryManager()

            HideDuplicatesSetting.with(false) { manager.loadLibraryCategories() }
            let loaded = await waitUntil { manager.libraryCategoriesLoaded }

            #expect(loaded)
            let genres = manager.cachedLibraryCategories[.genres]?.map(\.name) ?? []
            #expect(Set(genres).isSuperset(of: ["Jazz", "Folk"]))
            #expect(manager.cachedLibraryCategories[.decades]?.map(\.name).contains("1990s") == true)
            #expect(manager.cachedLibraryCategories[.years]?.map(\.name).contains("1995") == true)
        }

        @Test("refreshing the category cache drops it and loads it again")
        func refreshCategories() async throws {
            let library = try TestLibrary()
            try library.addTrack("One", genre: "Jazz")
            let manager = library.libraryManager()
            manager.cachedLibraryCategories = [.genres: [LibraryFilterItem(name: "Stale", count: 1, filterType: .genres)]]
            manager.libraryCategoriesLoaded = true

            HideDuplicatesSetting.with(false) { manager.refreshLibraryCategories() }

            let reloaded = await waitUntil {
                manager.libraryCategoriesLoaded && manager.cachedLibraryCategories[.genres]?.map(\.name).contains("Jazz") == true
            }
            #expect(reloaded)
            #expect(manager.cachedLibraryCategories[.genres]?.map(\.name).contains("Stale") == false)
        }

        @Test("every filter type can be read from the database")
        func filterItemsFromDatabase() throws {
            let library = try TestLibrary()
            try library.libSeedAlbum("Revolver", artist: "Beatles", trackCount: 2, genre: "Rock", year: "1966")
            let manager = library.libraryManager()

            HideDuplicatesSetting.with(false) {
                // Album artists and composers need their own links, which this fixture does not make;
                // every type must still be readable.
                let linked: Set<LibraryFilterType> = [.artists, .albums, .genres, .decades, .years]
                for type in LibraryFilterType.allCases {
                    let items = manager.getLibraryFilterItemsFromDatabase(for: type)
                    if linked.contains(type) { #expect(!items.isEmpty, "\(type)") }
                }
                let genres = manager.getLibraryFilterItemsFromDatabase(for: .genres)
                #expect(genres.first { $0.name == "Rock" }?.count == 2)
                #expect(manager.getLibraryFilterItemsFromDatabase(for: .albums).first { $0.name == "Revolver" }?.count == 2)
            }
        }

        @Test("filter items are cached after the first read and give per-value counts")
        func filterItemsCaching() async throws {
            let library = try TestLibrary()
            try library.addTrack("One", genre: "Jazz")
            try library.addTrack("Two", genre: "Jazz")
            try library.addTrack("Three", genre: "Folk")
            let manager = library.libraryManager()

            await HideDuplicatesSetting.withAsync(false) {
                let first = await manager.libraryFilterItems(for: .genres)
                #expect(manager.cachedLibraryCategories[.genres] != nil)
                let second = await manager.libraryFilterItems(for: .genres)
                #expect(first.map(\.name) == second.map(\.name))
            }

            HideDuplicatesSetting.with(false) {
                #expect(manager.libraryFilterTrackCount(for: .genres, value: "Jazz") == 2)
                #expect(manager.libraryFilterTrackCount(for: .genres, value: "Folk") == 1)
                #expect(manager.libraryFilterTrackCount(for: .genres, value: "Polka") == 0)
            }
        }

        // MARK: - Reset

        @Test("resetting wipes the database and every in-memory copy of it")
        func resetAllData() async throws {
            let library = try TestLibrary()
            try library.libSeedAlbum("Revolver", artist: "Beatles", trackCount: 2)
            let manager = library.libraryManager()
            await HideDuplicatesSetting.withAsync(false) {
                manager.loadMusicLibrary()
                await manager.loadAllTracks()
                await manager.refreshEntitiesAsync()
            }
            #expect(manager.tracks.count == 2)
            #expect(manager.entitiesLoaded)

            try await manager.resetAllData()

            #expect(manager.tracks.isEmpty)
            #expect(manager.folders.isEmpty)
            #expect(manager.cachedArtistEntities.isEmpty)
            #expect(manager.cachedAlbumEntities.isEmpty)
            #expect(!manager.entitiesLoaded)
            #expect(manager.totalTrackCount == 0)
            #expect(manager.artistCount == 0)
            #expect(manager.albumCount == 0)
            #expect(try library.libInt("SELECT COUNT(*) FROM tracks") == 0)
        }
    }
}
