import AppKit
import Foundation
import GRDB
import Testing
@testable import Aelita

private func station(_ name: String, url: String? = nil, uuid: String? = nil) -> RadioStation {
    var station = RadioStation(name: name, streamURL: url ?? "https://radio.example/\(name.lowercased()).mp3")
    station.stationUUID = uuid
    return station
}

/// A 4x4 PNG, enough for the thumbnail cache to decode and redraw.
private func savedID(_ library: TestLibrary, _ station: RadioStation) async throws -> Int64 {
    let saved = try await library.manager.saveStation(station)
    return try #require(saved.id)
}

private func pngData() throws -> Data {
    let representation = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: 4,
        pixelsHigh: 4,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ))
    return try #require(representation.representation(using: .png, properties: [:]))
}

// MARK: - Persistence

@Suite("Internet radio persistence")
struct InternetRadioPersistenceTests {
    private func playlistName(_ library: TestLibrary, _ id: UUID) throws -> String? {
        try library.queue.read { db in
            try String.fetchOne(db, sql: "SELECT name FROM playlists WHERE id = ?", arguments: [id.uuidString])
        }
    }

    private func names(_ stations: [RadioStation]) -> [String] { stations.map(\.name) }

    // MARK: Stations

    @Test("saving assigns an id and stamps the dates, and the station loads back whole")
    func saveAndLoad() async throws {
        let library = try TestLibrary()
        var draft = station("Jazz FM")
        draft.description = "All jazz"
        draft.tags = "jazz,smooth"
        draft.country = "France"
        draft.countryCode = "FR"
        draft.language = "french"
        draft.codec = "MP3"
        draft.bitrate = 128
        draft.votes = 42
        draft.homepageURL = "https://jazz.example"
        draft.faviconURL = "https://jazz.example/icon.png"
        draft.stationUUID = "uuid-1"
        draft.artworkData = Data([1, 2, 3])

        let saved = try await library.manager.saveStation(draft)

        let id = try #require(saved.id)
        let loaded = try #require(library.manager.loadStation(id: id))
        #expect(loaded.name == "Jazz FM")
        #expect(loaded.streamURL == draft.streamURL)
        #expect(loaded.description == "All jazz")
        #expect(loaded.tags == "jazz,smooth")
        #expect(loaded.country == "France")
        #expect(loaded.countryCode == "FR")
        #expect(loaded.language == "french")
        #expect(loaded.codec == "MP3")
        #expect(loaded.bitrate == 128)
        #expect(loaded.votes == 42)
        #expect(loaded.homepageURL == "https://jazz.example")
        #expect(loaded.faviconURL == "https://jazz.example/icon.png")
        #expect(loaded.stationUUID == "uuid-1")
        #expect(loaded.artworkData == Data([1, 2, 3]))
        #expect(loaded.playCount == 0)
        #expect(loaded.lastPlayed == nil)
        #expect(loaded.dateAdded != nil)
        #expect(loaded.dateModified != nil)
    }

    @Test("saving an existing station updates it in place")
    func saveUpdates() async throws {
        let library = try TestLibrary()
        var saved = try await library.manager.saveStation(station("Old Name"))
        saved.name = "New Name"
        try await library.manager.saveStation(saved)

        #expect(names(library.manager.loadAllStations()) == ["New Name"])
    }

    @Test("a missing station loads as nil")
    func loadMissing() throws {
        let library = try TestLibrary()
        #expect(library.manager.loadStation(id: 9_999) == nil)
        #expect(library.manager.loadAllStations().isEmpty)
    }

    @Test("stations are listed by name, and summaries leave the artwork out")
    func listing() async throws {
        let library = try TestLibrary()
        var charlie = station("Charlie")
        charlie.artworkData = Data(repeating: 7, count: 64)
        try await library.manager.saveStation(charlie)
        try await library.manager.saveStation(station("Alpha"))
        try await library.manager.saveStation(station("Bravo"))

        #expect(names(library.manager.loadAllStations()) == ["Alpha", "Bravo", "Charlie"])

        let summaries = library.manager.loadStationSummaries()
        #expect(names(summaries) == ["Alpha", "Bravo", "Charlie"])
        #expect(summaries.allSatisfy { $0.artworkData == nil })
        #expect(library.manager.loadAllStations().last?.artworkData != nil)
    }

    @Test("artwork only fills a blank, and says whether it did")
    func artworkFillsBlank() async throws {
        let library = try TestLibrary()
        let saved = try await library.manager.saveStation(station("Blank"))
        let id = try #require(saved.id)

        let first = try await library.manager.updateStationArtwork(id: id, artwork: Data([1]))
        let second = try await library.manager.updateStationArtwork(id: id, artwork: Data([2]))
        let unknown = try await library.manager.updateStationArtwork(id: 9_999, artwork: Data([3]))

        #expect(first)
        #expect(!second)
        #expect(!unknown)
        #expect(library.manager.loadStation(id: id)?.artworkData == Data([1]))
    }

    @Test("editing changes the editable columns and leaves statistics and artwork alone")
    func updateDetails() async throws {
        let library = try TestLibrary()
        var draft = station("Before")
        draft.artworkData = Data([9])
        draft.playCount = 5
        let saved = try await library.manager.saveStation(draft)
        let id = try #require(saved.id)

        try await library.manager.updateStationDetails(
            id: id, name: "After", streamURL: "https://after.example/live", description: "New text", artwork: nil
        )

        let edited = try #require(library.manager.loadStation(id: id))
        #expect(edited.name == "After")
        #expect(edited.streamURL == "https://after.example/live")
        #expect(edited.description == "New text")
        #expect(edited.artworkData == Data([9]))
        #expect(edited.playCount == 5)
    }

    @Test("an edit can replace the artwork or clear it")
    func updateDetailsArtwork() async throws {
        let library = try TestLibrary()
        var draft = station("Art")
        draft.artworkData = Data([1])
        let id = try await savedID(library, draft)

        try await library.manager.updateStationDetails(
            id: id, name: "Art", streamURL: draft.streamURL, description: nil, artwork: .some(Data([2]))
        )
        #expect(library.manager.loadStation(id: id)?.artworkData == Data([2]))

        try await library.manager.updateStationDetails(
            id: id, name: "Art", streamURL: draft.streamURL, description: nil, artwork: .some(nil)
        )
        #expect(library.manager.loadStation(id: id)?.artworkData == nil)
    }

    @Test("editing a station that was deleted meanwhile fails")
    func updateDetailsMissing() async throws {
        let library = try TestLibrary()
        await #expect(throws: StationCollectionError.self) {
            try await library.manager.updateStationDetails(
                id: 9_999, name: "Ghost", streamURL: "https://ghost.example", description: nil, artwork: nil
            )
        }
    }

    @Test("deleting reports the stations that existed")
    func deleteStations() async throws {
        let library = try TestLibrary()
        let first = try await savedID(library, station("One"))
        let second = try await savedID(library, station("Two"))
        let third = try await savedID(library, station("Three"))

        let deleted = try await library.manager.deleteStations(ids: [first, second, 9_999])

        #expect(deleted == [first, second])
        #expect(library.manager.loadAllStations().compactMap(\.id) == [third])
        let none = try await library.manager.deleteStations(ids: [9_999])
        let nothing = try await library.manager.deleteStations(ids: [])
        #expect(none.isEmpty)
        #expect(nothing.isEmpty)
    }

    @Test("plays are counted in the database and stamp the last played date")
    func playCount() async throws {
        let library = try TestLibrary()
        let id = try await savedID(library, station("Counted"))

        try await library.manager.incrementStationPlayCount(id: id)
        try await library.manager.incrementStationPlayCount(id: id)

        let loaded = try #require(library.manager.loadStation(id: id))
        #expect(loaded.playCount == 2)
        #expect(loaded.lastPlayed != nil)
    }

    @Test("known identities are the non-empty UUIDs and every stream URL")
    func existingIdentities() async throws {
        let library = try TestLibrary()
        try await library.manager.saveStation(station("One", url: "https://one.example", uuid: "uuid-one"))
        try await library.manager.saveStation(station("Two", url: "https://two.example", uuid: ""))
        try await library.manager.saveStation(station("Three", url: "https://three.example", uuid: nil))

        let identities = library.manager.existingStationIdentities()

        #expect(identities.uuids == ["uuid-one"])
        #expect(identities.urls == ["https://one.example", "https://two.example", "https://three.example"])
    }

    // MARK: Collections

    private func makeStations(_ library: TestLibrary, _ names: [String]) async throws -> [Int64] {
        var ids: [Int64] = []
        for name in names {
            ids.append(try await savedID(library, station(name)))
        }
        return ids
    }

    @Test("a collection keeps its stations in the order given, without repeats")
    func createCollection() async throws {
        let library = try TestLibrary()
        let ids = try await makeStations(library, ["S1", "S2", "S3"])
        let collection = Playlist(stationCollectionNamed: "Jazz")

        try await library.manager.createStationCollection(collection, orderedStationIds: [ids[2], ids[0], ids[1], ids[0]])

        #expect(names(library.manager.loadStations(forPlaylist: collection.id)) == ["S3", "S1", "S2"])
        #expect(library.manager.getStationCollectionCounts()[collection.id] == 3)
        #expect(try playlistName(library, collection.id) == "Jazz")
    }

    @Test("collections that hold every given station are found")
    func collectionsContainingAll() async throws {
        let library = try TestLibrary()
        let ids = try await makeStations(library, ["S1", "S2", "S3"])
        let wide = Playlist(stationCollectionNamed: "Wide")
        let pair = Playlist(stationCollectionNamed: "Pair")
        let single = Playlist(stationCollectionNamed: "Single")
        try await library.manager.createStationCollection(wide, orderedStationIds: ids)
        try await library.manager.createStationCollection(pair, orderedStationIds: [ids[0], ids[1]])
        try await library.manager.createStationCollection(single, orderedStationIds: [ids[0]])

        #expect(library.manager.collectionIds(containingAll: [ids[0], ids[1]]) == [wide.id, pair.id])
        #expect(library.manager.collectionIds(containingAll: [ids[0]]) == [wide.id, pair.id, single.id])
        #expect(library.manager.collectionIds(containingAll: [ids[2], ids[2]]) == [wide.id])
        #expect(library.manager.collectionIds(containingAll: [ids[0], 9_999]).isEmpty)
        #expect(library.manager.collectionIds(containingAll: []).isEmpty)

        let counts = library.manager.getStationCollectionCounts()
        #expect(counts == [wide.id: 3, pair.id: 2, single.id: 1])
    }

    @Test("adding appends after the last position and skips stations already in")
    func addStations() async throws {
        let library = try TestLibrary()
        let ids = try await makeStations(library, ["S1", "S2", "S3", "S4"])
        let collection = Playlist(stationCollectionNamed: "Mix")
        try await library.manager.createStationCollection(collection, orderedStationIds: [ids[0], ids[1]])

        try await library.manager.addStations([ids[1], ids[3], ids[2]], toCollection: collection.id)

        #expect(names(library.manager.loadStations(forPlaylist: collection.id)) == ["S1", "S2", "S4", "S3"])
    }

    @Test("adding to an empty collection starts at the front")
    func addToEmptyCollection() async throws {
        let library = try TestLibrary()
        let ids = try await makeStations(library, ["S1", "S2"])
        let collection = Playlist(stationCollectionNamed: "Empty")
        try await library.manager.createStationCollection(collection, orderedStationIds: [])

        try await library.manager.addStations([ids[1], ids[0]], toCollection: collection.id)

        #expect(names(library.manager.loadStations(forPlaylist: collection.id)) == ["S2", "S1"])
    }

    @Test("removing keeps the relative order of what is left")
    func removeStations() async throws {
        let library = try TestLibrary()
        let ids = try await makeStations(library, ["S1", "S2", "S3", "S4"])
        let collection = Playlist(stationCollectionNamed: "Mix")
        try await library.manager.createStationCollection(collection, orderedStationIds: ids)

        try await library.manager.removeStations([ids[0], ids[2]], fromCollection: collection.id)

        #expect(names(library.manager.loadStations(forPlaylist: collection.id)) == ["S2", "S4"])
        #expect(library.manager.getStationCollectionCounts()[collection.id] == 2)
    }

    @Test("updating a collection renames it and replaces its membership together")
    func updateCollection() async throws {
        let library = try TestLibrary()
        let ids = try await makeStations(library, ["S1", "S2", "S3"])
        let collection = Playlist(stationCollectionNamed: "Before")
        try await library.manager.createStationCollection(collection, orderedStationIds: [ids[0], ids[1]])

        try await library.manager.updateStationCollection(
            playlistId: collection.id, name: "After", orderedStationIds: [ids[2], ids[0]]
        )

        #expect(try playlistName(library, collection.id) == "After")
        #expect(names(library.manager.loadStations(forPlaylist: collection.id)) == ["S3", "S1"])
    }

    @Test("updating a collection that no longer exists fails")
    func updateMissingCollection() async throws {
        let library = try TestLibrary()
        await #expect(throws: StationCollectionError.self) {
            try await library.manager.updateStationCollection(playlistId: UUID(), name: "Ghost", orderedStationIds: [])
        }
    }

    @Test("a collection nobody has filled has no stations")
    func unknownCollection() throws {
        let library = try TestLibrary()
        #expect(library.manager.loadStations(forPlaylist: UUID()).isEmpty)
        #expect(library.manager.getStationCollectionCounts().isEmpty)
    }
}

// MARK: - Model

@Suite("Radio station model")
struct RadioStationModelTests {
    @Test("only http and https streams with a host are playable")
    func playableURL() {
        #expect(station("A", url: "https://radio.example/live").playableURL?.absoluteString == "https://radio.example/live")
        #expect(station("A", url: "http://radio.example:8000/stream").playableURL != nil)
        #expect(station("A", url: "  HTTPS://radio.example/live \n").playableURL != nil)
        #expect(station("A", url: "ftp://radio.example/live").playableURL == nil)
        #expect(station("A", url: "radio.example/live").playableURL == nil)
        #expect(station("A", url: "").playableURL == nil)
    }

    @Test("dates that are missing sort as the oldest")
    func sortableDates() {
        var blank = station("Blank")
        #expect(blank.sortableDateAdded == .distantPast)
        #expect(blank.sortableLastPlayed == .distantPast)

        let now = Date()
        blank.dateAdded = now
        blank.lastPlayed = now
        #expect(blank.sortableDateAdded == now)
        #expect(blank.sortableLastPlayed == now)
    }

    @Test("the artwork version follows the modification date")
    func artworkVersion() {
        var model = station("Versioned")
        #expect(model.artworkVersion == Int64(Date.distantPast.timeIntervalSince1970 * 1000))

        model.dateModified = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(model.artworkVersion == 1_700_000_000_000)

        model.dateModified = Date(timeIntervalSince1970: 1_700_000_001)
        #expect(model.artworkVersion == 1_700_000_001_000)
    }

    @Test("the artwork cache identity is stable until the station or its artwork changes")
    func artworkCacheID() {
        var first = station("First")
        first.id = 1
        first.dateModified = Date(timeIntervalSince1970: 1_700_000_000)
        var same = first
        var edited = first
        edited.dateModified = Date(timeIntervalSince1970: 1_700_000_100)
        var other = first
        other.id = 2

        #expect(first.artworkCacheID == same.artworkCacheID)
        #expect(first.artworkCacheID != edited.artworkCacheID)
        #expect(first.artworkCacheID != other.artworkCacheID)

        same.id = nil
        #expect(same.artworkCacheID != first.artworkCacheID)
    }

    @Test("stations are equal when what the list shows is equal")
    func equality() {
        var left = station("Same")
        left.id = 1
        var right = left
        #expect(left == right)

        right.name = "Different"
        #expect(left != right)

        right = left
        right.playCount = 3
        #expect(left != right)

        right = left
        right.lastPlayed = Date()
        #expect(left != right)

        right = left
        right.streamURL = "https://other.example"
        #expect(left != right)

        right = left
        right.description = "Described"
        #expect(left != right)

        // Artwork compares by presence, not by bytes.
        right = left
        left.artworkData = Data([1])
        #expect(left != right)
        right.artworkData = Data([2])
        #expect(left == right)

        // Fields the list does not show are ignored.
        right.tags = "ignored"
        #expect(left == right)
    }

    @Test("every sort field has a name and sorts stations in its own order")
    func sortFields() {
        var older = station("beta")
        older.dateAdded = Date(timeIntervalSince1970: 100)
        older.playCount = 9
        older.lastPlayed = Date(timeIntervalSince1970: 500)
        var newer = station("Alpha 10")
        newer.dateAdded = Date(timeIntervalSince1970: 200)
        newer.playCount = 1
        var middle = station("Alpha 2")
        middle.dateAdded = Date(timeIntervalSince1970: 150)
        middle.playCount = 4
        middle.lastPlayed = Date(timeIntervalSince1970: 900)
        let stations = [older, newer, middle]

        for field in StationSortField.allCases {
            #expect(!field.displayName.isEmpty)
        }

        // Names compare the way Finder does: "Alpha 2" before "Alpha 10".
        #expect(stations.sorted(using: StationSortField.name.comparator(ascending: true)).map(\.name) == ["Alpha 2", "Alpha 10", "beta"])
        #expect(stations.sorted(using: StationSortField.name.comparator(ascending: false)).map(\.name) == ["beta", "Alpha 10", "Alpha 2"])
        #expect(stations.sorted(using: StationSortField.dateAdded.comparator(ascending: true)).map(\.name) == ["beta", "Alpha 2", "Alpha 10"])
        #expect(stations.sorted(using: StationSortField.playCount.comparator(ascending: false)).map(\.name) == ["beta", "Alpha 2", "Alpha 10"])
        // Never played sorts as oldest, so a descending sort leads with the latest play.
        #expect(stations.sorted(using: StationSortField.lastPlayed.comparator(ascending: false)).map(\.name) == ["Alpha 2", "beta", "Alpha 10"])
    }

    @Test("a table comparator maps back to its sort field")
    func sortFieldFromComparator() {
        for field in StationSortField.allCases {
            #expect(StationSortField.from(field.comparator(ascending: false)) == field)
        }
        #expect(StationSortField.from(KeyPathComparator(\RadioStation.streamURL, order: .forward)) == nil)
    }

    @Test("thumbnails are decoded once per artwork version")
    func thumbnailCache() throws {
        var withArtwork = station("Pictured")
        withArtwork.id = 77
        withArtwork.artworkData = try pngData()
        withArtwork.dateModified = Date(timeIntervalSince1970: 1_700_000_000)

        let thumbnail = try #require(StationArtworkCache.image(for: withArtwork))
        #expect(thumbnail.size.width > 0)
        #expect(thumbnail.size.width == thumbnail.size.height)
        #expect(StationArtworkCache.image(for: withArtwork) === thumbnail)
        #expect(withArtwork.artworkImage === thumbnail)

        // An edit changes the version, so the old thumbnail is not reused.
        var edited = withArtwork
        edited.dateModified = Date(timeIntervalSince1970: 1_700_000_500)
        #expect(StationArtworkCache.image(for: edited) !== thumbnail)
    }

    @Test("stations without usable artwork have no thumbnail")
    func thumbnailMissing() {
        var none = station("None")
        none.id = 78
        #expect(StationArtworkCache.image(for: none) == nil)

        none.artworkData = Data()
        #expect(StationArtworkCache.image(for: none) == nil)

        none.artworkData = Data([0, 1, 2, 3])
        #expect(StationArtworkCache.image(for: none) == nil)
    }
}
