//
// LibraryManager class extension
//
// This extension contains methods querying tracks across Library,
// the methods internally use DatabaseManager methods to work with database.
//

import Foundation

extension LibraryManager {
    func getTracksInFolder(_ folder: Folder) -> [Track] {
        guard let folderId = folder.id else {
            Logger.error("Folder has no ID")
            return []
        }

        return databaseManager.getTracksForFolder(folderId)
    }

    func getTracksBy(filterType: LibraryFilterType, value: String, albumId: Int64? = nil) -> [Track] {
        if filterType.usesMultiArtistParsing && value != filterType.unknownPlaceholder {
            return databaseManager.getTracksByFilterTypeContaining(filterType, value: value)
        } else {
            return databaseManager.getTracksByFilterType(filterType, value: value, albumId: albumId)
        }
    }

    func getLibraryFilterItems(for filterType: LibraryFilterType) -> [LibraryFilterItem] {
        if let cachedItems = cachedLibraryCategories[filterType] {
            Logger.info("Returning cached library filter items for \(filterType)")
            return cachedItems
        }

        let items = getLibraryFilterItemsFromDatabase(for: filterType)
        cachedLibraryCategories[filterType] = items

        return items
    }

    /// Cache read with no query behind it, for callers that must not block the main actor.
    func cachedLibraryFilterItems(for filterType: LibraryFilterType) -> [LibraryFilterItem]? {
        cachedLibraryCategories[filterType]
    }

    /// Serves the cache when warm and otherwise queries off-main. `getLibraryFilterItems`
    /// runs a full GROUP BY aggregation on a miss, which is a visible stall on a large library.
    func libraryFilterItems(for filterType: LibraryFilterType) async -> [LibraryFilterItem] {
        if let cached = await MainActor.run(body: { cachedLibraryCategories[filterType] }) {
            return cached
        }

        let items = await Task.detached(priority: .userInitiated) { [self] in
            getLibraryFilterItemsFromDatabase(for: filterType)
        }.value

        await MainActor.run { cachedLibraryCategories[filterType] = items }
        return items
    }

    /// Narrows tracks (e.g. search results) to the releases listed under an album category.
    func releaseTracks(_ tracks: [Track], in filterType: LibraryFilterType) -> [Track] {
        guard filterType.isAlbumBased else { return tracks }
        let types = databaseManager.getReleaseTypes()
        return tracks.filter { track in
            (track.albumId.flatMap { types[$0] } ?? .album).belongs(in: filterType)
        }
    }

    /// Sends a "go to album" request to whichever category lists that release.
    func routedToReleaseCategory(_ request: LibraryFilterRequest) -> LibraryFilterRequest {
        guard request.filterType.isAlbumBased,
              let albumId = albumWinnerId(for: MergeRequest(kind: .album, name: request.value, albumId: request.albumId))
        else { return request }
        let type = databaseManager.getReleaseTypes()[albumId] ?? .album
        return LibraryFilterRequest(
            filterType: type == .album ? .albums : .singlesAndEPs,
            value: request.value,
            albumId: albumId
        )
    }

    func libraryFilterTrackCount(for filterType: LibraryFilterType, value: String, albumId: Int64? = nil) -> Int {
        var items = getLibraryFilterItems(for: filterType)
        if filterType == .albums, let albumId {
            // A pinned release may be listed under Singles & EPs.
            items += getLibraryFilterItems(for: .singlesAndEPs)
            return items.first { $0.albumId == albumId }?.count ?? 0
        }
        return items.first { $0.name == value }?.count ?? 0
    }

    func getTrackCountsByFolderPath() -> [String: Int] {
        databaseManager.getTrackCountsByFolderPath()
    }

    /// Waits for a pause in typing before searching.
    func searchTextDidChange() {
        updateSearchResults(after: TimeConstants.searchDebounceDuration)
    }

    /// Searches for the current text, replacing any search still under way. The database
    /// is queried off the main thread.
    /// - Returns: The running search, or nil if `searchResults` is already up to date.
    @discardableResult
    func updateSearchResults(after delay: UInt64 = 0) -> Task<Void, Never>? {
        searchTask?.cancel()
        searchTask = nil

        // Anything shorter doesn't reach the database (see `LibrarySearch`).
        let query = globalSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2 else {
            // When not searching, don't populate searchResults with all tracks
            searchResults = globalSearchText.isEmpty ? [] : LibrarySearch.searchTracks(tracks, with: globalSearchText)
            finishSearch()
            return nil
        }

        isSearchPending = true
        let database = databaseManager
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }

            let results = await Task.detached(priority: .userInitiated) { database.searchTracks(query) }.value
            guard !Task.isCancelled, let self else { return }

            self.searchResults = results
            self.finishSearch()
        }
        searchTask = task
        return task
    }

    private func finishSearch() {
        isSearchPending = false
        searchRevision += 1
    }
}
