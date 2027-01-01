//
// DatabaseManager class extension
//
// This extension contains all the methods for querying records from the database based on
// various criteria.
//

import Foundation
import GRDB

extension DatabaseManager {
    /// Points each track at its own artwork, falling back to shared album artwork.
    /// Reads no image bytes.
    func populateArtworkReferences(_ tracks: inout [Track], db: Database) throws {
        let albumArtwork = try artworkIds(
            table: "albums", column: "artwork_id", ids: tracks.compactMap(\.albumId), db: db
        )
        let trackArtwork = try artworkIds(
            table: "tracks", column: "track_artwork_id", ids: tracks.compactMap(\.trackId), db: db
        )

        for i in tracks.indices {
            let own = tracks[i].trackId.flatMap { trackArtwork[$0] }
            let shared = tracks[i].albumId.flatMap { albumArtwork[$0] }
            if let id = own ?? shared {
                tracks[i].artworkReference = ArtworkReference(id: id, dbQueue: dbQueue)
            }
        }
    }

    /// The artwork of the given tracks and of every track on the given albums.
    func artworkReferences(trackIds: Set<Int64>, albumIds: Set<Int64>) throws -> [Int64: ArtworkReference] {
        try dbQueue.read { db in
            var tracks = try Track
                .filter(trackIds.contains(Track.Columns.trackId) || albumIds.contains(Track.Columns.albumId))
                .fetchAll(db)
            try populateArtworkReferences(&tracks, db: db)
            return Dictionary(tracks.compactMap { track in
                guard let id = track.trackId, let reference = track.artworkReference else { return nil }
                return (id, reference)
            }) { first, _ in first }
        }
    }

    /// The reference to an already stored image, or nil if these bytes aren't stored.
    func artworkReference(for data: Data) -> ArtworkReference? {
        do {
            return try dbQueue.read { db in
                try ArtworkStore.reference(for: data, in: db, dbQueue: dbQueue)
            }
        } catch {
            Logger.error("Failed to look up artwork: \(error)")
            return nil
        }
    }

    func populateArtworkReferences(_ tracks: inout [Track]) {
        do {
            try dbQueue.read { db in
                try populateArtworkReferences(&tracks, db: db)
            }
        } catch {
            Logger.error("Failed to populate artwork references: \(error)")
        }
    }

    /// Loads the bytes too, for the few tracks that are about to be shown large or played.
    /// Tracks sharing a cover share one buffer.
    private func populateArtworkData(_ tracks: inout [Track], db: Database) throws {
        try populateArtworkReferences(&tracks, db: db)

        var loaded: [Int64: (data: Data, fingerprint: String)] = [:]
        for i in tracks.indices {
            guard let reference = tracks[i].artworkReference else { continue }
            if loaded[reference.id] == nil, let data = try ArtworkStore.data(id: reference.id, in: db) {
                loaded[reference.id] = (data, data.artworkFingerprint)
            }
            guard let artwork = loaded[reference.id] else { continue }
            tracks[i].setArtworkData(artwork.data, fingerprint: artwork.fingerprint)
            tracks[i].artworkReference = reference
        }
    }
    
    /// Populate album artwork, and the track's own artwork if it has one, for a single FullTrack
    func populateAlbumArtworkForFullTrack(_ track: inout FullTrack) {
        let albumId = track.albumId
        let trackArtworkId = track.trackArtworkId
        guard albumId != nil || trackArtworkId != nil else { return }

        do {
            let (trackArtwork, albumArtwork) = try dbQueue.read { db -> (Data?, Data?) in
                let trackArtwork = try trackArtworkId.flatMap { try ArtworkStore.data(id: $0, in: db) }
                let albumArtwork = try albumId
                    .flatMap { try ArtworkStore.albumArtworkId($0, in: db) }
                    .flatMap { try ArtworkStore.data(id: $0, in: db) }
                return (trackArtwork, albumArtwork)
            }
            if let trackArtwork { track.trackArtworkData = trackArtwork }
            if let albumArtwork { track.albumArtworkData = albumArtwork }
        } catch {
            Logger.error("Failed to populate album artwork for full track: \(error)")
        }
    }
    
    /// Get tracks by IDs (for loading saved discover tracks)
    func getTracks(byIds trackIds: [Int64]) -> [Track] {
        do {
            return try dbQueue.read { db in
                try Track
                    .filter(trackIds.contains(Track.Columns.trackId))
                    .fetchAll(db)
            }
        } catch {
            Logger.error("Failed to get tracks by IDs: \(error)")
            return []
        }
    }

    /// Resolves durable playback references in one database read. IDs win; paths recover
    /// sessions after a database rebuild gives an existing file a new row ID.
    func resolveTrackReferences(
        _ references: [PlaybackSession.TrackReference]
    ) throws -> [PlaybackSession.TrackReference: Track] {
        let ids = Set(references.compactMap(\.databaseID))
        let paths = Set(references.map(\.path))
        return try dbQueue.read { db in
                var byID: [Int64: Track] = [:]
                for chunk in Array(ids).chunked(into: 500) {
                    let tracks = try Track.filter(chunk.contains(Track.Columns.trackId)).fetchAll(db)
                    byID = Dictionary(uniqueKeysWithValues: tracks.compactMap { track in
                        track.trackId.map { ($0, track) }
                    }).merging(byID) { current, _ in current }
                }

                var byPath: [String: Track] = [:]
                for chunk in Array(paths).chunked(into: 500) {
                    let tracks = try Track.filter(chunk.contains(Track.Columns.path)).fetchAll(db)
                    for track in tracks { byPath[track.url.path] = track }
                }

                var resolved: [PlaybackSession.TrackReference: Track] = [:]
                for reference in references {
                    if let id = reference.databaseID, let track = byID[id] {
                        // Track IDs survive path relocation; explicit database resets clear
                        // the saved session before SQLite IDs can be assigned again.
                        resolved[reference] = track
                    } else if let track = byPath[reference.path] {
                        resolved[reference] = track
                    }
                }
                return resolved
        }
    }

    /// Get tracks by IDs with their album artwork populated, in a single read. Tracks are
    /// returned in the same order as `trackIds` (a plain `IN` fetch returns DB order), so
    /// callers building a playlist preserve the intended track order.
    func getTracksWithArtwork(byIds trackIds: [Int64]) -> [Track] {
        fetchTracks(byIds: trackIds, loadingArtwork: true)
    }

    /// Like `getTracksWithArtwork`, for tracks that only need to know which cover is theirs.
    func getTracksWithArtworkReferences(byIds trackIds: [Int64]) -> [Track] {
        fetchTracks(byIds: trackIds, loadingArtwork: false)
    }

    private func fetchTracks(byIds trackIds: [Int64], loadingArtwork: Bool) -> [Track] {
        do {
            return try dbQueue.read { db in
                var tracks = try Track
                    .filter(trackIds.contains(Track.Columns.trackId))
                    .fetchAll(db)
                if loadingArtwork {
                    try self.populateArtworkData(&tracks, db: db)
                } else {
                    try self.populateArtworkReferences(&tracks, db: db)
                }

                let positionByID = Dictionary(uniqueKeysWithValues: trackIds.enumerated().map { ($1, $0) })
                tracks.sort { (positionByID[$0.trackId ?? -1] ?? .max) < (positionByID[$1.trackId ?? -1] ?? .max) }
                return tracks
            }
        } catch {
            Logger.error("Failed to get tracks with artwork by IDs: \(error)")
            return []
        }
    }
    
    /// Get total track count without loading tracks
    func getTotalTrackCount() -> Int {
        do {
            return try dbQueue.read { db in
                try applyDuplicateFilter(Track.all()).fetchCount(db)
            }
        } catch {
            Logger.error("Failed to get total track count: \(error)")
            return 0
        }
    }
    
    /// Get total duration of all tracks in the library
    func getTotalDuration() -> Double {
        do {
            return try dbQueue.read { db in
                let result = try applyDuplicateFilter(Track.all())
                    .select(sum(Track.Columns.duration), as: Double.self)
                    .fetchOne(db)
                
                return result ?? 0.0
            }
        } catch {
            Logger.error("Failed to get total duration: \(error)")
            return 0.0
        }
    }

    /// Get distinct values for a filter type using normalized tables
    func getDistinctValues(for filterType: LibraryFilterType) -> [String] {
        do {
            return try dbQueue.read { db in
                switch filterType {
                case .artists, .albumArtists, .composers:
                    // Get from normalized artists table
                    let artists = try Artist
                        .select(Artist.Columns.name, as: String.self)
                        .order(Artist.Columns.sortName)
                        .fetchAll(db)

                    // Add "Unknown" placeholder if there are tracks without artists
                    var results = artists
                    if try applyDuplicateFilter(Track.all()).filter(Track.Columns.artist == filterType.unknownPlaceholder).fetchCount(db) > 0 {
                        results.append(filterType.unknownPlaceholder)
                    }
                    return results

                case .albums, .singlesAndEPs:
                    // Get from normalized albums table
                    let albums = try Album
                        .select(Album.Columns.title, as: String.self)
                        .order(Album.Columns.sortTitle)
                        .fetchAll(db)

                    // Add "Unknown Album" if needed
                    var results = albums
                    if try applyDuplicateFilter(Track.all()).filter(Track.Columns.album == "Unknown Album").fetchCount(db) > 0 {
                        results.append("Unknown Album")
                    }
                    return results

                case .genres:
                    let genres = try String.fetchAll(db, sql: """
                        WITH RECURSIVE \(CategorySQL.genreValues)
                        SELECT DISTINCT name FROM genre_values ORDER BY name
                        """)

                    // Add "Unknown Genre" if needed
                    var results = genres
                    if try applyDuplicateFilter(Track.all()).filter(Track.Columns.genre == "Unknown Genre").fetchCount(db) > 0 {
                        results.append("Unknown Genre")
                    }
                    return results
                    
                case .decades:
                    // Get all years and convert to decades
                    let years = try applyDuplicateFilter(Track.all())
                        .select(Track.Columns.year, as: String.self)
                        .filter(Track.Columns.year != "")
                        .filter(Track.Columns.year != "Unknown Year")
                        .distinct()
                        .fetchAll(db)
                    
                    // Convert years to decades
                    var decadesSet = Set<String>()
                    for year in years {
                        if let yearInt = Int(year.prefix(4)) {
                            let decade = (yearInt / 10) * 10
                            decadesSet.insert("\(decade)s")
                        }
                    }
                    
                    // Sort decades in descending order
                    return decadesSet.sorted { decade1, decade2 in
                        let d1 = Int(decade1.dropLast()) ?? 0
                        let d2 = Int(decade2.dropLast()) ?? 0
                        return d1 > d2
                    }

                case .years:
                    // Years don't have a normalized table, use tracks directly
                    return try applyDuplicateFilter(Track.all())
                        .select(Track.Columns.year, as: String.self)
                        .filter(Track.Columns.year != "")
                        .distinct()
                        .order(Track.Columns.year.desc)
                        .fetchAll(db)
                }
            }
        } catch {
            Logger.error("Failed to get distinct values for \(filterType): \(error)")
            return []
        }
    }

    /// Get tracks by filter type and value using normalized tables
    func getTracksByFilterType(_ filterType: LibraryFilterType, value: String, albumId: Int64? = nil) -> [Track] {
        do {
            return try dbQueue.read { db in
                var tracks: [Track] = []
                
                switch filterType {
                case .artists, .albumArtists, .composers:
                    if value == filterType.unknownPlaceholder {
                        switch filterType {
                        case .artists:
                            tracks = try Track.lightweightRequest()
                                .filter(Track.Columns.artist == value)
                                .fetchAll(db)
                        case .albumArtists:
                            tracks = try Track.lightweightRequest()
                                .filter(Track.Columns.albumArtist == value)
                                .fetchAll(db)
                        case .composers:
                            tracks = try Track.lightweightRequest()
                                .filter(Track.Columns.composer == value)
                                .fetchAll(db)
                        default:
                            return []
                        }
                    } else {
                        let normalizedSearchName = ArtistParser.normalizeArtistName(value)
                        
                        guard let artist = try Artist
                            .filter((Artist.Columns.name == value) || (Artist.Columns.normalizedName == normalizedSearchName))
                            .fetchOne(db),
                            let artistId = artist.id else {
                            return []
                        }
                        
                        let trackIds = try TrackArtist
                            .filter(TrackArtist.Columns.artistId == artistId)
                            .select(TrackArtist.Columns.trackId, as: Int64.self)
                            .fetchAll(db)
                        
                        tracks = try Track.lightweightRequest()
                            .filter(trackIds.contains(Track.Columns.trackId))
                            .fetchAll(db)
                    }
                        
                case .albums, .singlesAndEPs:
                    // Prefer the exact album id (titles aren't unique); fall back to title.
                    if let albumId {
                        tracks = try Track.lightweightRequest()
                            .filter(Track.Columns.albumId == albumId)
                            .fetchAll(db)
                    } else {
                        tracks = try Track.lightweightRequest()
                            .filter(Track.Columns.album == value)
                            .fetchAll(db)
                    }
                        
                case .genres:
                    if value == filterType.unknownPlaceholder {
                        // Mirror getGenreFilterItems: the Unknown bucket also covers
                        // NULL/empty genres, which `== value` alone would miss.
                        tracks = try Track.lightweightRequest()
                            .filter(Track.Columns.genre == nil || Track.Columns.genre == "" || Track.Columns.genre == value)
                            .fetchAll(db)
                    } else {
                        // The whole-tag match keeps pins made before tags were split working.
                        tracks = try Track.lightweightRequest()
                            .filter(sql: """
                                genre = ? OR id IN (
                                    WITH RECURSIVE \(CategorySQL.genreValues)
                                    SELECT track_id FROM genre_values WHERE name = ?
                                )
                                """, arguments: [value, value])
                            .fetchAll(db)
                    }
                        
                case .years:
                    if value == filterType.unknownPlaceholder {
                        // Mirror getYearFilterItems: the Unknown bucket also covers
                        // NULL/empty years.
                        tracks = try Track.lightweightRequest()
                            .filter(Track.Columns.year == nil || Track.Columns.year == "" || Track.Columns.year == value)
                            .fetchAll(db)
                    } else {
                        tracks = try Track.lightweightRequest()
                            .filter(Track.Columns.year == value)
                            .fetchAll(db)
                    }
                        
                case .decades:
                    if value == filterType.unknownPlaceholder {
                        // Mirror getDecadeFilterItems' Unknown Decade bucket: tracks with
                        // null/empty/unknown year, which the numeric range can't match.
                        let unknownYear = LibraryFilterType.years.unknownPlaceholder
                        tracks = try Track.lightweightRequest()
                            .filter(Track.Columns.year == nil || Track.Columns.year == "" || Track.Columns.year == unknownYear)
                            .fetchAll(db)
                    } else {
                        let decade = value.replacingOccurrences(of: "s", with: "")
                        if let decadeInt = Int(decade) {
                            let startYear = String(decadeInt)
                            let endYear = String(decadeInt + 9)
                            tracks = try Track.lightweightRequest()
                                .filter(Track.Columns.year >= startYear && Track.Columns.year <= endYear)
                                .fetchAll(db)
                        }
                    }
                }
                
                // Order results
                tracks = tracks.sorted { $0.title < $1.title }
                
                // Populate album artwork
                try populateArtworkReferences(&tracks, db: db)
                
                return tracks
            }
        } catch {
            Logger.error("Failed to get tracks by filter type: \(error)")
            return []
        }
    }

    /// Get tracks where the filter value is contained (for multi-artist parsing)
    func getTracksByFilterTypeContaining(_ filterType: LibraryFilterType, value: String) -> [Track] {
        // Only multi-artist categories link tracks through a role. Delegate the rest before
        // opening a read: getTracksByFilterType reads the queue itself, and GRDB reads are
        // not reentrant.
        guard let role = filterType.artistRole else {
            return getTracksByFilterType(filterType, value: value)
        }

        do {
            return try dbQueue.read { db in
                // Find the artist (handles normalized name matching)
                let normalizedSearchName = ArtistParser.normalizeArtistName(value)

                guard let artist = try Artist
                    .filter((Artist.Columns.name == value) || (Artist.Columns.normalizedName == normalizedSearchName))
                    .fetchOne(db),
                    let artistId = artist.id else {
                    return []
                }

                let trackIds = try TrackArtist
                    .filter(TrackArtist.Columns.artistId == artistId)
                    .filter(TrackArtist.Columns.role == role)
                    .select(TrackArtist.Columns.trackId, as: Int64.self)
                    .fetchAll(db)

                return try applyDuplicateFilter(Track.all())
                    .filter(trackIds.contains(Track.Columns.trackId))
                    .fetchAll(db)
            }
        } catch {
            Logger.error("Failed to get tracks by filter type containing: \(error)")
            return []
        }
    }

    // MARK: - Entity Queries (for Home tab)

    /// Get tracks for an artist entity
    func getTracksForArtistEntity(_ artistName: String) -> [Track] {
        do {
            var tracks = try dbQueue.read { db in
                let normalizedName = ArtistParser.normalizeArtistName(artistName)
                
                guard let artistId = try Artist
                    .filter((Artist.Columns.name == artistName) || (Artist.Columns.normalizedName == normalizedName))
                    .fetchOne(db)?.id else {
                    return [Track]()
                }
                
                let trackIds = try TrackArtist
                    .filter(TrackArtist.Columns.artistId == artistId)
                    .filter(TrackArtist.Columns.role == TrackArtist.Role.artist)
                    .select(TrackArtist.Columns.trackId, as: Int64.self)
                    .fetchAll(db)
                
                var query = Track.all()
                    .filter(trackIds.contains(Track.Columns.trackId))
                
                query = applyDuplicateFilter(query)
                
                return try query
                    .order(Track.Columns.album, Track.Columns.discNumber ?? 1, Track.Columns.trackNumber ?? 0)
                    .fetchAll(db)
            }
            
            populateArtworkReferences(&tracks)
            return tracks
        } catch {
            Logger.error("Failed to get tracks for artist entity: \(error)")
            return []
        }
    }

    /// Get tracks for an album entity
    func getTracksForAlbumEntity(_ albumEntity: AlbumEntity) -> [Track] {
        do {
            var tracks = try dbQueue.read { db in
                if let albumId = albumEntity.albumId {
                    var query = Track.all()
                        .filter(Track.Columns.albumId == albumId)
                    
                    query = applyDuplicateFilter(query)
                    
                    return try query
                        .order(Track.Columns.discNumber ?? 1, Track.Columns.trackNumber ?? 0)
                        .fetchAll(db)
                } else {
                    var query = Track.all()
                        .filter(Track.Columns.album == albumEntity.name)
                    
                    if let artistName = albumEntity.artistName {
                        query = query.filter(Track.Columns.albumArtist == artistName)
                    }
                    
                    query = applyDuplicateFilter(query)
                    
                    return try query
                        .order(Track.Columns.discNumber ?? 1, Track.Columns.trackNumber ?? 0)
                        .fetchAll(db)
                }
            }
            
            populateArtworkReferences(&tracks)
            return tracks
        } catch {
            Logger.error("Failed to get tracks for album entity: \(error)")
            return []
        }
    }

    // MARK: - Artist Name Lookup

    /// Artist names for `ArtistParser`'s runtime lookup: role to normalized name to canonical name.
    ///
    /// Built from `track_artists` rather than every `artists` row, since only those are reachable
    /// by the "Go to" queries - an unparsed album-artist tag can leave a combined row that only
    /// `album_artists` uses. Merge aliases fold in against their canonical artist.
    ///
    /// nil means the read failed, which callers must not treat as a library with no artists:
    /// installing an empty lookup silently re-enables blind separator splitting.
    func getArtistNamesByRole() -> [String: [String: String]]? {
        do {
            return try dbQueue.read { db in try self.artistNamesByRole(in: db) }
        } catch {
            Logger.error("Failed to get artist names by role: \(error)")
            return nil
        }
    }

    func artistNamesByRole(in db: Database) throws -> [String: [String: String]] {
        // DISTINCT because the join is per track-artist link; without it a large library returns
        // a row per track. The two halves can't collide: a merged-away name is deleted from
        // `artists` as its alias is written, and `artists.normalized_name` is unique.
        let sql = """
            SELECT DISTINCT ta.role AS role, a.normalized_name AS lookup, a.name AS canonical
            FROM artists a
            JOIN track_artists ta ON ta.artist_id = a.id
            UNION ALL
            SELECT DISTINCT ta.role, al.normalized_alias, a.name
            FROM artist_aliases al
            JOIN artists a ON a.id = al.canonical_artist_id
            JOIN track_artists ta ON ta.artist_id = a.id
            """

        var namesByRole: [String: [String: String]] = [:]

        for row in try Row.fetchAll(db, sql: sql) {
            let role: String = row["role"]
            let lookup: String = row["lookup"]
            namesByRole[role, default: [:]][lookup] = row["canonical"]
        }

        return namesByRole
    }

    // MARK: - Quick Count Methods

    func getArtistCount() -> Int {
        do {
            return try dbQueue.read { db in
                try Artist
                    .filter(Artist.Columns.totalTracks > 0)
                    .fetchCount(db)
            }
        } catch {
            Logger.error("Failed to get artist count: \(error)")
            return 0
        }
    }

    func getAlbumCount() -> Int {
        do {
            return try dbQueue.read { db in
                try Album
                    .filter(Album.Columns.totalTracks > 0)
                    .fetchCount(db)
            }
        } catch {
            Logger.error("Failed to get album count: \(error)")
            return 0
        }
    }

    /// Count of tracks grouped by file format (extension). Honors the
    /// duplicate-hiding preference via `applyDuplicateFilter`.
    func getTrackCountsByFormat() -> [String: Int] {
        do {
            return try dbQueue.read { db in
                let rows = try applyDuplicateFilter(Track.all())
                    .select(
                        Track.Columns.format.lowercased.forKey("fmt"),
                        count(Track.Columns.format).forKey("cnt")
                    )
                    .group(Track.Columns.format.lowercased)
                    .asRequest(of: Row.self)
                    .fetchAll(db)

                var counts: [String: Int] = [:]
                for row in rows {
                    let rawFmt: String = row["fmt"] ?? ""
                    let cnt: Int = row["cnt"] ?? 0
                    let key = rawFmt.isEmpty ? "(none)" : rawFmt.lowercased()
                    counts[key, default: 0] += cnt
                }
                return counts
            }
        } catch {
            Logger.error("Failed to get track counts by format: \(error)")
            return [:]
        }
    }

    /// Sum of `file_size` across all tracks, in bytes. Honors the
    /// duplicate-hiding preference.
    func getTotalFileSize() -> Int64 {
        do {
            return try dbQueue.read { db in
                let result = try applyDuplicateFilter(Track.all())
                    .select(sum(Column("file_size")), as: Int64.self)
                    .fetchOne(db)
                return result ?? 0
            }
        } catch {
            Logger.error("Failed to get total file size: \(error)")
            return 0
        }
    }

    // MARK: - Library Filter Items

    func getAllTracks() -> [Track] {
        do {
            var tracks = try dbQueue.read { db in
                try Track.lightweightRequest()
                    .order(Track.Columns.title)
                    .fetchAll(db)
            }

            populateArtworkReferences(&tracks)
            
            return tracks
        } catch {
            Logger.error("Failed to fetch all tracks: \(error)")
            return []
        }
    }

    func getTracksForFolder(_ folderId: Int64) -> [Track] {
        do {
            var tracks = try dbQueue.read { db in
                try Track.lightweightRequest()
                    .filter(Track.Columns.folderId == folderId)
                    .order(Track.Columns.title)
                    .fetchAll(db)
            }
            
            populateArtworkReferences(&tracks)
            
            return tracks
        } catch {
            Logger.error("Failed to fetch tracks for folder: \(error)")
            return []
        }
    }
    
    /// LIKE pattern for descendants of `folderPath`, escaping wildcards so paths match literally. Use with `ESCAPE '\'`.
    private func descendantLikePattern(for folderPath: String) -> String {
        let escaped = folderPath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return "\(escaped)/%"
    }

    /// Get tracks located directly in a folder path (immediate children only, no sub-folders).
    /// Mirrors `FolderNode.getImmediateTracks` so pinned-folder track lists match the Folders tab.
    func getImmediateTracksForFolderPath(_ folderPath: String) -> [Track] {
        do {
            // The LIKE is a coarse descendant pre-filter; the parent-path match is exact.
            var tracks = try dbQueue.read { db in
                try Track.lightweightRequest()
                    .filter(sql: "path LIKE ? ESCAPE '\\'", arguments: [descendantLikePattern(for: folderPath)])
                    .order(Track.Columns.title)
                    .fetchAll(db)
            }

            tracks = tracks.filter { $0.containingDirectory.path == folderPath }

            populateArtworkReferences(&tracks)

            return tracks
        } catch {
            Logger.error("Failed to fetch immediate tracks for folder path: \(error)")
            return []
        }
    }

    /// Count tracks directly in a folder path (immediate children only), selecting paths only
    /// and respecting the duplicate-hiding preference so the count matches the list and Folders tab.
    func getImmediateTrackCountForFolderPath(_ folderPath: String) -> Int {
        do {
            let paths = try dbQueue.read { db in
                try applyDuplicateFilter(Track.all())
                    .filter(sql: "path LIKE ? ESCAPE '\\'", arguments: [descendantLikePattern(for: folderPath)])
                    .select(Track.Columns.path)
                    .asRequest(of: String.self)
                    .fetchAll(db)
            }
            return paths.filter { URL(fileURLWithPath: $0).deletingLastPathComponent().path == folderPath }.count
        } catch {
            Logger.error("Failed to count immediate tracks for folder path: \(error)")
            return 0
        }
    }

    /// Get artist ID by name
    func getArtistId(for artistName: String) -> Int64? {
        do {
            return try dbQueue.read { db in
                let normalizedName = ArtistParser.normalizeArtistName(artistName)
                return try Artist
                    .filter((Artist.Columns.name == artistName) || (Artist.Columns.normalizedName == normalizedName))
                    .fetchOne(db)?
                    .id
            }
        } catch {
            Logger.error("Failed to get artist ID: \(error)")
            return nil
        }
    }
    
    /// Get artist artwork and bio data by name (for album artists/composers).
    /// When artist info fetching is enabled, only returns artwork that was fetched from online
    /// (has imageSource set), not album art carried over from track processing.
    func getArtistArtworkAndBio(for artistName: String) -> (artworkData: Data?, bio: String?) {
        let isImageFetchEnabled = ArtistBioManager.shared.isArtistInfoFetchEnabled
        do {
            return try dbQueue.read { db in
                let normalizedName = ArtistParser.normalizeArtistName(artistName)
                guard let artist = try Artist
                    .filter((Artist.Columns.name == artistName) || (Artist.Columns.normalizedName == normalizedName))
                    .fetchOne(db) else {
                    return (nil, nil)
                }
                let storedData = try artist.artworkId.flatMap { try ArtworkStore.data(id: $0, in: db) }
                let artworkData = isImageFetchEnabled
                    ? (artist.imageSource != nil ? storedData : nil)
                    : storedData
                return (artworkData, artist.bio)
            }
        } catch {
            Logger.error("Failed to get artist data: \(error)")
            return (nil, nil)
        }
    }

    /// Get album by title
    func getAlbumByTitle(_ title: String) -> Album? {
        do {
            return try dbQueue.read { db in
                try Album
                    .filter(Album.Columns.title == title)
                    .fetchOne(db)
            }
        } catch {
            Logger.error("Failed to get album by title: \(error)")
            return nil
        }
    }
    
    // MARK: - Helper Methods
    
    /// Get the current play count for a track from the database
    func getTrackPlayCount(trackId: Int64) async throws -> Int? {
        try await dbQueue.read { db in
            try Track
                .filter(Track.Columns.trackId == trackId)
                .select(Track.Columns.playCount, as: Int.self)
                .fetchOne(db)
        }
    }
    
    func trackExists(withId trackId: Int64) -> Bool {
        do {
            return try dbQueue.read { db in
                try Track.filter(Track.Columns.trackId == trackId).fetchCount(db) > 0
            }
        } catch {
            Logger.error("Failed to check track existence: \(error)")
            return false
        }
    }

    /// Find a track by its file path
    func findTrackByPath(_ path: String) async -> Track? {
        do {
            return try await dbQueue.read { db in
                if let track = try Track
                    .filter(Track.Columns.path == path)
                    .fetchOne(db) {
                    return track
                }
                return try Track
                    .filter(Track.Columns.path.collating(.nocase) == path)
                    .fetchOne(db)
            }
        } catch {
            Logger.error("Failed to query track by path: \(error)")
            return nil
        }
    }

    /// Find a track by its file name
    func findTracksByFilenames(_ filenames: [String]) async -> [String: Track] {
        do {
            return try await dbQueue.read { db in
                let lowercasedFilenames = filenames.map { $0.lowercased() }
                let tracks = try Track
                    .filter(lowercasedFilenames.contains(Track.Columns.filename.lowercased))
                    .fetchAll(db)
                var result: [String: Track] = [:]
                var ambiguous: Set<String> = []
                for track in tracks {
                    let key = track.url.lastPathComponent.lowercased()
                    if result[key] == nil {
                        result[key] = track
                    } else {
                        ambiguous.insert(key)
                    }
                }
                for key in ambiguous {
                    result.removeValue(forKey: key)
                }
                return result
            }
        } catch {
            Logger.error("Failed to query tracks by filenames: \(error)")
            return [:]
        }
    }

    func getTrackCountsByFolderPath() -> [String: Int] {
        do {
            return try dbQueue.read { db in
                let paths = try applyDuplicateFilter(Track.all())
                    .select(Track.Columns.path)
                    .asRequest(of: String.self)
                    .fetchAll(db)

                var counts: [String: Int] = [:]
                for path in paths {
                    let parentPath = URL(fileURLWithPath: path).deletingLastPathComponent().path
                    counts[parentPath, default: 0] += 1
                }
                return counts
            }
        } catch {
            Logger.error("Failed to get track counts by folder path: \(error)")
            return [:]
        }
    }

    /// Apply duplicate filtering to a Track query if the user preference is enabled
    func applyDuplicateFilter(_ query: QueryInterfaceRequest<Track>) -> QueryInterfaceRequest<Track> {
        let hideDuplicates = UserDefaults.standard.bool(forKey: "hideDuplicateTracks")
        
        if hideDuplicates {
            return query.filter(Track.Columns.isDuplicate == false)
        }
        
        return query
    }
    
    // MARK: - Private Helpers

    private func artworkIds(table: String, column: String, ids: [Int64], db: Database) throws -> [Int64: Int64] {
        var result: [Int64: Int64] = [:]
        for chunk in ids.removingDuplicates().chunked(into: 500) {
            let sql = """
                SELECT id, \(column) AS artwork_id
                FROM \(table)
                WHERE \(column) IS NOT NULL AND id IN (\(databaseQuestionMarks(count: chunk.count)))
                """
            for row in try Row.fetchAll(db, sql: sql, arguments: StatementArguments(chunk)) {
                if let id: Int64 = row["id"], let artworkId: Int64 = row["artwork_id"] {
                    result[id] = artworkId
                }
            }
        }
        return result
    }
}
