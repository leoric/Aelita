import SwiftUI

struct LibrarySidebarView: View {
    @EnvironmentObject var libraryManager: LibraryManager
    @EnvironmentObject var playlistManager: PlaylistManager
    @Binding var selectedFilterType: LibraryFilterType
    @Binding var selectedFilterItem: LibraryFilterItem?
    @Binding var pendingSelection: LibraryFilterRequest?
    @Binding var filteredItems: [LibraryFilterItem]
    @Binding var selectedSidebarItem: LibrarySidebarItem?

    @State private var searchText = ""
    @State private var wasSearching = false
    @State private var sortAscending = true
    /// Narrows Singles & EPs to one kind; nil shows both.
    @State private var releaseScope: ReleaseType?
    @State private var sortCache: SortCache?
    @State private var artworkIndex = LibrarySidebarArtworkIndex()
    @State private var artworkGeneration = 0
    @State private var scrollTargetID: UUID?

    private struct SortCache {
        let input: [LibraryFilterItem]
        let sortAscending: Bool
        let filterType: LibraryFilterType
        let output: [LibraryFilterItem]
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header with filter type and search
            headerSection

            if selectedFilterType == .singlesAndEPs {
                Picker("Release Type", selection: $releaseScope) {
                    Text("All").tag(ReleaseType?.none)
                    Text("EPs").tag(ReleaseType?.some(.ep))
                    Text("Singles").tag(ReleaseType?.some(.single))
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(8)
            }

            Divider()

            // Sidebar content
            SidebarView(
                filterItems: filteredItems,
                filterType: selectedFilterType,
                totalTracksCount: libraryManager.globalSearchText.isEmpty ?
                    libraryManager.totalTrackCount :
                    libraryManager.searchResults.count,
                selectedItem: $selectedSidebarItem,
                showAllItem: !libraryManager.globalSearchText.isEmpty,
                onItemTap: { item in
                    handleItemSelection(item)
                },
                contextMenuItems: { item in
                    createContextMenuItems(for: item)
                },
                leadingContent: { item in
                    artworkContent(for: item)
                },
                scrollTargetID: scrollTargetID
            )
            .interceptingClicks { item in
                EntityPlaybackMenu(libraryManager: libraryManager, playlistManager: playlistManager)
                    .handleClick(
                        filterType: item.filterType,
                        filterValue: item.filterName,
                        albumId: item.albumId
                    )
            }
        }
        .task(id: "\(selectedFilterType.rawValue)-\(artworkGeneration)") {
            await loadArtwork()
        }
        .onReceive(libraryManager.$cachedArtistEntities) { _ in artworkGeneration += 1 }
        .onReceive(libraryManager.$cachedAlbumEntities) { _ in artworkGeneration += 1 }
        .onAppear {
            wasSearching = !libraryManager.globalSearchText.isEmpty

            // First update the filtered items
            updateFilteredItems()

            // Then initialize selection after items are available
            DispatchQueue.main.async {
               initializeSelection()
            }
        }
        .onChange(of: selectedFilterItem) { _, item in
            if let item {
                SavedLibrarySelection.save(item)
            }
        }
        .onChange(of: releaseScope) {
            updateFilteredItems()
        }
        .onChange(of: searchText) {
            updateFilteredItems()
        }
        .onChange(of: selectedFilterType) { _, newType in
            handleFilterTypeChange(newType)
        }
        .onChange(of: libraryManager.tracks) {
            updateFilteredItems()
        }
        .onChange(of: sortAscending) {
            // Re-sort items when sort order changes
            updateFilteredItems()
        }
        .onChange(of: libraryManager.searchRevision) {
            handleSearchCompleted()
        }
        .onChange(of: pendingSelection) { _, request in
            if let request {
                pendingSelection = nil
                releaseScope = nil
                
                let allItems = libraryManager.getLibraryFilterItems(for: selectedFilterType)
                
                let matchingItem = allItems.first { item in
                    if selectedFilterType.isAlbumBased, let albumId = request.albumId {
                        return item.albumId == albumId
                    }
                    if selectedFilterType.usesMultiArtistParsing {
                        return ArtistParser.normalizeArtistName(item.name) == ArtistParser.normalizeArtistName(request.value)
                    } else {
                        return item.name == request.value
                    }
                }
                
                if let item = matchingItem {
                    searchText = item.name
                    selectedFilterItem = item
                    selectedSidebarItem = LibrarySidebarItem(filterItem: item)
                    updateFilteredItems()
                }
            }
        }
        .onChange(of: libraryManager.searchResults) {
            updateFilteredItems()
        }
        .onChange(of: libraryManager.libraryCategoriesRevision) {
            updateFilteredItems()
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDataDidChange)) { _ in
            artworkGeneration += 1
            updateFilteredItems()
        }
    }

    // MARK: - Header Section

    private var headerSection: some View {
        ListHeader(opaque: true) {
            // Filter bar
            SearchInputField(
                text: $searchText,
                placeholder: selectedFilterType.filterPlaceholder,
                fontSize: 11
            )

            SortDirectionButton(ascending: $sortAscending)
        }
    }

    // MARK: - Artwork

    private func loadArtwork() async {
        let index: LibrarySidebarArtworkIndex

        switch selectedFilterType {
        case .albums, .singlesAndEPs:
            await libraryManager.loadEntitiesAsync()
            index = LibrarySidebarArtworkIndex(albums: libraryManager.albumEntities)
        case .artists:
            await libraryManager.loadEntitiesAsync()
            index = LibrarySidebarArtworkIndex(artists: libraryManager.cachedArtistEntities)
        case .albumArtists, .composers:
            let role = selectedFilterType.artistRole ?? TrackArtist.Role.artist
            let database = libraryManager.databaseManager
            let artists = await Task.detached { database.getArtistEntities(role: role) }.value
            index = LibrarySidebarArtworkIndex(artists: artists)
        case .genres, .decades, .years:
            index = LibrarySidebarArtworkIndex()
        }

        guard !Task.isCancelled else { return }
        artworkIndex = index
    }

    private func artworkContent(for item: LibrarySidebarItem) -> AnyView? {
        switch item.filterType {
        case .artists, .albumArtists, .composers, .albums, .singlesAndEPs:
            return AnyView(LibrarySidebarArtworkView(
                cover: artworkIndex.cover(for: item),
                icon: item.icon,
                isSelected: selectedSidebarItem?.id == item.id
            ))
        case .genres, .decades, .years:
            return nil
        }
    }

    // MARK: - Helper Methods

    private func handleSearchCompleted() {
        let isSearching = !libraryManager.globalSearchText.isEmpty
        let entered = isSearching && !wasSearching
        let exited = !isSearching && wasSearching
        wasSearching = isSearching

        if entered || (isSearching && selectedFilterItem?.isAllItem == true) {
            // Select "All", or bring its count up to date
            updateFilteredItems()
            let totalCount = libraryManager.searchResults.count
            selectedFilterItem = LibraryFilterItem.allItem(for: selectedFilterType, totalCount: totalCount)
            selectedSidebarItem = LibrarySidebarItem(allItemFor: selectedFilterType, count: totalCount)
        } else if exited {
            updateFilteredItems()
            // Select the first available item if the current selection is "All"
            if selectedFilterItem?.isAllItem == true {
                selectedFilterItem = filteredItems.first
                selectedSidebarItem = filteredItems.first.map { LibrarySidebarItem(filterItem: $0) }
            }
        }
    }

    private func initializeSelection() {
        // When not in search mode and no selection exists, select the first item if available
        if selectedFilterItem == nil {
            if !libraryManager.globalSearchText.isEmpty {
                // In search mode, we can still use the "All" item
                let allItem = LibraryFilterItem.allItem(for: selectedFilterType, totalCount: libraryManager.searchResults.count)
                selectedFilterItem = allItem
            } else if !filteredItems.isEmpty {
                // Not in search mode, restore the last selection or take the first item
                selectedFilterItem = SavedLibrarySelection.match(in: filteredItems) ?? filteredItems.first
            }
        } else if let current = selectedFilterItem, !current.isAllItem,
                  let matching = filteredItems.first(where: { $0.name == current.name && $0.albumId == current.albumId }) {
            // Re-anchor to the current filteredItems instance so selection IDs align after the
            // sidebar was destroyed and recreated (e.g., after switching tabs).
            selectedFilterItem = matching
        }

        // Always sync the sidebar selection with the filter selection
        if let filterItem = selectedFilterItem {
            if filterItem.isAllItem {
                selectedSidebarItem = LibrarySidebarItem(allItemFor: selectedFilterType, count: libraryManager.searchResults.count)
            } else {
                selectedSidebarItem = LibrarySidebarItem(filterItem: filterItem)
            }
        }

        scrollTargetID = selectedSidebarItem?.id
    }

    private func handleItemSelection(_ item: LibrarySidebarItem) {
        if item.isAlreadySelected(sidebarSelection: selectedSidebarItem, filterSelection: selectedFilterItem) {
            return
        }
        
        // Update the selected sidebar item
        selectedSidebarItem = item

        if item.filterName.isEmpty {
            // "All" item selected - use appropriate track count based on search state
            let totalCount = libraryManager.searchResults.count
            selectedFilterItem = LibraryFilterItem.allItem(for: selectedFilterType, totalCount: totalCount)
        } else {
            // Regular filter item - calculate actual count based on current search
            let tracksToFilter = libraryManager.searchResults
            let matchingTracks = tracksToFilter.filter { track in
                selectedFilterType.trackMatches(track, filterValue: item.filterName)
            }

            selectedFilterItem = LibraryFilterItem(
                name: item.filterName,
                count: matchingTracks.count,
                filterType: selectedFilterType,
                albumId: item.albumId
            )
        }
    }

    /// Re-selects the first match when filtering drops the selection, so tracks don't go stale.
    private func selectFirstMatchIfNeeded() {
        if let current = selectedFilterItem {
            // The "All" row isn't in `filteredItems`, so it survives filtering.
            if current.isAllItem {
                return
            }

            if let match = filteredItems.first(where: { $0.name == current.name && $0.albumId == current.albumId }) {
                // A rebuilt list has new row ids, so move the highlight onto the new row.
                if selectedSidebarItem?.id != match.id {
                    selectedSidebarItem = LibrarySidebarItem(filterItem: match)
                }
                return
            }
        }

        // With nothing selected yet, this is the first load since launch.
        let restored = selectedFilterItem == nil ? SavedLibrarySelection.match(in: filteredItems) : nil
        let item = restored ?? filteredItems.first
        selectedFilterItem = item
        selectedSidebarItem = item.map { LibrarySidebarItem(filterItem: $0) }
        if let restored {
            scrollTargetID = restored.id
        }
    }

    private func handleFilterTypeChange(_ newType: LibraryFilterType) {
        // Update filtered items first to get the available items
        updateFilteredItems()
        
        // Reset selection when filter type changes
        if !libraryManager.globalSearchText.isEmpty {
            // In search mode, select "All"
            let totalCount = libraryManager.searchResults.count
            let allItem = LibraryFilterItem.allItem(for: newType, totalCount: totalCount)
            selectedFilterItem = allItem
            selectedSidebarItem = LibrarySidebarItem(allItemFor: newType, count: totalCount)
        } else if !filteredItems.isEmpty {
            // Not in search mode, select the first available item
            selectedFilterItem = filteredItems.first
            if let filterItem = selectedFilterItem {
                selectedSidebarItem = LibrarySidebarItem(filterItem: filterItem)
            }
        } else {
            // No items available
            selectedFilterItem = nil
            selectedSidebarItem = nil
        }

        searchText = ""
    }

    private func updateFilteredItems() {
        // Get items based on whether we're in search mode or not
        var items: [LibraryFilterItem]

        if !libraryManager.globalSearchText.isEmpty {
            var tracks = libraryManager.releaseTracks(libraryManager.searchResults, in: selectedFilterType)
            if selectedFilterType == .singlesAndEPs, let releaseScope {
                let types = libraryManager.databaseManager.getReleaseTypes()
                tracks = tracks.filter { $0.albumId.flatMap { types[$0] } == releaseScope }
            }
            items = selectedFilterType.getFilterItems(from: tracks)
        } else {
            items = libraryManager.getLibraryFilterItems(for: selectedFilterType)
            if selectedFilterType == .singlesAndEPs, let releaseScope {
                items = items.filter { $0.releaseType == releaseScope }
            }
        }

        // Apply local sidebar search filter if present
        if !searchText.isEmpty {
            let trimmedSearch = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            items = items.filter { item in
                item.name.localizedCaseInsensitiveContains(trimmedSearch)
            }
        }

        // Apply custom sorting
        filteredItems = sortItemsWithUnknownLast(items)
        selectFirstMatchIfNeeded()
    }

    // MARK: - Custom Sorting

    private func sortItemsWithUnknownLast(_ items: [LibraryFilterItem]) -> [LibraryFilterItem] {
        if let cache = sortCache,
           cache.sortAscending == sortAscending,
           cache.filterType == selectedFilterType,
           cache.input == items {
            return cache.output
        }

        var unknownItems: [LibraryFilterItem] = []
        var regularItems: [LibraryFilterItem] = []

        for item in items {
            if isUnknownItem(item) {
                unknownItems.append(item)
            } else {
                regularItems.append(item)
            }
        }

        // Sort regular items based on sortAscending state
        regularItems.sort { item1, item2 in
            let comparison = item1.name.localizedCaseInsensitiveCompare(item2.name)
            return sortAscending ?
                comparison == .orderedAscending :
                comparison == .orderedDescending
        }

        let result = regularItems + unknownItems
        sortCache = SortCache(
            input: items,
            sortAscending: sortAscending,
            filterType: selectedFilterType,
            output: result
        )
        return result
    }

    private func isUnknownItem(_ item: LibraryFilterItem) -> Bool {
        item.name == selectedFilterType.unknownPlaceholder
    }

    private func createContextMenuItems(for item: LibrarySidebarItem) -> [ContextMenuItem] {
        // Don't show context menu for "All" items
        guard !item.filterName.isEmpty else { return [] }

        let playback = EntityPlaybackMenu(libraryManager: libraryManager, playlistManager: playlistManager)
        let playbackItems = playback.items(filterType: item.filterType, filterValue: item.filterName, albumId: item.albumId)
        let managementItems = libraryManager.contextMenuItems(
            filterType: item.filterType,
            filterValue: item.filterName,
            albumId: item.albumId
        )
        return playbackItems + [.divider] + managementItems
    }
}

#Preview {
    @Previewable @State var selectedFilterType: LibraryFilterType = .artists
    @Previewable @State var selectedFilterItem: LibraryFilterItem?
    @Previewable @State var pendingSelection: LibraryFilterRequest?
    @Previewable @State var filteredItems: [LibraryFilterItem] = []
    @Previewable @State var selectedSidebarItem: LibrarySidebarItem?

    LibrarySidebarView(
        selectedFilterType: $selectedFilterType,
        selectedFilterItem: $selectedFilterItem,
        pendingSelection: $pendingSelection,
        filteredItems: $filteredItems,
        selectedSidebarItem: $selectedSidebarItem
    )
    .environmentObject(LibraryManager())
    .environmentObject(PlaylistManager())
    .frame(width: 250, height: 500)
}
