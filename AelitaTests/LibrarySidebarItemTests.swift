import Foundation
import Testing
@testable import Aelita

@Suite("LibrarySidebarItem")
struct LibrarySidebarItemTests {
    // MARK: - Construction

    @Test("a row built from a filter item mirrors it")
    func initFromFilterItem() {
        let filterItem = LibraryFilterItem(name: "Greatest Hits", count: 12, filterType: .albums, albumId: 7)
        let row = LibrarySidebarItem(filterItem: filterItem)

        #expect(row.id == filterItem.id)
        #expect(row.title == "Greatest Hits")
        #expect(row.filterName == "Greatest Hits")
        #expect(row.filterType == .albums)
        #expect(row.albumId == 7)
        #expect(row.icon == LibraryFilterType.albums.icon)
        #expect(row.count == nil)
        #expect(row.subtitle?.contains("12") == true)
    }

    @Test("a non-album row has no album id")
    func nonAlbumRowHasNoAlbumId() {
        let row = LibrarySidebarItem(filterItem: LibraryFilterItem(name: "Rock", count: 3, filterType: .genres))
        #expect(row.albumId == nil)
        #expect(row.icon == LibraryFilterType.genres.icon)
    }

    @Test("the 'all' row has an empty filter name, no album id and the all-items presentation", arguments: LibraryFilterType.allCases)
    func allRow(type: LibraryFilterType) {
        let row = LibrarySidebarItem(allItemFor: type, count: 5)
        #expect(row.filterName.isEmpty)
        #expect(row.albumId == nil)
        #expect(row.filterType == type)
        #expect(row.title == type.allItemsTitle)
        #expect(row.icon == type.allItemIcon)
        #expect(row.subtitle?.contains("5") == true)
    }

    @Test("the 'all' row id is stable and unique per filter type")
    func allRowIdsAreStableAndUnique() {
        for type in LibraryFilterType.allCases {
            let expected = UUID(uuidString: "00000000-0000-0000-0000-\(String(format: "%012d", type.stableIndex))")
            #expect(LibrarySidebarItem(allItemFor: type, count: 1).id == expected)
            #expect(LibrarySidebarItem(allItemFor: type, count: 1).id == LibrarySidebarItem(allItemFor: type, count: 99).id)
        }
        let ids = LibraryFilterType.allCases.map { LibrarySidebarItem(allItemFor: $0, count: 0).id }
        #expect(Set(ids).count == LibraryFilterType.allCases.count)
    }

    @Test("rows for same-titled albums get different ids")
    func sameTitledAlbumsGetDifferentRowIds() {
        let first = LibrarySidebarItem(filterItem: LibraryFilterItem(name: "Greatest Hits", count: 1, filterType: .albums, albumId: 1))
        let second = LibrarySidebarItem(filterItem: LibraryFilterItem(name: "Greatest Hits", count: 1, filterType: .albums, albumId: 2))
        #expect(first.id != second.id)
        #expect(first.filterName == second.filterName)
    }

    // MARK: - represents(_:)

    @Test("a row does not represent a missing selection")
    func representsNil() {
        let row = LibrarySidebarItem(filterItem: LibraryFilterItem(name: "Rock", count: 1, filterType: .genres))
        #expect(row.represents(nil) == false)
    }

    @Test("a row represents the filter item it was built from")
    func representsItsOwnFilterItem() {
        let item = LibraryFilterItem(name: "Greatest Hits", count: 1, filterType: .albums, albumId: 1)
        #expect(LibrarySidebarItem(filterItem: item).represents(item))
    }

    @Test("a row represents an equal filter item that has a different count or id")
    func representsIgnoresCountAndId() {
        let item = LibraryFilterItem(name: "Greatest Hits", count: 1, filterType: .albums, albumId: 1)
        let refreshed = LibraryFilterItem(name: "Greatest Hits", count: 9, filterType: .albums, albumId: 1)
        #expect(LibrarySidebarItem(filterItem: item).represents(refreshed))
    }

    @Test("REGRESSION: a row does not represent a same-titled album with another id")
    func representsDistinguishesSameTitledAlbums() {
        let artistA = LibraryFilterItem(name: "Greatest Hits", count: 1, filterType: .albums, albumId: 1)
        let artistB = LibraryFilterItem(name: "Greatest Hits", count: 1, filterType: .albums, albumId: 2)
        #expect(LibrarySidebarItem(filterItem: artistB).represents(artistA) == false)
        #expect(LibrarySidebarItem(filterItem: artistA).represents(artistB) == false)
    }

    @Test("a row does not represent an item with a different name")
    func representsDifferentName() {
        let rock = LibraryFilterItem(name: "Rock", count: 1, filterType: .genres)
        let jazz = LibraryFilterItem(name: "Jazz", count: 1, filterType: .genres)
        #expect(LibrarySidebarItem(filterItem: rock).represents(jazz) == false)
    }

    @Test("the 'all' row never represents a selection, because its filter name is empty")
    func allRowNeverRepresents() {
        let all = LibraryFilterItem.allItem(for: .albums, totalCount: 3)
        #expect(LibrarySidebarItem(allItemFor: .albums, count: 3).represents(all) == false)
    }

    // MARK: - isAlreadySelected

    @Test("tapping a row that is neither the sidebar nor the filter selection is not redundant")
    func notSelectedAtAll() {
        let item = LibraryFilterItem(name: "Rock", count: 1, filterType: .genres)
        let row = LibrarySidebarItem(filterItem: item)
        #expect(row.isAlreadySelected(sidebarSelection: nil, filterSelection: nil) == false)
    }

    @Test("tapping the row that is already fully selected is redundant")
    func fullySelected() {
        let item = LibraryFilterItem(name: "Rock", count: 1, filterType: .genres)
        let row = LibrarySidebarItem(filterItem: item)
        #expect(row.isAlreadySelected(sidebarSelection: row, filterSelection: item))
    }

    @Test("the sidebar selection alone is not enough: the filter selection must match too")
    func sidebarSelectionAlone() {
        let rock = LibraryFilterItem(name: "Rock", count: 1, filterType: .genres)
        let jazz = LibraryFilterItem(name: "Jazz", count: 1, filterType: .genres)
        let row = LibrarySidebarItem(filterItem: rock)
        #expect(row.isAlreadySelected(sidebarSelection: row, filterSelection: jazz) == false)
        #expect(row.isAlreadySelected(sidebarSelection: row, filterSelection: nil) == false)
    }

    @Test("the filter selection alone is not enough: the sidebar selection must be this row")
    func filterSelectionAlone() {
        let rock = LibraryFilterItem(name: "Rock", count: 1, filterType: .genres)
        let jazz = LibraryFilterItem(name: "Jazz", count: 1, filterType: .genres)
        let rockRow = LibrarySidebarItem(filterItem: rock)
        let jazzRow = LibrarySidebarItem(filterItem: jazz)
        #expect(rockRow.isAlreadySelected(sidebarSelection: jazzRow, filterSelection: rock) == false)
        #expect(rockRow.isAlreadySelected(sidebarSelection: nil, filterSelection: rock) == false)
    }

    @Test("REGRESSION: the sidebar list selects the tapped row before reporting the tap")
    func tapOnSecondSameTitledAlbumIsNotIgnored() {
        let artistA = LibraryFilterItem(name: "Greatest Hits", count: 10, filterType: .albums, albumId: 1)
        let artistB = LibraryFilterItem(name: "Greatest Hits", count: 12, filterType: .albums, albumId: 2)
        let rowB = LibrarySidebarItem(filterItem: artistB)

        // The list has already set the sidebar selection to row B, but the tracks still follow A.
        #expect(rowB.isAlreadySelected(sidebarSelection: rowB, filterSelection: artistA) == false)
        // Once the tracks follow B, a repeat tap is a no-op.
        #expect(rowB.isAlreadySelected(sidebarSelection: rowB, filterSelection: artistB))
    }
}

// MARK: - End-to-end selection flow

/// Replays what `SidebarListView` and `LibrarySidebarView.handleItemSelection` do on a tap, using the
/// same ordering: the list updates its selection binding first, then reports the tap, and the
/// handler either ignores it or switches the filter selection.
private struct SidebarSelectionSimulator {
    let rows: [LibrarySidebarItem]
    let filterItemsByRowId: [UUID: LibraryFilterItem]
    private(set) var sidebarSelection: LibrarySidebarItem?
    private(set) var filterSelection: LibraryFilterItem?
    private(set) var filterChanges = 0

    init(items: [LibraryFilterItem]) {
        self.rows = items.map { LibrarySidebarItem(filterItem: $0) }
        self.filterItemsByRowId = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
    }

    mutating func tap(_ index: Int) {
        let row = rows[index]
        sidebarSelection = row // the list does this before calling onItemTap
        if row.isAlreadySelected(sidebarSelection: sidebarSelection, filterSelection: filterSelection) {
            return
        }
        filterSelection = filterItemsByRowId[row.id]
        filterChanges += 1
    }
}

@Suite("Sidebar selection flow")
struct SidebarSelectionFlowTests {
    private let hitsA = LibraryFilterItem(name: "Greatest Hits", count: 10, filterType: .albums, albumId: 1)
    private let hitsB = LibraryFilterItem(name: "Greatest Hits", count: 12, filterType: .albums, albumId: 2)
    private let other = LibraryFilterItem(name: "Other", count: 3, filterType: .albums, albumId: 3)

    @Test("clicking one same-titled album and then the other shows the second album's tracks")
    func directSwitchBetweenSameTitledAlbums() {
        var sim = SidebarSelectionSimulator(items: [hitsA, hitsB])

        sim.tap(0)
        #expect(sim.filterSelection?.albumId == 1)

        sim.tap(1)
        #expect(sim.filterSelection?.albumId == 2)
        #expect(sim.filterChanges == 2)
    }

    @Test("switching back and forth keeps following the clicked album")
    func backAndForth() {
        var sim = SidebarSelectionSimulator(items: [hitsA, hitsB, other])

        for (index, expectedAlbumId) in [(0, Int64(1)), (1, 2), (0, 1), (2, 3), (1, 2), (1, 2), (0, 1)] {
            sim.tap(index)
            #expect(sim.filterSelection?.albumId == expectedAlbumId)
        }
    }

    @Test("the workaround from the bug report still works")
    func detourThroughAnotherAlbum() {
        var sim = SidebarSelectionSimulator(items: [hitsA, hitsB, other])
        sim.tap(0)
        sim.tap(2)
        sim.tap(1)
        #expect(sim.filterSelection?.albumId == 2)
    }

    @Test("clicking the already selected album again does not reload")
    func repeatTapIsIgnored() {
        var sim = SidebarSelectionSimulator(items: [hitsA, hitsB])
        sim.tap(1)
        sim.tap(1)
        sim.tap(1)
        #expect(sim.filterChanges == 1)
        #expect(sim.filterSelection?.albumId == 2)
    }

    @Test("rows that differ by name behave as before")
    func differentNames() {
        let rock = LibraryFilterItem(name: "Rock", count: 1, filterType: .genres)
        let jazz = LibraryFilterItem(name: "Jazz", count: 1, filterType: .genres)
        var sim = SidebarSelectionSimulator(items: [rock, jazz])
        sim.tap(0)
        sim.tap(1)
        #expect(sim.filterSelection?.name == "Jazz")
        #expect(sim.filterChanges == 2)
    }
}
