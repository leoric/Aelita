//
// DatabaseManager class extension
//
// This extension contains all the methods for querying category items for
// Album, Artist, Album artist, Composer, Genre, Decades, and Years.
//

import Foundation
import GRDB
import os

extension DatabaseManager {
    // MARK: - Helper Methods
    
    private func rowToFilterItem(_ row: Row, filterType: LibraryFilterType) -> LibraryFilterItem {
        let name = row["name"] as? String ?? ""
        let columnName = (filterType == .decades) ? "decade" : "name"
        let actualName = row[columnName] as? String ?? name
        
        let count: Int
        if let count64 = row["track_count"] as? Int64 {
            count = Int(count64)
        } else if let countInt = row["track_count"] as? Int {
            count = countInt
        } else {
            count = 0
        }
        
        // Albums carry their id so a merge can target the exact album (titles aren't unique).
        let albumId: Int64? = filterType == .albums ? row["id"] : nil

        return LibraryFilterItem(
            name: actualName,
            count: count,
            filterType: filterType,
            albumId: albumId
        )
    }
    
    // MARK: - Home - Entities
    
    /// Album artists and composers are rows in the same `artists` table, so images work unchanged.
    func getArtistEntities(role: String = TrackArtist.Role.artist) -> [ArtistEntity] {
        let isImageFetchEnabled = ArtistBioManager.shared.isArtistInfoFetchEnabled

        do {
            return try dbQueue.read { db in
                // Live count honoring the hide-duplicates setting, so the grid matches the detail view.
                let hideDuplicates = UserDefaults.standard.bool(forKey: "hideDuplicateTracks")
                let duplicateClause = hideDuplicates ? "AND tracks.is_duplicate = 0" : ""
                let sql = """
                    SELECT
                        artists.name,
                        artists.artwork_id,
                        artists.image_source,
                        COUNT(DISTINCT track_artists.track_id) as trackCount
                    FROM artists
                    JOIN track_artists ON track_artists.artist_id = artists.id AND track_artists.role = ?
                    JOIN tracks ON tracks.id = track_artists.track_id \(duplicateClause)
                    GROUP BY artists.id
                    HAVING trackCount > 0
                    ORDER BY artists.sort_name
                """

                struct ArtistInfo: FetchableRecord {
                    let name: String
                    let artworkId: Int64?
                    let imageSource: String?
                    let trackCount: Int

                    init(row: Row) throws {
                        name = row["name"]
                        artworkId = row["artwork_id"]
                        imageSource = row["image_source"]
                        trackCount = row["trackCount"] ?? 0
                    }
                }

                return try ArtistInfo.fetchAll(db, sql: sql, arguments: [role]).map { info in
                    // When fetch enabled: show fetched image or placeholder; when disabled: show album art
                    let artworkId = isImageFetchEnabled
                        ? (info.imageSource != nil ? info.artworkId : nil)
                        : info.artworkId

                    return ArtistEntity(
                        name: info.name,
                        trackCount: info.trackCount,
                        artworkReference: artworkId.map { ArtworkReference(id: $0, dbQueue: dbQueue) }
                    )
                }
            }
        } catch {
            Logger.error("Failed to get artist entities: \(error)")
            return []
        }
    }

    // MARK: - Release Types

    private func releaseTypes(in db: Database) throws -> [Int64: (type: ReleaseType, isManual: Bool)] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT
                albums.id,
                albums.title,
                albums.album_type,
                (SELECT json_extract(tracks.extended_metadata, '$.releaseType')
                 FROM tracks
                 WHERE tracks.album_id = albums.id
                   AND json_extract(tracks.extended_metadata, '$.releaseType') IS NOT NULL
                 LIMIT 1) AS release_tag
            FROM albums
            """)
        return Dictionary(uniqueKeysWithValues: rows.map { row in
            let id: Int64 = row["id"]
            let override: String? = row["album_type"]
            let type = ReleaseType.resolve(override: override, tag: row["release_tag"], title: row["title"])
            return (id, (type: type, isManual: override.flatMap { ReleaseType(rawValue: $0) } != nil))
        })
    }

    /// Cached, because working them out reads the metadata of the tracks on every album.
    func getReleaseTypes() -> [Int64: ReleaseType] {
        do {
            return try releaseTypeCache.types {
                try dbQueue.read { db in try releaseTypes(in: db).mapValues { $0.type } }
            }
        } catch {
            Logger.error("Failed to get release types: \(error)")
            return [:]
        }
    }

    /// Pass nil to go back to automatic detection.
    func setReleaseType(_ type: ReleaseType?, albumId: Int64) async throws {
        _ = try await dbQueue.write { db in
            try Album
                .filter(Album.Columns.id == albumId)
                .updateAll(db, Album.Columns.albumType.set(to: type?.rawValue))
        }
    }

    /// Get all album entities without N+1 queries
    func getAlbumEntities() -> [AlbumEntity] {
        do {
            return try dbQueue.read { db in
                // Prefer the album's primary artist from the album_artists junction
                // (which findOrCreateAlbum populates, including "Various Artists" for compilations)
                // before falling back to per-track tag aggregates.
                // Count live joined tracks (not albums.total_tracks, which drifts with duplicates),
                // honoring the hide-duplicates setting so the grid matches the detail view.
                let hideDuplicates = UserDefaults.standard.bool(forKey: "hideDuplicateTracks")
                let duplicateClause = hideDuplicates ? "AND tracks.is_duplicate = 0" : ""
                let sql = """
                    SELECT
                        albums.id,
                        albums.title,
                        COUNT(tracks.id) as trackCount,
                        albums.artwork_id,
                        albums.release_year,
                        COALESCE(SUM(tracks.duration), 0) as totalDuration,
                        COALESCE(
                            (SELECT artists.name
                             FROM album_artists
                             JOIN artists ON artists.id = album_artists.artist_id
                             WHERE album_artists.album_id = albums.id
                               AND album_artists.role = 'primary'
                             ORDER BY album_artists.position
                             LIMIT 1),
                            NULLIF(MAX(tracks.album_artist), ''),
                            MAX(tracks.artist)
                        ) as artistName,
                        albums.created_at
                    FROM albums
                    LEFT JOIN tracks ON albums.id = tracks.album_id \(duplicateClause)
                    GROUP BY albums.id
                    HAVING trackCount > 0
                    ORDER BY albums.sort_title
                """
                
                struct AlbumInfo: FetchableRecord {
                    let id: Int64?
                    let title: String
                    let totalTracks: Int
                    let artworkId: Int64?
                    let releaseYear: Int?
                    let totalDuration: Double
                    let artistName: String?
                    let createdAt: Date?
                    
                    init(row: Row) throws {
                        id = row["id"]
                        title = row["title"]
                        totalTracks = row["trackCount"] ?? 0
                        artworkId = row["artwork_id"]
                        releaseYear = row["release_year"]
                        totalDuration = row["totalDuration"] ?? 0
                        artistName = row["artistName"]
                        createdAt = row["created_at"]
                    }
                }
                
                let albumInfos = try AlbumInfo.fetchAll(db, sql: sql)
                let types = try releaseTypes(in: db)
                
                return albumInfos.map { info in
                    let release = info.id.flatMap { types[$0] }
                    return AlbumEntity(
                        name: info.title,
                        trackCount: info.totalTracks,
                        artworkReference: info.artworkId.map { ArtworkReference(id: $0, dbQueue: dbQueue) },
                        albumId: info.id,
                        year: info.releaseYear.map { String($0) } ?? "",
                        duration: info.totalDuration,
                        artistName: info.artistName,
                        dateAdded: info.createdAt,
                        releaseType: release?.type ?? .album,
                        isReleaseTypeManual: release?.isManual ?? false
                    )
                }
            }
        } catch {
            Logger.error("Failed to get album entities: \(error)")
            return []
        }
    }

    // MARK: - Library - Filter Items
    
    /// Get artist filter items with counts
    func getArtistFilterItems() -> [LibraryFilterItem] {
        do {
            return try dbQueue.read { db in
                let hideDuplicates = UserDefaults.standard.bool(forKey: "hideDuplicateTracks")
                let duplicateClause = hideDuplicates ? "AND t.is_duplicate = 0" : ""
                
                let sql = """
                    SELECT
                        a.name,
                        a.sort_name,
                        COUNT(DISTINCT ta.track_id) as track_count
                    FROM artists a
                    INNER JOIN track_artists ta ON a.id = ta.artist_id
                    INNER JOIN tracks t ON ta.track_id = t.id
                    WHERE ta.role = 'artist' \(duplicateClause)
                    GROUP BY a.id, a.name, a.sort_name
                    HAVING track_count > 0
                    
                    UNION ALL
                    
                    SELECT
                        'Unknown Artist' as name,
                        'Unknown Artist' as sort_name,
                        COUNT(*) as track_count
                    FROM tracks t
                    WHERE t.artist = 'Unknown Artist' \(duplicateClause)
                    HAVING COUNT(*) > 0
                    
                    ORDER BY sort_name COLLATE NOCASE
                    """
                
                let rows = try Row.fetchAll(db, sql: sql)
                return rows.map { row in rowToFilterItem(row, filterType: .artists) }
            }
        } catch {
            Logger.error("Failed to get artist filter items: \(error)")
            return []
        }
    }
    
    /// Get album filter items with counts
    func getAlbumFilterItems() -> [LibraryFilterItem] {
        do {
            return try dbQueue.read { db in
                let hideDuplicates = UserDefaults.standard.bool(forKey: "hideDuplicateTracks")
                
                let albumsQuery = if hideDuplicates {
                    """
                    SELECT
                        a.title as name,
                        a.sort_title,
                        COUNT(DISTINCT CASE WHEN t.is_duplicate = 0 THEN t.id END) as track_count,
                        a.id as id
                    FROM albums a
                    LEFT JOIN tracks t ON a.id = t.album_id
                    GROUP BY a.id, a.title, a.sort_title
                    HAVING track_count > 0
                    """
                } else {
                    """
                    SELECT
                        title as name,
                        sort_title,
                        total_tracks as track_count,
                        id
                    FROM albums
                    WHERE total_tracks > 0
                    """
                }

                let duplicateClause = hideDuplicates ? "AND t.is_duplicate = 0" : ""
                let unknownAlbumQuery = """
                    SELECT
                        'Unknown Album' as name,
                        'Unknown Album' as sort_title,
                        COUNT(*) as track_count,
                        NULL as id
                    FROM tracks t
                    WHERE t.album = 'Unknown Album' \(duplicateClause)
                    GROUP BY t.album
                """
                
                let sql = """
                    \(albumsQuery)
                    
                    UNION ALL
                    
                    \(unknownAlbumQuery)
                    
                    ORDER BY sort_title COLLATE NOCASE
                """
                
                let rows = try Row.fetchAll(db, sql: sql)
                return rows.map { row in rowToFilterItem(row, filterType: .albums) }
            }
        } catch {
            Logger.error("Failed to get album filter items: \(error)")
            return []
        }
    }

    /// Get album artist filter items with counts
    func getAlbumArtistFilterItems() -> [LibraryFilterItem] {
        do {
            return try dbQueue.read { db in
                let hideDuplicates = UserDefaults.standard.bool(forKey: "hideDuplicateTracks")
                let duplicateClause = hideDuplicates ? "AND t.is_duplicate = 0" : ""
                
                let sql = """
                    SELECT
                        a.name,
                        a.sort_name,
                        COUNT(DISTINCT ta.track_id) as track_count
                    FROM artists a
                    INNER JOIN track_artists ta ON a.id = ta.artist_id
                    INNER JOIN tracks t ON ta.track_id = t.id
                    WHERE ta.role = 'album_artist' \(duplicateClause)
                    GROUP BY a.id, a.name, a.sort_name
                    HAVING track_count > 0
                    
                    UNION ALL
                    
                    SELECT
                        'Unknown Album Artist' as name,
                        'Unknown Album Artist' as sort_name,
                        COUNT(*) as track_count
                    FROM tracks t
                    WHERE t.album_artist = 'Unknown Album Artist' \(duplicateClause)
                    HAVING COUNT(*) > 0
                    
                    ORDER BY sort_name COLLATE NOCASE
                    """
                
                let rows = try Row.fetchAll(db, sql: sql)
                return rows.map { row in rowToFilterItem(row, filterType: .albumArtists) }
            }
        } catch {
            Logger.error("Failed to get album artist filter items: \(error)")
            return []
        }
    }

    /// Get composer filter items with counts
    func getComposerFilterItems() -> [LibraryFilterItem] {
        do {
            return try dbQueue.read { db in
                let hideDuplicates = UserDefaults.standard.bool(forKey: "hideDuplicateTracks")
                let duplicateClause = hideDuplicates ? "AND t.is_duplicate = 0" : ""
                
                let sql = """
                    SELECT
                        a.name,
                        a.sort_name,
                        COUNT(DISTINCT ta.track_id) as track_count
                    FROM artists a
                    INNER JOIN track_artists ta ON a.id = ta.artist_id
                    INNER JOIN tracks t ON ta.track_id = t.id
                    WHERE ta.role = 'composer' \(duplicateClause)
                    GROUP BY a.id, a.name, a.sort_name
                    HAVING track_count > 0
                    
                    UNION ALL
                    
                    SELECT
                        'Unknown Composer' as name,
                        'Unknown Composer' as sort_name,
                        COUNT(*) as track_count
                    FROM tracks t
                    WHERE t.composer = 'Unknown Composer' \(duplicateClause)
                    HAVING COUNT(*) > 0
                    
                    ORDER BY sort_name COLLATE NOCASE
                    """
                
                let rows = try Row.fetchAll(db, sql: sql)
                return rows.map { row in rowToFilterItem(row, filterType: .composers) }
            }
        } catch {
            Logger.error("Failed to get composer filter items: \(error)")
            return []
        }
    }

    /// Get genre filter items with counts
    func getGenreFilterItems() -> [LibraryFilterItem] {
        do {
            return try dbQueue.read { db in
                let hideDuplicates = UserDefaults.standard.bool(forKey: "hideDuplicateTracks")
                let duplicateClause = hideDuplicates ? "AND is_duplicate = 0" : ""
                
                let sql = """
                    WITH RECURSIVE \(CategorySQL.genreValues)
                    SELECT
                        genre_values.name as name,
                        COUNT(*) as track_count
                    FROM genre_values
                    JOIN tracks ON tracks.id = genre_values.track_id
                    WHERE 1 \(duplicateClause)
                    GROUP BY genre_values.name
                    
                    UNION ALL
                    
                    SELECT
                        '\(CategorySQL.sentinel(.genres))' as name,
                        COUNT(*) as track_count
                    FROM tracks
                    WHERE (\(CategorySQL.unknownGenre())) \(duplicateClause)
                    HAVING COUNT(*) > 0
                    
                    ORDER BY name COLLATE NOCASE
                """
                
                let rows = try Row.fetchAll(db, sql: sql)
                return rows.map { row in rowToFilterItem(row, filterType: .genres) }
            }
        } catch {
            Logger.error("Failed to get genre filter items: \(error)")
            return []
        }
    }

    /// Get decade filter items with counts
    func getDecadeFilterItems() -> [LibraryFilterItem] {
        do {
            return try dbQueue.read { db in
                let hideDuplicates = UserDefaults.standard.bool(forKey: "hideDuplicateTracks")
                let duplicateClause = hideDuplicates ? "AND is_duplicate = 0" : ""
                
                let sql = """
                    SELECT
                        CASE
                            WHEN \(CategorySQL.unknownYear()) THEN '\(CategorySQL.sentinel(.decades))'
                            ELSE \(CategorySQL.decadeExpression())
                        END as decade,
                        COUNT(*) as track_count
                    FROM tracks
                    WHERE 1=1 \(duplicateClause)
                    GROUP BY decade
                    HAVING track_count > 0
                    ORDER BY
                        CASE WHEN decade = '\(CategorySQL.sentinel(.decades))' THEN '9999' ELSE decade END DESC
                """
                
                let rows = try Row.fetchAll(db, sql: sql)
                return rows.map { row in rowToFilterItem(row, filterType: .decades) }
            }
        } catch {
            Logger.error("Failed to get decade filter items: \(error)")
            return []
        }
    }

    /// Get year filter items with counts
    func getYearFilterItems() -> [LibraryFilterItem] {
        do {
            return try dbQueue.read { db in
                let hideDuplicates = UserDefaults.standard.bool(forKey: "hideDuplicateTracks")
                let duplicateClause = hideDuplicates ? "AND is_duplicate = 0" : ""
                
                let sql = """
                    SELECT
                        year as name,
                        COUNT(*) as track_count
                    FROM tracks
                    WHERE \(CategorySQL.knownYear()) \(duplicateClause)
                    GROUP BY year
                    
                    UNION ALL
                    
                    SELECT
                        '\(CategorySQL.sentinel(.years))' as name,
                        COUNT(*) as track_count
                    FROM tracks
                    WHERE (\(CategorySQL.unknownYear())) \(duplicateClause)
                    HAVING COUNT(*) > 0
                    
                    ORDER BY name DESC
                """
                
                let rows = try Row.fetchAll(db, sql: sql)
                return rows.map { row in rowToFilterItem(row, filterType: .years) }
            }
        } catch {
            Logger.error("Failed to get year filter items: \(error)")
            return []
        }
    }
}

// MARK: - Release Type Cache

/// Keeps the last release types until a commit changes something they were worked out from.
final class ReleaseTypeCache: TransactionObserver, @unchecked Sendable {
    private struct State {
        var types: [Int64: ReleaseType]?
        var generation = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Only touched by the observer callbacks, which all run on the writer's queue.
    private var hasPendingChange = false

    func types(load: () throws -> [Int64: ReleaseType]) rethrows -> [Int64: ReleaseType] {
        let (cached, generation) = state.withLock { ($0.types, $0.generation) }
        if let cached { return cached }

        let loaded = try load()
        // A commit that arrived during the load may have made the result stale.
        state.withLock { state in
            if state.generation == generation { state.types = loaded }
        }
        return loaded
    }

    func invalidate() {
        state.withLock { state in
            state.types = nil
            state.generation += 1
        }
    }

    // MARK: TransactionObserver

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
        switch eventKind {
        case .insert(let table), .delete(let table):
            return table == "albums" || table == "tracks"
        case .update(let table, let columns):
            if table == "albums" { return !columns.isDisjoint(with: ["title", "album_type"]) }
            return table == "tracks" && !columns.isDisjoint(with: ["album_id", "extended_metadata"])
        }
    }

    func databaseDidChange(with event: DatabaseEvent) {
        hasPendingChange = true
    }

    func databaseDidCommit(_ db: Database) {
        if hasPendingChange { invalidate() }
        hasPendingChange = false
    }

    func databaseDidRollback(_ db: Database) {
        hasPendingChange = false
    }
}
