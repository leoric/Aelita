import Foundation
import GRDB
import Testing
@testable import Aelita

// The playlist manager's side of station collections: memory follows the database only when
// a write succeeds, and counts and pins stay in step.

private struct Collector {
    let library: TestLibrary
    let manager: LibraryManager
    let playlists: PlaylistManager

    init() throws {
        library = try TestLibrary()
        // A new library is seeded with pins; the tests want only the ones they make.
        try library.libClearPins()
        manager = library.libraryManager()
        playlists = PlaylistManager()
        playlists.libraryManager = manager
        playlists.loadPlaylists()
    }

    func addStations(_ names: [String]) async throws -> [RadioStation] {
        var saved: [RadioStation] = []
        for name in names {
            let station = RadioStation(name: name, streamURL: "https://radio.example/\(name).mp3")
            saved.append(try await library.manager.saveStation(station))
        }
        return saved
    }

    func collection(_ id: UUID) -> Playlist? { playlists.playlists.first { $0.id == id } }

    func names(_ id: UUID) -> [String] {
        collection(id).map { playlists.stations(in: $0).map(\.name) } ?? []
    }
}

extension SharedState {
    @Suite("Station collection manager")
    struct StationCollectionManagerTests {
        @Test("a collection is created with its stations in order")
        @MainActor
        func create() async throws {
            let collector = try Collector()
            let stations = try await collector.addStations(["a", "b"])
            let ids = stations.compactMap(\.id)

            let created = try #require(
                await collector.playlists.createStationCollection(name: "News", stationIds: ids.reversed())
            )

            #expect(collector.collection(created.id)?.trackCount == 2)
            #expect(collector.names(created.id) == ["b", "a"])
            #expect(collector.playlists.stationCollections.map(\.name) == ["News"])
            #expect(collector.playlists.collections(containing: stations) == [created.id])
            #expect(collector.playlists.collections(containing: []).isEmpty)
        }

        @Test("a collection that can't be saved leaves nothing behind")
        @MainActor
        func failedCreate() async throws {
            let collector = try Collector()
            let before = collector.playlists.playlists.count

            let created = await collector.playlists.createStationCollection(name: "Bad", stationIds: [999])

            #expect(created == nil)
            #expect(collector.playlists.playlists.count == before)
            #expect(try collector.library.libInt("SELECT COUNT(*) FROM playlists WHERE name = 'Bad'") == 0)
        }

        @Test("stations are added and removed, and the count follows")
        @MainActor
        func membership() async throws {
            let collector = try Collector()
            let stations = try await collector.addStations(["a", "b", "c"])
            let created = try #require(
                await collector.playlists.createStationCollection(name: "News", stationIds: [])
            )

            await collector.playlists.addStations(stations, to: created)
            #expect(collector.collection(created.id)?.trackCount == 3)

            await collector.playlists.removeStations([stations[1]], from: created)
            #expect(collector.collection(created.id)?.trackCount == 2)
            #expect(collector.names(created.id) == ["a", "c"])
        }

        @Test("an edit renames the collection and its pin; a failed one changes neither")
        @MainActor
        func update() async throws {
            let collector = try Collector()
            let ids = try await collector.addStations(["a", "b"]).compactMap(\.id)
            let created = try #require(
                await collector.playlists.createStationCollection(name: "News", stationIds: ids)
            )
            await collector.playlists.pinPlaylist(created)

            let saved = await collector.playlists.updateStationCollection(
                created, name: "Talk", stationIds: [ids[1]]
            )
            #expect(saved)
            #expect(collector.collection(created.id)?.name == "Talk")
            #expect(collector.collection(created.id)?.trackCount == 1)
            #expect(collector.manager.pinnedItems.first?.displayName == "Talk")

            let failed = await collector.playlists.updateStationCollection(
                created, name: "Broken", stationIds: [999]
            )
            #expect(!failed)
            #expect(collector.collection(created.id)?.name == "Talk")
            #expect(collector.names(created.id) == ["b"])
        }

        @Test("deleting a station updates every collection's count")
        @MainActor
        func stationDeleted() async throws {
            let collector = try Collector()
            let ids = try await collector.addStations(["a", "b"]).compactMap(\.id)
            let created = try #require(
                await collector.playlists.createStationCollection(name: "News", stationIds: ids)
            )
            try collector.library.libExec("DELETE FROM internet_radio WHERE id = ?", [ids[0]])

            await collector.playlists.refreshAllStationCollectionCounts()

            #expect(collector.collection(created.id)?.trackCount == 1)
        }

        @Test("the name dialog creates the collection, then clears itself")
        @MainActor
        func createFromModal() async throws {
            let collector = try Collector()
            let stations = try await collector.addStations(["a"])
            collector.playlists.showCreateStationCollectionModal(with: stations)
            collector.playlists.newStationCollectionName = "News"

            collector.playlists.createStationCollectionFromModal()
            let closed = await waitUntil { !collector.playlists.showingCreateStationCollectionModal }

            #expect(closed)
            #expect(collector.playlists.stationsToAddToNewCollection.isEmpty)
            #expect(collector.playlists.stationCollections.map(\.trackCount) == [1])
        }
    }
}
