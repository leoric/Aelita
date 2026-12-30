//
// LibraryManager extension: coordinates manual and automated merging of duplicate entities.
//

import Foundation
import SwiftUI

extension LibraryManager {
    // MARK: - Request Plumbing

    func requestMerge(_ request: MergeRequest) {
        pendingMergeRequest = request
    }

    /// Look for albums that are split into duplicates and open the preview sheet with every
    /// suggested merge ticked. The sheet opens even when nothing is found, so the person sees
    /// the outcome instead of a notice that is easy to miss.
    func requestAutoAlbumMerge() {
        let databaseManager = databaseManager
        Task {
            let (albumCount, groups) = await Task.detached { () -> (Int, [AlbumAutoMergeGroup]) in
                let albums = databaseManager.getAlbumAutoMergeInfo()
                return (albums.count, AlbumAutoMerge.groups(from: albums))
            }.value
            Logger.info("Automated album merge: examined \(albumCount) albums, found \(groups.count) groups")
            await MainActor.run {
                pendingAutoAlbumMerge = AutoAlbumMergeRequest(groups: groups)
            }
        }
    }

    // MARK: - Unmerge

    func refreshMergedArtistNames() {
        let databaseManager = databaseManager
        Task {
            let names = await Task.detached { databaseManager.getMergedArtistNames() }.value
            await MainActor.run { mergedArtistNames = names }
        }
    }

    @MainActor
    func unmergeArtist(named mergedName: String) async {
        do {
            let result = try await databaseManager.unmergeArtist(mergedName: mergedName)
            await refreshAfterMerge()
            NotificationCenter.default.post(name: .libraryDataDidChange, object: nil)
            NotificationManager.shared.addMessage(
                .info,
                String(localized: "Unmerged \(result.restoredName)")
            )
        } catch {
            Logger.error("Unmerge failed: \(error)")
            NotificationManager.shared.addMessage(
                .error,
                String(localized: "Unmerge failed: \(error.localizedDescription)")
            )
        }
    }

    private func unmergeMenuItem(forArtist name: String) -> ContextMenuItem? {
        guard let merged = mergedArtistNames[name], !merged.isEmpty else { return nil }
        let items: [ContextMenuItem] = merged.map { mergedName in
            .button(title: mergedName, role: nil) {
                Task { await self.unmergeArtist(named: mergedName) }
            }
        }
        return .menu(title: String(localized: "Unmerge"), items: items)
    }

    // MARK: - Context Menu Items

    /// Pin + (when mergeable) "Merge with…" items for a Home-grid entity.
    func contextMenuItems(for entity: any Entity) -> [ContextMenuItem] {
        var items = [createPinContextMenuItem(for: entity)]
        if let album = entity as? AlbumEntity, album.name != LibraryFilterType.albums.unknownPlaceholder {
            items.append(releaseTypeMenuItem(title: album.name, albumId: album.albumId))
        }
        if let merge = createMergeContextMenuItem(for: entity) { items.append(merge) }
        if entity is ArtistEntity, let unmerge = unmergeMenuItem(forArtist: entity.name) {
            items.append(unmerge)
        }
        return items
    }

    /// Pin + (when mergeable) "Merge with…" items for a Library-sidebar filter item.
    func contextMenuItems(filterType: LibraryFilterType, filterValue: String, albumId: Int64? = nil) -> [ContextMenuItem] {
        let filterType = filterType.itemType
        var items = [createPinContextMenuItem(for: filterType, filterValue: filterValue, albumId: albumId)]
        if filterType == .albums, filterValue != filterType.unknownPlaceholder {
            items.append(releaseTypeMenuItem(title: filterValue, albumId: albumId))
        }
        if let merge = createMergeContextMenuItem(filterType: filterType, filterValue: filterValue, albumId: albumId) {
            items.append(merge)
        }
        if [.artists, .albumArtists, .composers].contains(filterType),
           let unmerge = unmergeMenuItem(forArtist: filterValue) {
            items.append(unmerge)
        }
        return items
    }

    private func releaseTypeMenuItem(title: String, albumId: Int64?) -> ContextMenuItem {
        // Read from the cache: menus can be built for every tile, so no queries here.
        let album = albumEntities.first { albumId == nil ? $0.name == title : $0.albumId == albumId }
        let current = album.flatMap { $0.isReleaseTypeManual ? $0.releaseType : nil }

        func option(_ name: String, _ type: ReleaseType?) -> ContextMenuItem {
            let isCurrent = album != nil && current == type
            return .button(title: isCurrent ? "✓ \(name)" : name, role: nil) {
                Task { await self.setReleaseType(type, title: title, albumId: albumId) }
            }
        }

        let items = [option(String(localized: "Automatic"), nil), .divider]
            + ReleaseType.allCases.map { option($0.displayName, $0) }
        return .menu(title: String(localized: "Release Type"), items: items)
    }

    @MainActor
    func setReleaseType(_ type: ReleaseType?, title: String, albumId: Int64?) async {
        guard let id = albumWinnerId(for: MergeRequest(kind: .album, name: title, albumId: albumId)) else { return }
        do {
            try await databaseManager.setReleaseType(type, albumId: id)
            await refreshEntitiesAsync(updateCounts: false)
            refreshLibraryCategories()
            NotificationCenter.default.post(name: .libraryDataDidChange, object: nil)
        } catch {
            Logger.error("Failed to set release type: \(error)")
            NotificationManager.shared.addMessage(
                .error,
                String(localized: "Couldn't change the release type: \(error.localizedDescription)")
            )
        }
    }

    private func createMergeContextMenuItem(for entity: any Entity) -> ContextMenuItem? {
        let request: MergeRequest
        if entity is ArtistEntity {
            guard entity.name != LibraryFilterType.artists.unknownPlaceholder else { return nil }
            request = MergeRequest(kind: .artist, name: entity.name)
        } else if let album = entity as? AlbumEntity {
            guard album.name != LibraryFilterType.albums.unknownPlaceholder else { return nil }
            request = MergeRequest(kind: .album, name: album.name, albumId: album.albumId)
        } else {
            return nil
        }
        return mergeButton(for: request)
    }

    private func createMergeContextMenuItem(filterType: LibraryFilterType, filterValue: String, albumId: Int64?) -> ContextMenuItem? {
        guard filterValue != filterType.unknownPlaceholder,
              let request = MergeRequest(filterType: filterType, name: filterValue, albumId: albumId) else { return nil }
        return mergeButton(for: request)
    }

    private func mergeButton(for request: MergeRequest) -> ContextMenuItem {
        .button(title: String(localized: "Merge with…"), role: nil) {
            self.requestMerge(request)
        }
    }

    // MARK: - Candidates

    /// Same-type candidates, excluding the invoked entity and the Unknown placeholder.
    func mergeCandidates(for request: MergeRequest, winnerAlbumId: Int64?) -> [MergeCandidate] {
        switch request.kind {
        case .album:
            return databaseManager.getAlbumMergeCandidates()
                .filter { $0.id != winnerAlbumId }
                .map { candidate in
                    MergeCandidate(
                        id: "album:\(candidate.id)",
                        name: candidate.title,
                        subtitle: candidate.artistName,
                        trackCount: candidate.trackCount,
                        artistName: nil,
                        albumId: candidate.id
                    )
                }
        case .artist, .albumArtist, .composer:
            let items: [LibraryFilterItem]
            switch request.kind {
            case .albumArtist: items = databaseManager.getAlbumArtistFilterItems()
            case .composer: items = databaseManager.getComposerFilterItems()
            default: items = databaseManager.getArtistFilterItems()
            }
            let placeholder = request.kind.filterType.unknownPlaceholder
            return items
                .filter { $0.name != placeholder && $0.name != request.name }
                .map { item in
                    MergeCandidate(
                        id: "artist:\(item.name)",
                        name: item.name,
                        subtitle: nil,
                        trackCount: item.count,
                        artistName: item.name,
                        albumId: nil
                    )
                }
        }
    }

    /// Resolve the winner album id: explicit from the Home grid, else the best title match.
    func albumWinnerId(for request: MergeRequest) -> Int64? {
        if let id = request.albumId { return id }
        return databaseManager.getAlbumMergeCandidates()
            .filter { $0.title == request.name }
            .max { $0.trackCount < $1.trackCount }?
            .id
    }

    // MARK: - Execution

    /// Perform the merge, then refresh cached entities/categories/pins and notify.
    @MainActor
    func performMerge(_ request: MergeRequest, selected: [MergeCandidate], newName: String, winnerAlbumId: Int64?) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let renameTo: String? = trimmed.isEmpty ? nil : trimmed

        do {
            let result: DatabaseManager.EntityMergeResult
            switch request.kind {
            case .album:
                guard let winnerId = winnerAlbumId else {
                    throw EntityMergeError.entityNotFound(request.name)
                }
                let loserIds = selected.compactMap { $0.albumId }
                result = try await databaseManager.mergeAlbums(winnerId: winnerId, loserIds: loserIds, newTitle: renameTo)
                // Rewriting tracks.album may create new duplicate keys; recompute flags.
                await databaseManager.detectAndMarkDuplicates()
            case .artist, .albumArtist, .composer:
                let loserNames = selected.compactMap { $0.artistName }
                result = try await databaseManager.mergeArtists(winnerName: request.name, loserNames: loserNames, newName: renameTo)
            }

            pendingMergeRequest = nil
            await refreshAfterMerge()

            NotificationManager.shared.addMessage(
                .info,
                String(localized: "Merged \(result.mergedCount) into \(result.canonicalName)")
            )
        } catch {
            Logger.error("Merge failed: \(error)")
            NotificationManager.shared.addMessage(
                .error,
                String(localized: "Merge failed: \(error.localizedDescription)")
            )
        }
    }

    /// Merge the ticked albums of the automated preview, each into the album of its group.
    @MainActor
    func performAutoAlbumMerge(_ groups: [AlbumAutoMergeGroup], selectedAlbumIds: Set<Int64>) async {
        let merges = groups.map { group in
            (winnerId: group.winner.id, loserIds: group.members.map(\.album.id).filter { selectedAlbumIds.contains($0) })
        }
        guard merges.contains(where: { !$0.loserIds.isEmpty }) else { return }

        do {
            let mergedCount = try await databaseManager.mergeAlbumGroups(merges)
            // Rewriting tracks.album may create new duplicate keys; recompute flags.
            await databaseManager.detectAndMarkDuplicates()

            pendingAutoAlbumMerge = nil
            await refreshAfterMerge()

            NotificationManager.shared.addMessage(
                .info,
                String(localized: "Merged \(mergedCount) duplicate albums")
            )
        } catch {
            Logger.error("Automated album merge failed: \(error)")
            NotificationManager.shared.addMessage(
                .error,
                String(localized: "Merge failed: \(error.localizedDescription)")
            )
        }
    }

    /// Refresh cached entities, categories, pins and counts after a merge changed the library.
    @MainActor
    private func refreshAfterMerge() async {
        await refreshEntitiesAsync(updateCounts: false)
        refreshLibraryCategories()
        await loadPinnedItems()
        updateTotalCounts()
    }
}
