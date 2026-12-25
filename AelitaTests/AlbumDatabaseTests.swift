import Foundation
import GRDB
import Testing
@testable import Aelita

// These tests run the app's real queries against an in-memory database built with the app's real
// schema. They cover the data path behind the "same album title, different artists" bug: the sidebar
// lists one item per album id, and the track list for a selected item is resolved by album id.
extension SharedState {
    @Suite("Same-titled albums in the database")
    struct SameTitledAlbumDatabaseTests {
        private func titles(_ tracks: [Track]) -> Set<String> {
            Set(tracks.map(\.title))
        }

        // MARK: - Sidebar items

        @Test("each album with the same title becomes its own sidebar item carrying its album id")
        func filterItemsPerAlbum() throws {
            let library = try TestLibrary()
            let ids = try library.seedGreatestHits()

            let items = HideDuplicatesSetting.with(false) { library.manager.getAlbumFilterItems() }

            let hits = items.filter { $0.name == "Greatest Hits" }
            #expect(hits.count == 2)
            #expect(Set(hits.compactMap(\.albumId)) == [ids.hitsA, ids.hitsB])
            #expect(Set(hits.map(\.id)).count == 2)

            let countsById = Dictionary(uniqueKeysWithValues: hits.compactMap { item in item.albumId.map { ($0, item.count) } })
            #expect(countsById[ids.hitsA] == 2)
            #expect(countsById[ids.hitsB] == 1)

            let other = try #require(items.first { $0.name == "Other Album" })
            #expect(other.albumId == ids.other)
            #expect(other.count == 1)
        }

        @Test("the two same-titled items are distinct as values, so a selection change is detectable")
        func filterItemsAreDistinctValues() throws {
            let library = try TestLibrary()
            _ = try library.seedGreatestHits()

            let items = HideDuplicatesSetting.with(false) { library.manager.getAlbumFilterItems() }
            let hits = items.filter { $0.name == "Greatest Hits" }
            #expect(hits.count == 2)
            #expect(hits[0] != hits[1])
            #expect(Set(hits).count == 2)
        }

        @Test("albums with no tracks are not listed")
        func emptyAlbumsAreHidden() throws {
            let library = try TestLibrary()
            try library.addAlbum("Empty", totalTracks: 0)
            let items = HideDuplicatesSetting.with(false) { library.manager.getAlbumFilterItems() }
            #expect(items.isEmpty)
        }

        @Test("tracks without an album are collected under 'Unknown Album' without an album id")
        func unknownAlbumItem() throws {
            let library = try TestLibrary()
            try library.addTrack("Loose 1")
            try library.addTrack("Loose 2")

            let items = HideDuplicatesSetting.with(false) { library.manager.getAlbumFilterItems() }
            let unknown = try #require(items.first)
            #expect(items.count == 1)
            #expect(unknown.name == "Unknown Album")
            #expect(unknown.albumId == nil)
            #expect(unknown.count == 2)
        }

        @Test("with duplicates hidden, counts follow the live non-duplicate tracks")
        func hideDuplicatesChangesCounts() throws {
            let library = try TestLibrary()
            let albumId = try library.addAlbum("Greatest Hits", totalTracks: 2)
            try library.addTrack("One", album: "Greatest Hits", albumId: albumId)
            try library.addTrack("One (dup)", album: "Greatest Hits", albumId: albumId, isDuplicate: true)

            let hidden = HideDuplicatesSetting.with(true) { library.manager.getAlbumFilterItems() }
            #expect(hidden.first { $0.albumId == albumId }?.count == 1)

            let shown = HideDuplicatesSetting.with(false) { library.manager.getAlbumFilterItems() }
            #expect(shown.first { $0.albumId == albumId }?.count == 2)
        }

        @Test("with duplicates hidden, an album made only of duplicates disappears")
        func onlyDuplicatesDisappear() throws {
            let library = try TestLibrary()
            let albumId = try library.addAlbum("Dupes", totalTracks: 1)
            try library.addTrack("Dupe", album: "Dupes", albumId: albumId, isDuplicate: true)

            let items = HideDuplicatesSetting.with(true) { library.manager.getAlbumFilterItems() }
            #expect(items.contains { $0.albumId == albumId } == false)
        }

        // MARK: - Track list for a selected album

        @Test("REGRESSION: selecting a same-titled album by id returns only that album's tracks")
        func tracksByAlbumId() throws {
            let library = try TestLibrary()
            let ids = try library.seedGreatestHits()

            HideDuplicatesSetting.with(false) {
                let forA = library.manager.getTracksByFilterType(.albums, value: "Greatest Hits", albumId: ids.hitsA)
                let forB = library.manager.getTracksByFilterType(.albums, value: "Greatest Hits", albumId: ids.hitsB)
                #expect(titles(forA) == ["A One", "A Two"])
                #expect(titles(forB) == ["B One"])
                #expect(forA.allSatisfy { $0.albumId == ids.hitsA })
                #expect(forB.allSatisfy { $0.albumId == ids.hitsB })
            }
        }

        @Test("switching the selection between same-titled albums and back keeps returning the right tracks")
        func switchingBetweenAlbums() throws {
            let library = try TestLibrary()
            let ids = try library.seedGreatestHits()

            HideDuplicatesSetting.with(false) {
                let sequence: [(Int64, Set<String>)] = [
                    (ids.hitsA, ["A One", "A Two"]),
                    (ids.hitsB, ["B One"]),
                    (ids.hitsA, ["A One", "A Two"]),
                    (ids.other, ["C One"]),
                    (ids.hitsB, ["B One"]),
                    (ids.hitsB, ["B One"])
                ]
                for (albumId, expected) in sequence {
                    let name = albumId == ids.other ? "Other Album" : "Greatest Hits"
                    let tracks = library.manager.getTracksByFilterType(.albums, value: name, albumId: albumId)
                    #expect(titles(tracks) == expected)
                }
            }
        }

        @Test("the album id wins over a conflicting title")
        func albumIdWinsOverTitle() throws {
            let library = try TestLibrary()
            let ids = try library.seedGreatestHits()

            let tracks = HideDuplicatesSetting.with(false) {
                library.manager.getTracksByFilterType(.albums, value: "Some Other Title", albumId: ids.hitsB)
            }
            #expect(titles(tracks) == ["B One"])
        }

        @Test("without an album id the title is used, which spans every album with that title")
        func titleFallbackSpansAlbums() throws {
            let library = try TestLibrary()
            _ = try library.seedGreatestHits()

            let tracks = HideDuplicatesSetting.with(false) {
                library.manager.getTracksByFilterType(.albums, value: "Greatest Hits")
            }
            #expect(titles(tracks) == ["A One", "A Two", "B One"])
        }

        @Test("an unknown album id yields no tracks")
        func unknownAlbumId() throws {
            let library = try TestLibrary()
            _ = try library.seedGreatestHits()

            let tracks = HideDuplicatesSetting.with(false) {
                library.manager.getTracksByFilterType(.albums, value: "Greatest Hits", albumId: 9_999)
            }
            #expect(tracks.isEmpty)
        }

        @Test("tracks come back ordered by title")
        func orderedByTitle() throws {
            let library = try TestLibrary()
            let albumId = try library.addAlbum("Album", totalTracks: 3)
            try library.addTrack("Charlie", album: "Album", albumId: albumId)
            try library.addTrack("Alpha", album: "Album", albumId: albumId)
            try library.addTrack("Bravo", album: "Album", albumId: albumId)

            let tracks = HideDuplicatesSetting.with(false) {
                library.manager.getTracksByFilterType(.albums, value: "Album", albumId: albumId)
            }
            #expect(tracks.map(\.title) == ["Alpha", "Bravo", "Charlie"])
        }

        @Test("duplicates are left out of an album's tracks only when the setting is on")
        func hideDuplicatesInTracks() throws {
            let library = try TestLibrary()
            let albumId = try library.addAlbum("Album", totalTracks: 2)
            try library.addTrack("Keep", album: "Album", albumId: albumId)
            try library.addTrack("Dup", album: "Album", albumId: albumId, isDuplicate: true)

            let hidden = HideDuplicatesSetting.with(true) {
                library.manager.getTracksByFilterType(.albums, value: "Album", albumId: albumId)
            }
            let shown = HideDuplicatesSetting.with(false) {
                library.manager.getTracksByFilterType(.albums, value: "Album", albumId: albumId)
            }
            #expect(titles(hidden) == ["Keep"])
            #expect(titles(shown) == ["Keep", "Dup"])
        }

        @Test("the filter item's album id feeds straight into the track query")
        func itemToTracks() throws {
            let library = try TestLibrary()
            let ids = try library.seedGreatestHits()

            HideDuplicatesSetting.with(false) {
                let items = library.manager.getAlbumFilterItems().filter { $0.name == "Greatest Hits" }
                for item in items {
                    let tracks = library.manager.getTracksByFilterType(item.filterType, value: item.name, albumId: item.albumId)
                    #expect(tracks.count == item.count)
                    #expect(tracks.allSatisfy { $0.albumId == item.albumId })
                }
                #expect(Set(items.compactMap(\.albumId)) == [ids.hitsA, ids.hitsB])
            }
        }

        // MARK: - Home grid

        @Test("the album grid lists same-titled albums separately, each with its own artist")
        func albumEntities() throws {
            let library = try TestLibrary()
            let ids = try library.seedGreatestHits()
            try library.addAlbum("Empty", totalTracks: 0)

            let entities = HideDuplicatesSetting.with(false) { library.manager.getAlbumEntities() }

            let hits = entities.filter { $0.name == "Greatest Hits" }
            #expect(hits.count == 2)
            #expect(Set(hits.map(\.id)).count == 2)
            #expect(Set(hits.compactMap(\.albumId)) == [ids.hitsA, ids.hitsB])

            let byId = Dictionary(uniqueKeysWithValues: hits.compactMap { entity in entity.albumId.map { ($0, entity) } })
            #expect(byId[ids.hitsA]?.artistName == "Artist A")
            #expect(byId[ids.hitsA]?.trackCount == 2)
            #expect(byId[ids.hitsB]?.artistName == "Artist B")
            #expect(byId[ids.hitsB]?.trackCount == 1)

            #expect(entities.contains { $0.name == "Empty" } == false)
            #expect(entities.count == 3)
        }

        @Test("the album grid honours the hide-duplicates setting")
        func albumEntitiesHideDuplicates() throws {
            let library = try TestLibrary()
            let albumId = try library.addAlbum("Album", totalTracks: 2)
            try library.addTrack("Keep", album: "Album", albumId: albumId)
            try library.addTrack("Dup", album: "Album", albumId: albumId, isDuplicate: true)

            let hidden = HideDuplicatesSetting.with(true) { library.manager.getAlbumEntities() }
            let shown = HideDuplicatesSetting.with(false) { library.manager.getAlbumEntities() }
            #expect(hidden.first?.trackCount == 1)
            #expect(shown.first?.trackCount == 2)
        }

        @Test("an album falls back to the track artist when no album artist is tagged")
        func albumEntityArtistFallback() throws {
            let library = try TestLibrary()
            let albumId = try library.addAlbum("Album", totalTracks: 1)
            try library.addTrack("Song", album: "Album", albumId: albumId, artist: "Track Artist", albumArtist: nil)

            let entities = HideDuplicatesSetting.with(false) { library.manager.getAlbumEntities() }
            #expect(entities.first?.artistName == "Track Artist")
        }
    }
}

// MARK: - Other filter types against real rows

extension SharedState {
    @Suite("Filter queries against the database")
    struct FilterQueryDatabaseTests {
        private func titles(_ tracks: [Track]) -> Set<String> { Set(tracks.map(\.title)) }

        @Test("genres match exactly and the unknown bucket also covers empty genres")
        func genres() throws {
            let library = try TestLibrary()
            try library.addTrack("Rock 1", genre: "Rock")
            try library.addTrack("Jazz 1", genre: "Jazz")
            try library.addTrack("Blank", genre: "")
            try library.addTrack("Placeholder", genre: "Unknown Genre")

            HideDuplicatesSetting.with(false) {
                #expect(titles(library.manager.getTracksByFilterType(.genres, value: "Rock")) == ["Rock 1"])
                #expect(titles(library.manager.getTracksByFilterType(.genres, value: "Unknown Genre")) == ["Blank", "Placeholder"])
                #expect(library.manager.getTracksByFilterType(.genres, value: "Nope").isEmpty)
            }
        }

        @Test("years match exactly and the unknown bucket also covers empty years")
        func years() throws {
            let library = try TestLibrary()
            try library.addTrack("Nineties", year: "1994")
            try library.addTrack("Noughties", year: "2003")
            try library.addTrack("Blank", year: "")
            try library.addTrack("Placeholder", year: "Unknown Year")

            HideDuplicatesSetting.with(false) {
                #expect(titles(library.manager.getTracksByFilterType(.years, value: "1994")) == ["Nineties"])
                #expect(titles(library.manager.getTracksByFilterType(.years, value: "Unknown Year")) == ["Blank", "Placeholder"])
            }
        }

        @Test("decades cover ten years inclusive, the unknown decade covers missing years")
        func decades() throws {
            let library = try TestLibrary()
            try library.addTrack("y1989", year: "1989")
            try library.addTrack("y1990", year: "1990")
            try library.addTrack("y1999", year: "1999")
            try library.addTrack("y2000", year: "2000")
            try library.addTrack("blank", year: "")
            try library.addTrack("placeholder", year: "Unknown Year")

            HideDuplicatesSetting.with(false) {
                #expect(titles(library.manager.getTracksByFilterType(.decades, value: "1990s")) == ["y1990", "y1999"])
                #expect(titles(library.manager.getTracksByFilterType(.decades, value: "2000s")) == ["y2000"])
                #expect(titles(library.manager.getTracksByFilterType(.decades, value: "Unknown Decade")) == ["blank", "placeholder"])
                #expect(library.manager.getTracksByFilterType(.decades, value: "garbage").isEmpty)
            }
        }

        @Test("the unknown artist is matched by the stored placeholder, a missing artist yields nothing")
        func artists() throws {
            let library = try TestLibrary()
            try library.addTrack("Mystery", artist: "Unknown Artist")
            try library.addTrack("Known", artist: "Someone")

            HideDuplicatesSetting.with(false) {
                #expect(titles(library.manager.getTracksByFilterType(.artists, value: "Unknown Artist")) == ["Mystery"])
                #expect(library.manager.getTracksByFilterType(.artists, value: "Nobody").isEmpty)
            }
        }

        @Test("the unknown album artist and composer use their own columns")
        func albumArtistAndComposer() throws {
            let library = try TestLibrary()
            try library.addTrack("Unknown AA", albumArtist: "Unknown Album Artist")
            try library.addTrack("Known AA", albumArtist: "Someone")

            HideDuplicatesSetting.with(false) {
                #expect(titles(library.manager.getTracksByFilterType(.albumArtists, value: "Unknown Album Artist")) == ["Unknown AA"])
                // Every seeded track has the composer "Composer", so nothing carries the placeholder.
                #expect(library.manager.getTracksByFilterType(.composers, value: "Unknown Composer").isEmpty)
            }
        }
    }
}

// MARK: - Pinned albums

// A fresh library already holds a few default pins (Artists and Albums categories, Favorites and
// Most Played), so these tests look only at the library pins they create themselves.
extension SharedState {
    @Suite("Pinned items in the database")
    struct PinnedItemDatabaseTests {
        private func albumPin(_ title: String, albumId: Int64?) -> PinnedItem {
            PinnedItem(filterType: .albums, filterValue: title, displayName: title, albumId: albumId)
        }

        private func libraryPins(_ library: TestLibrary) async throws -> [PinnedItem] {
            try await library.manager.getPinnedItems().filter { $0.itemType == .library }
        }

        @Test("a new library comes with the default pins")
        func defaultPins() async throws {
            let library = try TestLibrary()
            let pins = try await library.manager.getPinnedItems()
            let categories = Set(pins.filter { $0.itemType == .category }.compactMap(\.filterType))
            #expect(categories == [.artists, .albums])
            #expect(pins.filter { $0.itemType == .library }.isEmpty)
        }

        @Test("two same-titled albums can both be pinned")
        func pinBothAlbums() async throws {
            let library = try TestLibrary()
            let ids = try library.seedGreatestHits()

            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: ids.hitsA))
            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: ids.hitsB))

            let pins = try await libraryPins(library)
            #expect(pins.count == 2)
            #expect(Set(pins.compactMap(\.albumId)) == [ids.hitsA, ids.hitsB])
        }

        @Test("pinning the same album twice keeps one pin")
        func pinTwiceDeduplicates() async throws {
            let library = try TestLibrary()
            let ids = try library.seedGreatestHits()

            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: ids.hitsA))
            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: ids.hitsA))

            #expect(try await libraryPins(library).count == 1)
        }

        @Test("a legacy title-only pin deduplicates by title")
        func legacyPinDeduplicatesByTitle() async throws {
            let library = try TestLibrary()

            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: nil))
            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: nil))

            #expect(try await libraryPins(library).count == 1)
        }

        @Test("new pins are appended after the existing ones")
        func sortOrderIncreases() async throws {
            let library = try TestLibrary()
            let ids = try library.seedGreatestHits()
            let seededMax = try await library.manager.getPinnedItems().map(\.sortOrder).max() ?? 0

            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: ids.hitsA))
            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: ids.hitsB))
            try await library.manager.savePinnedItem(albumPin("Other Album", albumId: ids.other))

            let pins = try await libraryPins(library)
            #expect(pins.compactMap(\.albumId) == [ids.hitsA, ids.hitsB, ids.other])
            let orders = pins.map(\.sortOrder)
            #expect(orders == orders.sorted())
            #expect(Set(orders).count == 3)
            #expect(orders.allSatisfy { $0 > seededMax })
        }

        @Test("a pinned album resolves to its own tracks")
        func pinnedAlbumTracks() async throws {
            let library = try TestLibrary()
            let ids = try library.seedGreatestHits()

            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: ids.hitsA))
            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: ids.hitsB))
            let pins = try await libraryPins(library)
            #expect(pins.count == 2)

            HideDuplicatesSetting.with(false) {
                for pin in pins {
                    let tracks = library.manager.getTracksForPinnedItem(pin)
                    let expected: Set<String> = pin.albumId == ids.hitsA ? ["A One", "A Two"] : ["B One"]
                    #expect(Set(tracks.map(\.title)) == expected)
                }
            }
        }

        @Test("unpinning by album id removes only that album's pin")
        func unpinById() async throws {
            let library = try TestLibrary()
            let ids = try library.seedGreatestHits()

            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: ids.hitsA))
            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: ids.hitsB))

            try await library.manager.removePinnedItemMatching(
                filterType: .albums, filterValue: "Greatest Hits", albumId: ids.hitsA, playlistId: nil
            )

            #expect(try await libraryPins(library).compactMap(\.albumId) == [ids.hitsB])
        }

        @Test("unpinning by title alone removes every library pin with that title")
        func unpinByTitle() async throws {
            let library = try TestLibrary()
            let ids = try library.seedGreatestHits()

            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: ids.hitsA))
            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: ids.hitsB))
            try await library.manager.savePinnedItem(albumPin("Other Album", albumId: ids.other))

            try await library.manager.removePinnedItemMatching(
                filterType: .albums, filterValue: "Greatest Hits", albumId: nil, playlistId: nil
            )

            #expect(try await libraryPins(library).compactMap(\.albumId) == [ids.other])
        }

        @Test("removing a pin deletes that row and leaves the defaults alone")
        func removePinnedItem() async throws {
            let library = try TestLibrary()
            let ids = try library.seedGreatestHits()
            let before = try await library.manager.getPinnedItems().count

            try await library.manager.savePinnedItem(albumPin("Greatest Hits", albumId: ids.hitsA))
            let saved = try #require(try await libraryPins(library).first)
            #expect(try await library.manager.getPinnedItems().count == before + 1)

            try await library.manager.removePinnedItem(saved)
            #expect(try await libraryPins(library).isEmpty)
            #expect(try await library.manager.getPinnedItems().count == before)
        }

        @Test("a pin survives a round trip through the database unchanged")
        func roundTrip() async throws {
            let library = try TestLibrary()
            let entity = AlbumEntity(name: "Greatest Hits", trackCount: 2, albumId: 41, year: "1994")
            try await library.manager.savePinnedItem(PinnedItem(albumEntity: entity))

            let pin = try #require(try await libraryPins(library).first)
            #expect(pin.filterType == .albums)
            #expect(pin.filterValue == "Greatest Hits")
            #expect(pin.entityId == entity.id)
            #expect(pin.albumId == 41)
            #expect(pin.subtitle == "1994")
            #expect(pin.matches(entity: entity))
            #expect(pin.matches(entity: AlbumEntity(name: "Greatest Hits", trackCount: 2, albumId: 42)) == false)
        }

        @Test("category and folder pins are stored once each, and default categories are not duplicated")
        func categoryAndFolderPins() async throws {
            let library = try TestLibrary()
            let before = try await library.manager.getPinnedItems().count

            try await library.manager.savePinnedItem(PinnedItem(categoryType: .genres))
            try await library.manager.savePinnedItem(PinnedItem(categoryType: .genres))
            try await library.manager.savePinnedItem(PinnedItem(categoryType: .years))
            try await library.manager.savePinnedItem(PinnedItem(categoryType: .albums)) // already pinned by default
            try await library.manager.savePinnedItem(PinnedItem(folderPath: "/Music/Jazz", name: "Jazz"))
            try await library.manager.savePinnedItem(PinnedItem(folderPath: "/Music/Jazz", name: "Jazz"))

            let pins = try await library.manager.getPinnedItems()
            #expect(pins.count == before + 3)
            let categories = Set(pins.filter { $0.itemType == .category }.compactMap(\.filterType))
            #expect(categories == [.artists, .albums, .genres, .years])
            #expect(pins.filter { $0.itemType == .folder }.count == 1)
            #expect(library.manager.getPinnedItemsSync().count == pins.count)
        }

        @Test("category pins resolve to a grid, not to tracks")
        func categoryPinHasNoTracks() async throws {
            let library = try TestLibrary()
            try library.addTrack("Song", genre: "Rock")
            try await library.manager.savePinnedItem(PinnedItem(categoryType: .genres))

            let pins = try await library.manager.getPinnedItems()
            let pin = try #require(pins.first { $0.itemType == .category && $0.filterType == .genres })
            #expect(library.manager.getTracksForPinnedItem(pin).isEmpty)
        }
    }
}
