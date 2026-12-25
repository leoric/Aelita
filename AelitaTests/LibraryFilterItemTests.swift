import Foundation
import Testing
@testable import Aelita

@Suite("LibraryFilterItem")
struct LibraryFilterItemTests {
    // MARK: - Construction

    @Test("an empty name falls back to the singular 'Unknown X' placeholder", arguments: LibraryFilterType.allCases)
    func emptyNameFallsBackToPlaceholder(type: LibraryFilterType) {
        let item = LibraryFilterItem(name: "", count: 1, filterType: type)
        #expect(item.name == type.unknownPlaceholder)
    }

    @Test("a non-empty name is kept as is, including surrounding whitespace")
    func nonEmptyNameIsKept() {
        #expect(LibraryFilterItem(name: "Greatest Hits", count: 1, filterType: .albums).name == "Greatest Hits")
        #expect(LibraryFilterItem(name: " x ", count: 1, filterType: .albums).name == " x ")
    }

    @Test("fields are stored and an item is not an 'all' item by default")
    func storesFields() {
        let item = LibraryFilterItem(name: "Rock", count: 42, filterType: .genres)
        #expect(item.name == "Rock")
        #expect(item.count == 42)
        #expect(item.filterType == .genres)
        #expect(item.isAllItem == false)
        #expect(item.albumId == nil)
    }

    @Test("the album id is stored")
    func storesAlbumId() {
        let item = LibraryFilterItem(name: "Greatest Hits", count: 3, filterType: .albums, albumId: 17)
        #expect(item.albumId == 17)
    }

    @Test("every instance gets its own id, even with identical content")
    func idsAreUnique() {
        let first = LibraryFilterItem(name: "x", count: 1, filterType: .genres)
        let second = LibraryFilterItem(name: "x", count: 1, filterType: .genres)
        #expect(first.id != second.id)
    }

    // MARK: - All item

    @Test("the 'all' item is named after the plural raw value and flagged", arguments: LibraryFilterType.allCases)
    func allItem(type: LibraryFilterType) {
        let item = LibraryFilterItem.allItem(for: type, totalCount: 99)
        #expect(item.name == "All \(type.rawValue)")
        #expect(item.count == 99)
        #expect(item.filterType == type)
        #expect(item.isAllItem)
        #expect(item.albumId == nil)
    }

    // MARK: - Equality and hashing

    @Test("equality ignores the id")
    func equalityIgnoresId() {
        let first = LibraryFilterItem(name: "x", count: 1, filterType: .albums, albumId: 4)
        let second = LibraryFilterItem(name: "x", count: 1, filterType: .albums, albumId: 4)
        #expect(first.id != second.id)
        #expect(first == second)
        #expect(first.hashValue == second.hashValue)
    }

    @Test("two albums with the same title but different album ids are different items")
    func sameTitleDifferentAlbumIdsDiffer() {
        let first = LibraryFilterItem(name: "Greatest Hits", count: 10, filterType: .albums, albumId: 1)
        let second = LibraryFilterItem(name: "Greatest Hits", count: 10, filterType: .albums, albumId: 2)
        #expect(first != second)
    }

    @Test("an album with an id differs from one without")
    func albumIdPresenceMatters() {
        let withId = LibraryFilterItem(name: "Greatest Hits", count: 10, filterType: .albums, albumId: 1)
        let withoutId = LibraryFilterItem(name: "Greatest Hits", count: 10, filterType: .albums)
        #expect(withId != withoutId)
    }

    @Test("each field participates in equality")
    func everyFieldParticipates() {
        let base = LibraryFilterItem(name: "x", count: 1, filterType: .albums, isAllItem: false, albumId: 1)
        #expect(base != LibraryFilterItem(name: "y", count: 1, filterType: .albums, isAllItem: false, albumId: 1))
        #expect(base != LibraryFilterItem(name: "x", count: 2, filterType: .albums, isAllItem: false, albumId: 1))
        #expect(base != LibraryFilterItem(name: "x", count: 1, filterType: .genres, isAllItem: false, albumId: 1))
        #expect(base != LibraryFilterItem(name: "x", count: 1, filterType: .albums, isAllItem: true, albumId: 1))
        #expect(base != LibraryFilterItem(name: "x", count: 1, filterType: .albums, isAllItem: false, albumId: 2))
        #expect(base == LibraryFilterItem(name: "x", count: 1, filterType: .albums, isAllItem: false, albumId: 1))
    }

    @Test("a set keeps same-titled albums apart and merges true duplicates")
    func setSemantics() {
        let items: [LibraryFilterItem] = [
            LibraryFilterItem(name: "Greatest Hits", count: 10, filterType: .albums, albumId: 1),
            LibraryFilterItem(name: "Greatest Hits", count: 10, filterType: .albums, albumId: 2),
            LibraryFilterItem(name: "Greatest Hits", count: 10, filterType: .albums, albumId: 2)
        ]
        #expect(Set(items).count == 2)
    }
}

@Suite("LibraryFilterRequest")
struct LibraryFilterRequestTests {
    @Test("the album id defaults to nil")
    func albumIdDefaultsToNil() {
        let request = LibraryFilterRequest(filterType: .genres, value: "Rock")
        #expect(request.albumId == nil)
        #expect(request.filterType == .genres)
        #expect(request.value == "Rock")
    }

    @Test("requests for same-titled albums are not equal when their ids differ")
    func equalityIncludesAlbumId() {
        let first = LibraryFilterRequest(filterType: .albums, value: "Greatest Hits", albumId: 1)
        let second = LibraryFilterRequest(filterType: .albums, value: "Greatest Hits", albumId: 2)
        #expect(first != second)
        #expect(first == LibraryFilterRequest(filterType: .albums, value: "Greatest Hits", albumId: 1))
    }

    @Test("filter type and value both take part in equality")
    func equalityIncludesTypeAndValue() {
        let base = LibraryFilterRequest(filterType: .albums, value: "A")
        #expect(base != LibraryFilterRequest(filterType: .artists, value: "A"))
        #expect(base != LibraryFilterRequest(filterType: .albums, value: "B"))
    }
}
