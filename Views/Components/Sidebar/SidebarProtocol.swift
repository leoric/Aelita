import SwiftUI

// MARK: - Sidebar Item Protocol

protocol SidebarItem: Identifiable, Equatable {
    var id: UUID { get }
    var title: String { get }
    var subtitle: String? { get }
    var icon: String? { get }
    var count: Int? { get }
}

// MARK: - Home Sidebar Item

struct HomeSidebarItem: SidebarItem {
    let id: UUID
    let title: String
    let subtitle: String?
    let icon: String?
    var count: Int?
    let type: HomeItemType?
    
    // Item source
    enum ItemSource {
        case fixed(HomeItemType)
        case explore(ExploreFolderInfo)
        case pinned(PinnedItem)
    }
    let source: ItemSource

    /// The always-present rows. Explore folders follow them when present; everything below
    /// those is a pin, including Artists and Albums.
    enum HomeItemType: CaseIterable {
        case discover
        case tracks
        case internetRadio

        var stableID: UUID {
            switch self {
            case .discover:
                return makeStableID("00000000-0000-0000-0000-000000000000")
            case .tracks:
                return makeStableID("00000000-0000-0000-0000-000000000001")
            case .internetRadio:
                return makeStableID("00000000-0000-0000-0000-000000000004")
            }
        }

        private func makeStableID(_ string: String) -> UUID {
            guard let uuid = UUID(uuidString: string) else {
                preconditionFailure("Invalid home sidebar UUID")
            }
            return uuid
        }

        var title: String {
            switch self {
            case .discover: return String(localized: "Discover")
            case .tracks: return String(localized: "Tracks")
            case .internetRadio: return String(localized: "Internet Radio")
            }
        }

        var icon: String {
            switch self {
            case .discover: return Icons.sparkles
            case .tracks: return Icons.musicNote
            case .internetRadio: return Icons.radioFill
            }
        }
    }

    // Init for fixed items
    init(
        type: HomeItemType,
        trackCount: Int? = nil,
        stationCount: Int? = nil
    ) {
        self.id = type.stableID
        self.type = type
        self.source = .fixed(type)
        self.title = type.title
        self.icon = type.icon

        // Set subtitle based on type
        switch type {
        // No subtitle: a track count would describe only the Fresh Music section, and any
        // other wording reads as noise beside three plain counts. `SidebarItemRow` still
        // reserves the line so this row matches its siblings' height.
        case .discover:
            self.subtitle = nil
        case .tracks:
            self.subtitle = String(localized: "\(trackCount ?? 0) tracks")
        case .internetRadio:
            self.subtitle = String(localized: "\(stationCount ?? 0) stations")
        }
    }

    init(explore info: ExploreFolderInfo) {
        // Stable per kind, so the selection survives next week's folder replacing this one.
        let index = ExploreFolderKind.allCases.firstIndex(of: info.kind) ?? 0
        self.id = UUID(uuidString: String(format: "00000000-0000-0000-0001-%012d", index)) ?? UUID()
        self.type = nil
        self.source = .explore(info)
        self.title = info.kind.displayName
        self.subtitle = info.detail
        self.icon = info.kind.icon
    }

    // Init for pinned items.
    // `count` is tracks, except for a category pin, where it is entities.
    init(pinnedItem: PinnedItem, trackCount count: Int = 0, playlist: Playlist? = nil) {
        // Must stay stable across rebuilds: the sidebar restores selection by id, and a
        // non-UUID string parses to nil, minting a random id that drops the highlight.
        self.id = UUID(uuidString: String(format: "00000000-0000-0000-0002-%012d", pinnedItem.id ?? 0)) ?? UUID()
        self.type = nil
        self.source = .pinned(pinnedItem)

        if pinnedItem.itemType == .category, let filterType = pinnedItem.filterType {
            // `displayName` is stored English; the plural form keeps the sidebar localized.
            self.title = filterType.pluralDisplayName
            self.subtitle = filterType.itemCountLabel(count)
        } else {
            self.title = playlist.map(DefaultPlaylists.displayName) ?? pinnedItem.displayName
            self.subtitle = playlist?.type == .stations
                ? String(localized: "\(count) stations")
                : String(localized: "\(count) tracks")
        }

        self.icon = HomeSidebarItem.deriveIcon(for: pinnedItem, playlist: playlist)
    }

    private static func deriveIcon(for pinnedItem: PinnedItem, playlist: Playlist?) -> String {
        switch pinnedItem.itemType {
        case .playlist:
            return playlist.map { Icons.defaultPlaylistIcon(for: $0) } ?? Icons.musicNoteList
        // `icon`, not `allItemIcon`: category rows mirror the Library type column.
        case .library, .category:
            return pinnedItem.filterType?.icon ?? Icons.musicNote
        case .folder:
            return Icons.folderFill
        }
    }
}

// MARK: - Equatable Conformance
extension HomeSidebarItem: Equatable {
    static func == (lhs: HomeSidebarItem, rhs: HomeSidebarItem) -> Bool {
        // Compare by ID first (most common case)
        if lhs.id != rhs.id {
            return false
        }

        // SwiftUI skips re-rendering a sidebar whose items all compare equal, so anything
        // the row displays has to be compared too, or its subtitle goes stale.
        if lhs.title != rhs.title || lhs.subtitle != rhs.subtitle || lhs.count != rhs.count {
            return false
        }

        // Then compare by source
        switch (lhs.source, rhs.source) {
        case let (.fixed(lhsType), .fixed(rhsType)):
            return lhsType == rhsType
        case let (.explore(lhsInfo), .explore(rhsInfo)):
            return lhsInfo == rhsInfo
        case let (.pinned(lhsItem), .pinned(rhsItem)):
            return lhsItem.id == rhsItem.id
        default:
            return false
        }
    }
}

// MARK: - Library Sidebar Item

struct LibrarySidebarItem: SidebarItem {
    let id: UUID
    let title: String
    let subtitle: String?
    let icon: String?
    let count: Int?
    let filterType: LibraryFilterType
    let filterName: String
    let albumId: Int64?

    init(filterItem: LibraryFilterItem) {
        self.id = filterItem.id
        self.title = filterItem.name
        self.subtitle = String(localized: "\(filterItem.count) tracks")
        self.icon = Self.getIcon(for: filterItem.filterType, isAllItem: false)
        self.count = nil
        self.filterType = filterItem.filterType
        self.filterName = filterItem.name
        self.albumId = filterItem.albumId
    }

    // Special "All" item
    init(allItemFor filterType: LibraryFilterType, count: Int) {
        self.id = UUID(uuidString: "00000000-0000-0000-0000-\(String(format: "%012d", filterType.stableIndex))") ?? UUID()
        self.title = filterType.allItemsTitle
        self.subtitle = String(localized: "\(count) tracks")
        self.icon = Self.getIcon(for: filterType, isAllItem: true)
        self.count = nil
        self.filterType = filterType
        self.filterName = ""
        self.albumId = nil
    }

    private static func getIcon(for filterType: LibraryFilterType, isAllItem: Bool) -> String {
        isAllItem ? filterType.allItemIcon : filterType.icon
    }
}

// MARK: - Library Sidebar Selection

extension LibrarySidebarItem {
    /// Whether `filterItem` is the selection this row stands for.
    ///
    /// Album titles are not unique (think "Greatest Hits"), so albums are compared by `albumId`
    /// as well as by name. The "All" row has an empty `filterName`, so it never matches.
    func represents(_ filterItem: LibraryFilterItem?) -> Bool {
        guard let filterItem else { return false }
        return filterItem.name == filterName && filterItem.albumId == albumId
    }

    /// Whether tapping this row would be a no-op because it is already the active selection.
    ///
    /// The sidebar list updates its own selection binding *before* it reports the tap, so
    /// `sidebarSelection` already equals this row by the time this is asked. What can still
    /// differ is the filter selection that drives the track list, which is why it is checked too.
    func isAlreadySelected(sidebarSelection: LibrarySidebarItem?, filterSelection: LibraryFilterItem?) -> Bool {
        sidebarSelection?.id == id && represents(filterSelection)
    }
}

// MARK: - Library Type Sidebar Item

/// A row in the Library tab's entity-type column (Artists, Albums, Genres, ...).
struct LibraryTypeSidebarItem: SidebarItem {
    let id: UUID
    let title: String
    let subtitle: String?
    let icon: String?
    let count: Int?
    let filterType: LibraryFilterType

    init(filterType: LibraryFilterType) {
        // Distinct group from `LibrarySidebarItem`'s "All" rows so the two can never collide.
        self.id = UUID(uuidString: "00000000-0000-0000-0003-\(String(format: "%012d", filterType.stableIndex))") ?? UUID()
        self.title = filterType.pluralDisplayName
        self.subtitle = nil
        self.icon = filterType.icon
        self.count = nil
        self.filterType = filterType
    }
}

// MARK: - Playlist Sidebar Item

struct PlaylistSidebarItem: SidebarItem {
    let id: UUID
    let title: String
    let subtitle: String?
    let icon: String?
    let count: Int?
    let playlist: Playlist

    init(playlist: Playlist) {
        self.id = playlist.id
        self.title = DefaultPlaylists.displayName(for: playlist)
        self.icon = Icons.defaultPlaylistIcon(for: playlist)
        self.playlist = playlist

        // Set subtitle and count based on playlist type
        if playlist.type == .stations {
            self.subtitle = String(localized: "\(playlist.trackCount) stations")
            self.count = nil
        } else if playlist.type == .smart {
            let trackCount = playlist.trackCount
            if let limit = playlist.trackLimit {
                self.subtitle = String(localized: "\(trackCount) / \(limit) tracks")
            } else {
                self.subtitle = String(localized: "\(trackCount) tracks")
            }
            self.count = nil
        } else {
            self.subtitle = String(localized: "\(playlist.trackCount) tracks")
            self.count = nil
        }
    }
}

// MARK: - Folder Node Sidebar Item

struct FolderNodeSidebarItem: SidebarItem {
    let id: UUID
    let title: String
    let subtitle: String?
    let icon: String?
    let count: Int?
    let folderNode: FolderNode

    init(folderNode: FolderNode) {
        self.id = folderNode.id
        self.title = folderNode.name
        self.folderNode = folderNode

        if folderNode.children.isEmpty {
            self.icon = Icons.folderFill
        } else {
            self.icon = folderNode.isExpanded ? Icons.folderFillBadgeMinus : Icons.folderFillBadgePlus
        }

        let trackCount = folderNode.displayTrackCount
        if folderNode.immediateFolderCount > 0 && trackCount > 0 {
            self.subtitle = String(localized: "\(folderNode.immediateFolderCount) folders, \(trackCount) tracks")
        } else if folderNode.immediateFolderCount > 0 {
            self.subtitle = String(localized: "\(folderNode.immediateFolderCount) folders")
        } else if trackCount > 0 {
            self.subtitle = String(localized: "\(trackCount) tracks")
        } else {
            self.subtitle = nil
        }

        self.count = nil
    }
}
