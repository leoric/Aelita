import Foundation

enum LibrarySearch {
    // MARK: - Track Search

    /// Searches the library database for tracks matching a query string
    /// - Parameters:
    ///   - tracks: Returned unchanged when the query is empty
    ///   - query: The search query string
    /// - Returns: Filtered tracks that match the query
    static func searchTracks(_ tracks: [Track], with query: String) -> [Track] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return tracks }
        
        // Require at least 2 characters for search
        guard trimmedQuery.count >= 2 else { return [] }

        if let coordinator = AppCoordinator.shared {
            return coordinator.libraryManager.databaseManager.searchTracks(trimmedQuery)
        }

        // If no coordinator available (shouldn't happen in normal app flow)
        // Return empty results
        Logger.warning("AppCoordinator not available for search")
        return []
    }
}
