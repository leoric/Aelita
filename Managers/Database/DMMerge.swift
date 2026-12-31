//
// DatabaseManager extension: manual merging of duplicate entities.
//
// Artists, album artists and composers share the `artists` table (distinguished by
// `track_artists.role`), so one engine covers all three; albums have their own. Merges
// are group-only: they rewrite normalized relationships and record an alias (old name to
// canonical) so a merge survives re-ingestion, but never touch the raw tag strings. The
// album engine is the exception, rewriting `tracks.album` because the Library sidebar
// matches albums by that string column.
//

import Foundation
import GRDB

enum EntityMergeError: LocalizedError {
    case entityNotFound(String)

    var errorDescription: String? {
        switch self {
        case .entityNotFound(let name):
            return "Could not find the entity to merge: \(name)"
        }
    }
}

extension DatabaseManager {
    struct EntityMergeResult {
        let mergedCount: Int
        let canonicalName: String
    }

    // MARK: - Artist Merge (artists / album artists / composers)

    @discardableResult
    func mergeArtists(winnerName: String, loserNames: [String], newName: String?) async throws -> EntityMergeResult {
        try await dbQueue.write { db in
            try self.mergeArtists(winnerName: winnerName, loserNames: loserNames, newName: newName, in: db)
        }
    }

    @discardableResult
    func mergeArtists(winnerName: String, loserNames: [String], newName: String?, in db: Database) throws -> EntityMergeResult {
        guard let winner = try artistRow(named: winnerName, in: db), let winnerId = winner.id else {
            throw EntityMergeError.entityNotFound(winnerName)
        }

        let unknownPlaceholders: Set<String> = [
            LibraryFilterType.artists.unknownPlaceholder,
            LibraryFilterType.albumArtists.unknownPlaceholder,
            LibraryFilterType.composers.unknownPlaceholder
        ]
        var loserIds: [Int64] = []
        var loserAliases: [(normalized: String, display: String)] = []
        for name in loserNames where !unknownPlaceholders.contains(name) {
            guard let row = try artistRow(named: name, in: db), let id = row.id,
                  id != winnerId, !loserIds.contains(id) else { continue }
            loserIds.append(id)
            loserAliases.append((row.normalizedName, row.name))
        }

        // Renaming into an existing artist would violate the unique normalized_name index, so fold it in.
        let trimmedNew = newName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let renameTarget: String? = (trimmedNew?.isEmpty == false && trimmedNew != winner.name) ? trimmedNew : nil
        let newNormalized = renameTarget.map { ArtistParser.normalizeArtistName($0) }
        if let newNormalized, newNormalized != winner.normalizedName,
           let collide = try Artist.filter(Artist.Columns.normalizedName == newNormalized).fetchOne(db),
           let collideId = collide.id, collideId != winnerId, !loserIds.contains(collideId) {
            loserIds.append(collideId)
            loserAliases.append((collide.normalizedName, collide.name))
        }

        guard !loserIds.isEmpty || renameTarget != nil else {
            return EntityMergeResult(mergedCount: 0, canonicalName: winner.name)
        }

        if !loserIds.isEmpty {
            let marks = databaseQuestionMarks(count: loserIds.count)
            let winnerThenLosers = StatementArguments([winnerId] + loserIds)

            // OR IGNORE sidesteps composite-PK collisions; the DELETE clears the ignored loser rows.
            try db.execute(sql: "UPDATE OR IGNORE track_artists SET artist_id = ? WHERE artist_id IN (\(marks))", arguments: winnerThenLosers)
            try TrackArtist.filter(loserIds.contains(TrackArtist.Columns.artistId)).deleteAll(db)
            try db.execute(sql: "UPDATE OR IGNORE album_artists SET artist_id = ? WHERE artist_id IN (\(marks))", arguments: winnerThenLosers)
            try AlbumArtist.filter(loserIds.contains(AlbumArtist.Columns.artistId)).deleteAll(db)

            try carryOverArtistMetadata(winnerId: winnerId, loserIds: loserIds, in: db)

            // Redirect aliases that pointed at a loser to keep chains flat.
            try ArtistAlias
                .filter(loserIds.contains(ArtistAlias.Columns.canonicalArtistId))
                .updateAll(db, ArtistAlias.Columns.canonicalArtistId.set(to: winnerId))

            for alias in loserAliases {
                try writeArtistAlias(normalized: alias.normalized, display: alias.display, canonicalId: winnerId, in: db)
            }

            try Artist.filter(loserIds.contains(Artist.Columns.id)).deleteAll(db)
        }

        if let renameTarget, let newNormalized {
            if newNormalized != winner.normalizedName {
                // Keep the winner's old name resolvable on future ingests.
                try writeArtistAlias(normalized: winner.normalizedName, display: winner.name, canonicalId: winnerId, in: db)
                try ArtistAlias.filter(ArtistAlias.Columns.normalizedAlias == newNormalized).deleteAll(db)
            }
            try Artist.filter(Artist.Columns.id == winnerId).updateAll(
                db,
                Artist.Columns.name.set(to: renameTarget),
                Artist.Columns.normalizedName.set(to: newNormalized),
                Artist.Columns.sortName.set(to: renameTarget),
                Artist.Columns.updatedAt.set(to: Date())
            )
        }

        try reconcileArtistPins(loserNames: loserAliases.map { $0.display }, oldName: winner.name, newName: renameTarget, in: db)
        try updateArtistStats(in: db)

        return EntityMergeResult(mergedCount: loserIds.count, canonicalName: renameTarget ?? winner.name)
    }

    // MARK: - Artist Unmerge

    struct ArtistUnmergeResult {
        let restoredName: String
        /// Tracks whose credits went back to the restored artist.
        let trackCount: Int
    }

    /// Merged-away names, keyed by the name of the artist that absorbed them.
    func getMergedArtistNames() -> [String: [String]] {
        let sql = """
            SELECT artists.name AS canonical, artist_aliases.display_name AS merged
            FROM artist_aliases
            JOIN artists ON artists.id = artist_aliases.canonical_artist_id
            ORDER BY artist_aliases.display_name COLLATE NOCASE
            """
        do {
            return try dbQueue.read { db in
                var names: [String: [String]] = [:]
                for row in try Row.fetchAll(db, sql: sql) {
                    names[row["canonical"], default: []].append(row["merged"])
                }
                return names
            }
        } catch {
            Logger.error("Failed to get merged artist names: \(error)")
            return [:]
        }
    }

    /// Undo one merged-away name. Merges never touch the tag strings, so the credits are
    /// derived again from the tags of the tracks the canonical artist holds.
    @discardableResult
    func unmergeArtist(mergedName: String) async throws -> ArtistUnmergeResult {
        // Parse the way a scan does.
        ArtistParser.loadKnownArtists()
        defer { ArtistParser.unloadKnownArtists() }

        return try await dbQueue.write { db in
            try self.unmergeArtist(mergedName: mergedName, in: db)
        }
    }

    private func unmergeArtist(mergedName: String, in db: Database) throws -> ArtistUnmergeResult {
        let normalized = ArtistParser.normalizeArtistName(mergedName)
        let aliasFilter = ArtistAlias.filter(ArtistAlias.Columns.normalizedAlias == normalized)
        guard let alias = try aliasFilter.fetchOne(db),
              let canonical = try Artist.fetchOne(db, key: alias.canonicalArtistId),
              let canonicalId = canonical.id else {
            throw EntityMergeError.entityNotFound(mergedName)
        }

        // Read before anything changes: every credit the alias produced now points here.
        let tracks = try FullTrack
            .filter(
                sql: "id IN (SELECT track_id FROM track_artists WHERE artist_id = ?)",
                arguments: [canonicalId]
            )
            .fetchAll(db)

        try aliasFilter.deleteAll(db)
        let restored = try findOrCreateArtist(alias.displayName, in: db)
        guard let restoredId = restored.id else {
            throw EntityMergeError.entityNotFound(mergedName)
        }

        // The restored artist has no credits yet, so the library query leaves it out. Without
        // it, a name like "A & B" would be split while re-reading the tags.
        var lookup = try artistNamesByRole(in: db)
        for role in [TrackArtist.Role.artist, TrackArtist.Role.composer, TrackArtist.Role.albumArtist] {
            lookup[role, default: [:]][restored.normalizedName] = restored.name
        }
        ArtistParser.setLibraryArtists(lookup)

        var changedTracks: [FullTrack] = []
        for track in tracks {
            if try restoreCredits(of: track, to: restored.normalizedName, in: db) {
                changedTracks.append(track)
            }
        }

        try restoreAlbumCredits(
            for: changedTracks,
            canonical: (canonicalId, canonical.normalizedName),
            restored: (restoredId, restored.normalizedName),
            in: db
        )

        if changedTracks.isEmpty {
            // The tags no longer mention the name, so there is no artist to bring back.
            try removeArtistIfUncredited(restoredId, in: db)
        } else {
            try foldEmptiedRename(canonicalId: canonicalId, into: restoredId, in: db)
        }

        try updateEntityStats(in: db)
        ArtistParser.setLibraryArtists(try artistNamesByRole(in: db))

        return ArtistUnmergeResult(restoredName: alias.displayName, trackCount: changedTracks.count)
    }

    /// Rewrites each role of the track whose tag names the restored artist. Other roles are left alone.
    private func restoreCredits(of track: FullTrack, to restoredName: String, in db: Database) throws -> Bool {
        guard let trackId = track.trackId else { return false }

        let fields: [(role: String, value: String?)] = [
            (TrackArtist.Role.artist, track.artist == "Unknown Artist" ? nil : track.artist),
            (TrackArtist.Role.composer, track.composer == "Unknown Composer" ? nil : track.composer),
            (TrackArtist.Role.albumArtist, resolvedAlbumArtistField(for: track))
        ]

        var changed = false
        for (role, value) in fields {
            guard let value, !value.isEmpty,
                  parsedNames(value, role: role).contains(restoredName) else { continue }
            try TrackArtist
                .filter(TrackArtist.Columns.trackId == trackId && TrackArtist.Columns.role == role)
                .deleteAll(db)
            try processArtistsForField(value, trackId: trackId, role: role, in: db)
            changed = true
        }
        return changed
    }

    private func parsedNames(_ field: String, role: String) -> Set<String> {
        Set(ArtistParser.parse(field, role: role).map { ArtistParser.normalizeArtistName($0) })
    }

    private func isFiledUnder(_ track: FullTrack, _ artistName: String) -> Bool {
        primaryAlbumArtistName(for: track).map { ArtistParser.normalizeArtistName($0) } == artistName
    }

    private func restoreAlbumCredits(
        for changedTracks: [FullTrack],
        canonical: (id: Int64, name: String),
        restored: (id: Int64, name: String),
        in db: Database
    ) throws {
        for albumId in Set(changedTracks.compactMap(\.albumId)) {
            let tracks = try FullTrack.filter(FullTrack.Columns.albumId == albumId).fetchAll(db)
            var affected: Set<Int64> = [albumId]

            // An album holding both artists' own tracks (a rescan after the merge can put
            // them together) is split, as a fresh scan would have kept them apart.
            let movers = tracks.filter { isFiledUnder($0, restored.name) }
            let isCanonicalAlbum = try AlbumArtist
                .filter(AlbumArtist.Columns.albumId == albumId)
                .filter(AlbumArtist.Columns.artistId == canonical.id)
                .filter(AlbumArtist.Columns.role == AlbumArtist.Role.primary)
                .fetchCount(db) > 0
            if isCanonicalAlbum && tracks.contains(where: { isFiledUnder($0, canonical.name) }) {
                let coverId = try ArtworkStore.albumArtworkId(albumId, in: db)
                for var track in movers {
                    try processTrackAlbum(&track, in: db)
                    guard let trackId = track.trackId, let target = track.albumId, target != albumId else { continue }
                    try FullTrack
                        .filter(FullTrack.Columns.trackId == trackId)
                        .updateAll(db, FullTrack.Columns.albumId.set(to: target))
                    if let coverId {
                        try Album
                            .filter(Album.Columns.id == target && Album.Columns.artworkId == nil)
                            .updateAll(db, Album.Columns.artworkId.set(to: coverId))
                    }
                    affected.insert(target)
                }
            }

            for id in affected {
                try settleAlbumCredits(albumId: id, canonical: canonical, restored: restored, in: db)
            }
        }
    }

    /// Adjusts only the two artists' rows, keeping credits an album merge may have added.
    private func settleAlbumCredits(
        albumId: Int64,
        canonical: (id: Int64, name: String),
        restored: (id: Int64, name: String),
        in db: Database
    ) throws {
        let tracks = try FullTrack.filter(FullTrack.Columns.albumId == albumId).fetchAll(db)
        func isCredited(_ name: String) -> Bool {
            tracks.contains {
                isFiledUnder($0, name) || parsedNames($0.artist, role: TrackArtist.Role.artist).contains(name)
            }
        }
        guard isCredited(restored.name) else { return }

        let rows = try AlbumArtist.filter(AlbumArtist.Columns.albumId == albumId).fetchAll(db)
        let canonicalRows = rows.filter { $0.artistId == canonical.id }
        let hasRestored = rows.contains { $0.artistId == restored.id }

        if !canonicalRows.isEmpty && !isCredited(canonical.name) {
            try db.execute(
                sql: "UPDATE OR IGNORE album_artists SET artist_id = ? WHERE album_id = ? AND artist_id = ?",
                arguments: [restored.id, albumId, canonical.id]
            )
            try AlbumArtist
                .filter(AlbumArtist.Columns.albumId == albumId && AlbumArtist.Columns.artistId == canonical.id)
                .deleteAll(db)
            return
        }

        let next = (rows.map(\.position).max() ?? -1) + 1
        if let primary = canonicalRows.first(where: { $0.role == AlbumArtist.Role.primary }),
           tracks.contains(where: { isFiledUnder($0, restored.name) }),
           !tracks.contains(where: { isFiledUnder($0, canonical.name) }) {
            // The album was the restored artist's; the canonical one only appears on it.
            try AlbumArtist
                .filter(AlbumArtist.Columns.albumId == albumId)
                .filter([canonical.id, restored.id].contains(AlbumArtist.Columns.artistId))
                .deleteAll(db)
            try AlbumArtist(
                albumId: albumId,
                artistId: restored.id,
                role: AlbumArtist.Role.primary,
                position: primary.position
            ).insert(db)
            try AlbumArtist(
                albumId: albumId,
                artistId: canonical.id,
                role: AlbumArtist.Role.featured,
                position: next
            ).insert(db)
        } else if !hasRestored {
            try AlbumArtist(
                albumId: albumId,
                artistId: restored.id,
                role: AlbumArtist.Role.featured,
                position: next
            ).insert(db)
        }
    }

    private func isUncredited(_ artistId: Int64, in db: Database) throws -> Bool {
        let tracks = try TrackArtist.filter(TrackArtist.Columns.artistId == artistId).fetchCount(db)
        let albums = try AlbumArtist.filter(AlbumArtist.Columns.artistId == artistId).fetchCount(db)
        return tracks == 0 && albums == 0
    }

    private func removeArtistIfUncredited(_ artistId: Int64, in db: Database) throws {
        guard try isUncredited(artistId, in: db) else { return }
        try Artist.filter(Artist.Columns.id == artistId).deleteAll(db)
    }

    /// Unmerging the old name of a renamed artist can leave the new name with nothing. Its
    /// picture, bio and pins then follow the tracks back.
    private func foldEmptiedRename(canonicalId: Int64, into restoredId: Int64, in db: Database) throws {
        let otherAliases = try ArtistAlias
            .filter(ArtistAlias.Columns.canonicalArtistId == canonicalId)
            .fetchCount(db)
        guard otherAliases == 0, try isUncredited(canonicalId, in: db),
              let canonical = try Artist.fetchOne(db, key: canonicalId),
              let restored = try Artist.fetchOne(db, key: restoredId) else { return }

        try carryOverArtistMetadata(winnerId: restoredId, loserIds: [canonicalId], in: db)
        try reconcileArtistPins(loserNames: [], oldName: canonical.name, newName: restored.name, in: db)
        try Artist.filter(Artist.Columns.id == canonicalId).deleteAll(db)
    }

    // MARK: - Album Merge

    @discardableResult
    func mergeAlbums(winnerId: Int64, loserIds: [Int64], newTitle: String?) async throws -> EntityMergeResult {
        try await dbQueue.write { db in
            try self.mergeAlbums(winnerId: winnerId, loserIds: loserIds, newTitle: newTitle, in: db)
        }
    }

    /// Merge several groups of albums in one transaction, so a failure part-way leaves the
    /// library untouched. Titles are kept as the winners have them.
    @discardableResult
    func mergeAlbumGroups(_ groups: [(winnerId: Int64, loserIds: [Int64])]) async throws -> Int {
        try await dbQueue.write { db in
            var merged = 0
            for group in groups where !group.loserIds.isEmpty {
                merged += try self.mergeAlbums(winnerId: group.winnerId, loserIds: group.loserIds, newTitle: nil, in: db).mergedCount
            }
            return merged
        }
    }

    @discardableResult
    func mergeAlbums(winnerId: Int64, loserIds rawLoserIds: [Int64], newTitle: String?, in db: Database) throws -> EntityMergeResult {
        guard let winner = try Album.fetchOne(db, key: winnerId) else {
            throw EntityMergeError.entityNotFound("album #\(winnerId)")
        }

        let loserIds = Array(Set(rawLoserIds.filter { $0 != winnerId }))
        let trimmed = newTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let renameTarget: String? = (trimmed?.isEmpty == false && trimmed != winner.title) ? trimmed : nil
        let canonicalTitle = renameTarget ?? winner.title

        guard !loserIds.isEmpty || renameTarget != nil else {
            return EntityMergeResult(mergedCount: 0, canonicalName: winner.title)
        }

        var loserTitles: [String] = []
        if !loserIds.isEmpty {
            // Capture alias keys before deletes remove the album_artists rows they read.
            var loserAliasKeys: [(key: String, title: String)] = []
            let losers = try Album.filter(loserIds.contains(Album.Columns.id)).fetchAll(db)
            loserTitles = losers.map { $0.title }
            for loser in losers {
                guard let id = loser.id else { continue }
                let normalizedArtist = try albumPrimaryArtistNormalized(albumId: id, in: db)
                loserAliasKeys.append((ScanLookupCache.albumKey(loser.normalizedTitle, normalizedArtist), loser.title))
            }

            let marks = databaseQuestionMarks(count: loserIds.count)
            let winnerThenLosers = StatementArguments([winnerId] + loserIds)

            try Track.filter(loserIds.contains(Track.Columns.albumId)).updateAll(db, Track.Columns.albumId.set(to: winnerId))
            // OR IGNORE sidesteps composite-PK collisions; the DELETE clears the ignored loser rows.
            try db.execute(sql: "UPDATE OR IGNORE album_artists SET album_id = ? WHERE album_id IN (\(marks))", arguments: winnerThenLosers)
            try AlbumArtist.filter(loserIds.contains(AlbumArtist.Columns.albumId)).deleteAll(db)

            // Album.encode does not write the cover, so this has to be an explicit column update.
            if winner.artworkId == nil, let donorId = losers.compactMap(\.artworkId).first {
                try Album
                    .filter(Album.Columns.id == winnerId)
                    .updateAll(
                        db,
                        Album.Columns.artworkId.set(to: donorId),
                        Album.Columns.updatedAt.set(to: Date())
                    )
            }

            try AlbumAlias
                .filter(loserIds.contains(AlbumAlias.Columns.canonicalAlbumId))
                .updateAll(db, AlbumAlias.Columns.canonicalAlbumId.set(to: winnerId))
            for alias in loserAliasKeys {
                try writeAlbumAlias(key: alias.key, displayTitle: alias.title, canonicalId: winnerId, in: db)
            }

            try Album.filter(loserIds.contains(Album.Columns.id)).deleteAll(db)
        }

        // Unify tracks.album so the string-based Library sidebar groups them together.
        try Track.filter(Track.Columns.albumId == winnerId).updateAll(db, Track.Columns.album.set(to: canonicalTitle))

        if let renameTarget {
            let newNormalized = Album.normalizeTitle(renameTarget)
            let oldArtist = try albumPrimaryArtistNormalized(albumId: winnerId, in: db)
            try writeAlbumAlias(
                key: ScanLookupCache.albumKey(winner.normalizedTitle, oldArtist),
                displayTitle: winner.title,
                canonicalId: winnerId,
                in: db
            )
            try AlbumAlias
                .filter(AlbumAlias.Columns.normalizedKey == ScanLookupCache.albumKey(newNormalized, oldArtist))
                .deleteAll(db)
            try Album.filter(Album.Columns.id == winnerId).updateAll(
                db,
                Album.Columns.title.set(to: renameTarget),
                Album.Columns.normalizedTitle.set(to: newNormalized),
                Album.Columns.sortTitle.set(to: renameTarget),
                Album.Columns.updatedAt.set(to: Date())
            )
        }

        try reconcileAlbumPins(loserIds: loserIds, loserTitles: loserTitles, winnerId: winnerId, newTitle: renameTarget, in: db)
        try updateAlbumStats(in: db)

        return EntityMergeResult(mergedCount: loserIds.count, canonicalName: canonicalTitle)
    }

    // MARK: - Helpers

    /// Resolve an artist by display name or normalized name (mirrors the ingestion lookup).
    private func artistRow(named name: String, in db: Database) throws -> Artist? {
        let normalized = ArtistParser.normalizeArtistName(name)
        return try Artist
            .filter((Artist.Columns.name == name) || (Artist.Columns.normalizedName == normalized))
            .fetchOne(db)
    }

    private func albumPrimaryArtistNormalized(albumId: Int64, in db: Database) throws -> String? {
        let sql = """
            SELECT artists.normalized_name AS n
            FROM album_artists
            JOIN artists ON artists.id = album_artists.artist_id
            WHERE album_artists.album_id = ? AND album_artists.role = 'primary'
            ORDER BY album_artists.position
            LIMIT 1
            """
        return try Row.fetchOne(db, sql: sql, arguments: [albumId])?["n"]
    }

    private func carryOverArtistMetadata(winnerId: Int64, loserIds: [Int64], in db: Database) throws {
        guard let winner = try Artist.fetchOne(db, key: winnerId) else { return }
        let losers = try Artist.filter(loserIds.contains(Artist.Columns.id)).fetchAll(db)

        var changed = false
        if winner.artworkId == nil, let donorId = losers.compactMap(\.artworkId).first {
            winner.artworkId = donorId
            changed = true
        }
        if winner.imageUrl == nil, let donor = losers.first(where: { $0.imageUrl != nil }) {
            winner.imageUrl = donor.imageUrl
            winner.imageSource = donor.imageSource
            winner.imageUpdatedAt = donor.imageUpdatedAt
            changed = true
        }
        if winner.bio == nil, let donor = losers.first(where: { $0.bio != nil }) {
            winner.bio = donor.bio
            winner.bioSource = donor.bioSource
            winner.bioUpdatedAt = donor.bioUpdatedAt
            changed = true
        }
        if changed { try winner.update(db) }
    }

    private func writeArtistAlias(normalized: String, display: String, canonicalId: Int64, in db: Database) throws {
        try ArtistAlias(normalizedAlias: normalized, displayName: display, canonicalArtistId: canonicalId).insert(db)
    }

    private func writeAlbumAlias(key: String, displayTitle: String, canonicalId: Int64, in db: Database) throws {
        try AlbumAlias(normalizedKey: key, displayTitle: displayTitle, canonicalAlbumId: canonicalId).insert(db)
    }

    private func reconcileArtistPins(loserNames: [String], oldName: String, newName: String?, in db: Database) throws {
        let isLibraryItem = PinnedItem.Columns.itemType == PinnedItem.ItemType.library.rawValue
        let artistTypes = [
            LibraryFilterType.artists.rawValue,
            LibraryFilterType.albumArtists.rawValue,
            LibraryFilterType.composers.rawValue
        ]
        if !loserNames.isEmpty {
            try PinnedItem
                .filter(isLibraryItem)
                .filter(artistTypes.contains(PinnedItem.Columns.filterType))
                .filter(loserNames.contains(PinnedItem.Columns.filterValue))
                .deleteAll(db)
        }
        if let newName, newName != oldName {
            try PinnedItem
                .filter(isLibraryItem)
                .filter(artistTypes.contains(PinnedItem.Columns.filterType))
                .filter(PinnedItem.Columns.filterValue == oldName)
                .updateAll(db, PinnedItem.Columns.filterValue.set(to: newName), PinnedItem.Columns.displayName.set(to: newName))
        }
    }

    private func reconcileAlbumPins(loserIds: [Int64], loserTitles: [String], winnerId: Int64, newTitle: String?, in db: Database) throws {
        let isLibraryItem = PinnedItem.Columns.itemType == PinnedItem.ItemType.library.rawValue

        // Precise: pins that reference a loser album by id.
        if !loserIds.isEmpty {
            try PinnedItem.filter(loserIds.contains(PinnedItem.Columns.albumId)).deleteAll(db)
        }

        // Legacy title-only pins (nil albumId): only remove when no album with that title
        // survives, so a pin meant for an unrelated same-title album is never deleted.
        for title in Set(loserTitles) where try Album.filter(Album.Columns.title == title).fetchCount(db) == 0 {
            try PinnedItem
                .filter(isLibraryItem)
                .filter(PinnedItem.Columns.filterType == LibraryFilterType.albums.rawValue)
                .filter(PinnedItem.Columns.albumId == nil)
                .filter(PinnedItem.Columns.filterValue == title)
                .deleteAll(db)
        }

        if let newTitle {
            try PinnedItem
                .filter(isLibraryItem)
                .filter(PinnedItem.Columns.albumId == winnerId)
                .updateAll(db, PinnedItem.Columns.filterValue.set(to: newTitle), PinnedItem.Columns.displayName.set(to: newTitle))
        }
    }

    // MARK: - Merge Candidates

    /// A selectable album in the merge sheet. Albums must be identified by id since titles
    /// are not unique, unlike artist-type entities keyed by their unique name.
    struct AlbumMergeCandidate: Identifiable {
        let id: Int64
        let title: String
        let artistName: String?
        let trackCount: Int
    }

    func getAlbumMergeCandidates() -> [AlbumMergeCandidate] {
        do {
            return try dbQueue.read { db in
                // Raw SQL: the primary-album-artist correlated subquery doesn't map cleanly
                // to GRDB's query interface (mirrors getAlbumEntities).
                let sql = """
                    SELECT
                        albums.id AS id,
                        albums.title AS title,
                        albums.total_tracks AS track_count,
                        (SELECT artists.name
                         FROM album_artists
                         JOIN artists ON artists.id = album_artists.artist_id
                         WHERE album_artists.album_id = albums.id AND album_artists.role = 'primary'
                         ORDER BY album_artists.position
                         LIMIT 1) AS artist_name
                    FROM albums
                    WHERE albums.total_tracks > 0
                    ORDER BY albums.sort_title COLLATE NOCASE
                    """
                return try Row.fetchAll(db, sql: sql).compactMap { row in
                    guard let id = row["id"] as Int64? else { return nil }
                    return AlbumMergeCandidate(
                        id: id,
                        title: row["title"] as String? ?? "",
                        artistName: row["artist_name"] as String?,
                        trackCount: (row["track_count"] as Int?) ?? 0
                    )
                }
            }
        } catch {
            Logger.error("Failed to get album merge candidates: \(error)")
            return []
        }
    }

    /// Every album with what the automated merge compares: title, artist and whether all of its
    /// tracks are flagged as compilation tracks. The artist is resolved like the album grids do
    /// (primary album artist, else the tracks' album artist tag, else their artist tag), so two
    /// albums that look the same on screen are compared as the same. Counts come from the joined
    /// tracks, since `albums.total_tracks` drifts.
    func getAlbumAutoMergeInfo() -> [AlbumMergeInfo] {
        let releaseTypes = getReleaseTypes()
        do {
            return try dbQueue.read { db in
                let sql = """
                    SELECT
                        albums.id AS id,
                        albums.title AS title,
                        (SELECT artists.name
                         FROM album_artists
                         JOIN artists ON artists.id = album_artists.artist_id
                         WHERE album_artists.album_id = albums.id AND album_artists.role = 'primary'
                         ORDER BY album_artists.position
                         LIMIT 1) AS primary_artist,
                        NULLIF(MAX(tracks.album_artist), '') AS tag_album_artist,
                        NULLIF(MAX(tracks.artist), '') AS tag_artist,
                        COUNT(tracks.id) AS actual_tracks,
                        COALESCE(SUM(CASE WHEN tracks.compilation = 1 THEN 1 ELSE 0 END), 0) AS compilation_tracks
                    FROM albums
                    LEFT JOIN tracks ON tracks.album_id = albums.id
                    GROUP BY albums.id
                    HAVING COUNT(tracks.id) > 0
                    """
                return try Row.fetchAll(db, sql: sql).compactMap { row in
                    guard let id = row["id"] as Int64? else { return nil }
                    let title = row["title"] as String? ?? ""
                    let actual = (row["actual_tracks"] as Int?) ?? 0
                    let compilation = (row["compilation_tracks"] as Int?) ?? 0
                    let artist = Self.autoMergeArtistName(
                        primary: row["primary_artist"] as String?,
                        tagAlbumArtist: row["tag_album_artist"] as String?,
                        tagArtist: row["tag_artist"] as String?
                    )
                    return AlbumMergeInfo(
                        id: id,
                        title: title,
                        normalizedTitle: Album.normalizeTitle(title),
                        artistName: artist,
                        artistKeys: Self.autoMergeArtistKeys(artist),
                        trackCount: actual,
                        isEntirelyCompilation: compilation == actual,
                        releaseType: releaseTypes[id] ?? .album
                    )
                }
            }
        } catch {
            Logger.error("Failed to get album auto-merge info: \(error)")
            return []
        }
    }

    /// The artist an album is shown under, exactly as `getAlbumEntities` resolves it.
    private static func autoMergeArtistName(primary: String?, tagAlbumArtist: String?, tagArtist: String?) -> String? {
        let unknown = "Unknown Artist"
        if let primary, !primary.isEmpty { return primary }
        if let tagAlbumArtist, tagAlbumArtist != unknown { return tagAlbumArtist }
        if let tagArtist, tagArtist != unknown { return tagArtist }
        return nil
    }

    /// Spellings under which an artist counts as the same: the whole name, and its first artist
    /// when it is a multi-artist string ("A & B" also counts as "A").
    private static func autoMergeArtistKeys(_ name: String?) -> Set<String> {
        guard let name, !name.isEmpty else { return [] }
        var keys: Set<String> = [ArtistParser.normalizeArtistName(name)]
        if let first = ArtistParser.parse(name, role: TrackArtist.Role.artist).first {
            keys.insert(ArtistParser.normalizeArtistName(first))
        }
        keys.remove("")
        return keys
    }
}
