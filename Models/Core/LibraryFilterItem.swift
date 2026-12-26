import Foundation

struct LibraryFilterItem: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let count: Int
    let filterType: LibraryFilterType
    let isAllItem: Bool
    /// Set for album items so merges can target an exact album (titles are not unique).
    let albumId: Int64?
    /// Set for album items read from the database.
    let releaseType: ReleaseType?

    init(name: String, count: Int, filterType: LibraryFilterType, isAllItem: Bool = false, albumId: Int64? = nil, releaseType: ReleaseType? = nil) {
        self.name = name.isEmpty ? "Unknown \(filterType.rawValue.dropLast())" : name
        self.count = count
        self.filterType = filterType
        self.isAllItem = isAllItem
        self.albumId = albumId
        self.releaseType = releaseType
    }

    static func allItem(for filterType: LibraryFilterType, totalCount: Int) -> LibraryFilterItem {
        LibraryFilterItem(
            name: "All \(filterType.rawValue)",
            count: totalCount,
            filterType: filterType,
            isAllItem: true
        )
    }

    // Equality and hashing deliberately exclude `id` so that two items with the same content
    // compare equal. This lets callers like `LibrarySidebarView.sortCache` actually hit.
    static func == (lhs: LibraryFilterItem, rhs: LibraryFilterItem) -> Bool {
        lhs.name == rhs.name
            && lhs.count == rhs.count
            && lhs.filterType == rhs.filterType
            && lhs.isAllItem == rhs.isAllItem
            && lhs.albumId == rhs.albumId
            && lhs.releaseType == rhs.releaseType
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(name)
        hasher.combine(count)
        hasher.combine(filterType)
        hasher.combine(isAllItem)
        hasher.combine(albumId)
    }
}
