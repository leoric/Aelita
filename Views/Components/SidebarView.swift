import SwiftUI

// MARK: - SidebarView Wrapper

struct SidebarView<Item: SidebarItem>: View {
    let items: [Item]
    @Binding var selectedItem: Item?
    let onItemTap: (Item) -> Void
    let contextMenuItems: ((Item) -> [ContextMenuItem])?
    let trailingContent: ((Item) -> AnyView)?
    /// Replaces a row's icon when it returns a view.
    var leadingContent: ((Item) -> AnyView?)?
    /// Scrolls the list to this row when it changes.
    var scrollTargetID: UUID?
    var commandClick: ((Item) -> Bool)?
    /// Whether the selected row is drawn as focused (see `SidebarItemRow`).
    var isEmphasized = true

    // Header configuration
    let headerTitle: String?
    let headerControls: AnyView?

    // Customization
    let showIcon: Bool
    let iconColor: Color
    let showCount: Bool

    // Reordering
    let reorderableFromIndex: Int?
    let onReorder: (([Item]) -> Void)?

    init(
        items: [Item],
        selectedItem: Binding<Item?>,
        onItemTap: @escaping (Item) -> Void,
        contextMenuItems: ((Item) -> [ContextMenuItem])? = nil,
        headerTitle: String? = nil,
        headerControls: AnyView? = nil,
        showIcon: Bool = true,
        iconColor: Color = .secondary,
        showCount: Bool = false,
        trailingContent: ((Item) -> AnyView)? = nil,
        isEmphasized: Bool = true,
        reorderableFromIndex: Int? = nil,
        onReorder: (([Item]) -> Void)? = nil
    ) {
        self.items = items
        self._selectedItem = selectedItem
        self.onItemTap = onItemTap
        self.contextMenuItems = contextMenuItems
        self.headerTitle = headerTitle
        self.headerControls = headerControls
        self.showIcon = showIcon
        self.iconColor = iconColor
        self.showCount = showCount
        self.trailingContent = trailingContent
        self.isEmphasized = isEmphasized
        self.reorderableFromIndex = reorderableFromIndex
        self.onReorder = onReorder
    }

    var body: some View {
        SidebarListView(
            items: items,
            selectedItem: $selectedItem,
            onItemTap: onItemTap,
            contextMenuItems: contextMenuItems,
            headerTitle: headerTitle,
            headerControls: headerControls,
            showIcon: showIcon,
            iconColor: iconColor,
            showCount: showCount,
            trailingContent: trailingContent,
            reorderableFromIndex: reorderableFromIndex,
            onReorder: onReorder,
            leadingContent: leadingContent,
            scrollTargetID: scrollTargetID,
            isEmphasized: isEmphasized,
            commandClick: commandClick
        )
    }
}

extension SidebarView {
    /// Handles clicks before selection; see `commandClick`.
    func interceptingClicks(_ handler: @escaping (Item) -> Bool) -> Self {
        var copy = self
        copy.commandClick = handler
        return copy
    }
}

// MARK: - Convenience Initializer for Library

extension SidebarView where Item == LibrarySidebarItem {
    init(
        filterItems: [LibraryFilterItem],
        filterType: LibraryFilterType,
        totalTracksCount: Int,
        selectedItem: Binding<LibrarySidebarItem?>,
        showAllItem: Bool = true,
        onItemTap: @escaping (LibrarySidebarItem) -> Void,
        contextMenuItems: ((LibrarySidebarItem) -> [ContextMenuItem])? = nil,
        leadingContent: ((LibrarySidebarItem) -> AnyView?)? = nil,
        scrollTargetID: UUID? = nil
    ) {
        // Create items list
        var items: [LibrarySidebarItem] = []
        
        // Conditionally add "All" item first
        if showAllItem {
            let allItem = LibrarySidebarItem(allItemFor: filterType, count: totalTracksCount)
            items.append(allItem)
        }
        
        // Filter items should already be sorted, but we need to ensure Unknown items are at the end
        let sidebarItems = filterItems.map { LibrarySidebarItem(filterItem: $0) }
        
        // Separate unknown and regular items
        let unknownItems = sidebarItems.filter { $0.title == filterType.unknownPlaceholder }
        let regularItems = sidebarItems.filter { $0.title != filterType.unknownPlaceholder }
        
        // Add regular items first, then unknown items
        items.append(contentsOf: regularItems)
        items.append(contentsOf: unknownItems)
        
        self.init(
            items: items,
            selectedItem: selectedItem,
            onItemTap: onItemTap,
            contextMenuItems: contextMenuItems,
            headerTitle: nil,
            headerControls: nil,
            showIcon: filterType != .genres,
            iconColor: .secondary,
            showCount: false,
            trailingContent: nil
        )
        self.leadingContent = leadingContent
        self.scrollTargetID = scrollTargetID
    }
}
