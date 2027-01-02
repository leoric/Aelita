//
// DatabaseManager class extension
//
// This extension contains methods for track processing as found from folders added.
//

import Foundation
import GRDB

/// Lazily loads and caches artwork from file paths for deferred artwork loading on slow filesystems
actor LazyArtworkLoader {
    private let artworkPaths: [URL: URL]
    private var cache: [URL: Data] = [:]

    init(artworkPaths: [URL: URL]) {
        self.artworkPaths = artworkPaths
    }

    func getArtwork(for directory: URL) -> (data: Data?, didInspect: Bool) {
        // Return cached result
        if let cached = cache[directory] {
            return (cached, true)
        }

        // Load from file path if available
        guard let fileURL = artworkPaths[directory] else { return (nil, true) }
        guard let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
            return (nil, false)
        }

        if size > AlbumArtFormat.maxArtworkSize {
            Logger.warning("Skipping oversized artwork: \(fileURL.lastPathComponent) (\(size) bytes)")
            return (nil, true)
        }

        guard let data = try? Data(contentsOf: fileURL) else {
            return (nil, false)
        }

        let compressed = ImageUtils.compressImage(from: data, source: fileURL.path) ?? data
        cache[directory] = compressed
        return (compressed, true)
    }
}

extension DatabaseManager {
    func processBatch(
        _ batch: [(url: URL, folderId: Int64)],
        artworkMap: [URL: Data] = [:],
        artworkPaths: [URL: URL] = [:],
        hardRefresh: Bool = false,
        existingTracksByPath: [String: Track] = [:],
        storedModDates: [String: Date]? = nil,
        scanState: ScanState? = nil,
        folderName: String? = nil,
        totalFilesInFolder: Int? = nil,
        globalScanState: GlobalScanState? = nil
    ) async throws {
        let chunkSize = 100  // DB-write batch + progress cadence
        let maxConcurrent = max(4, ProcessInfo.processInfo.activeProcessorCount)

        Logger.info("Processing batch of \(batch.count) files in chunks of \(chunkSize), up to \(maxConcurrent) concurrent")

        let chunks = batch.sorted { $0.url.path < $1.url.path }.chunked(into: chunkSize)
        let lookupCache = ScanLookupCache()

        for chunk in chunks {
            let artworkCache = ArtworkCompressionCache()
            let lazyArtwork = artworkPaths.isEmpty ? nil : LazyArtworkLoader(artworkPaths: artworkPaths)

            let results = try await withThrowingTaskGroup(of: (URL, TrackProcessResult).self) { group in
                var chunkResults: [(URL, TrackProcessResult)] = []
                chunkResults.reserveCapacity(chunk.count)

                var iterator = chunk.makeIterator()

                func addTask(for item: (url: URL, folderId: Int64)) {
                    group.addTask { [weak self] in
                        guard let self = self else { return (item.url, .skipped) }
                        return await self.processFile(
                            item.url,
                            folderId: item.folderId,
                            artworkMap: artworkMap,
                            lazyArtwork: lazyArtwork,
                            hardRefresh: hardRefresh,
                            existingTracksByPath: existingTracksByPath,
                            storedModDates: storedModDates,
                            artworkCache: artworkCache
                        )
                    }
                }

                // Keep at most `maxConcurrent` parses in flight: prime, then refill
                // on each completion.
                for _ in 0..<maxConcurrent {
                    guard let item = iterator.next() else { break }
                    addTask(for: item)
                }
                while let result = try await group.next() {
                    chunkResults.append(result)
                    if let item = iterator.next() {
                        addTask(for: item)
                    }
                }
                return chunkResults
            }

            var processResults = (
                new: [(FullTrack, TrackMetadata)](),
                update: [(FullTrack, TrackMetadata)](),
                skipped: 0
            )

            for (_, trackResult) in results.sorted(by: { $0.0.path < $1.0.path }) {
                switch trackResult {
                case let .new(track, metadata):
                    processResults.new.append((track, metadata))
                case let .update(track, metadata):
                    processResults.update.append((track, metadata))
                case .skipped:
                    processResults.skipped += 1
                }
            }

            try await dbQueue.write { [processResults] db in
                for (track, metadata) in processResults.new {
                    do {
                        try self.processNewTrack(track, metadata: metadata, in: db, cache: lookupCache)
                    } catch {
                        Logger.error("Failed to add new track \(track.title): \(error)")
                    }
                }

                for (track, metadata) in processResults.update {
                    do {
                        try self.processUpdatedTrack(track, metadata: metadata, in: db, cache: lookupCache)
                    } catch {
                        Logger.error("Failed to update track \(track.title): \(error)")
                    }
                }
            }

            await fileSync.reconcile(urls: processResults.new.map { $0.0.url } + processResults.update.map { $0.0.url })

            // Update progress after each chunk
            let chunkProcessed = processResults.new.count + processResults.update.count + processResults.skipped
            let newTracksCount = processResults.new.count

            if let scanState = scanState, let folderName = folderName {
                await scanState.incrementProcessed(by: chunkProcessed)

                if let globalState = globalScanState {
                    await globalState.incrementProcessed(by: chunkProcessed)
                    await globalState.incrementTracksAdded(by: newTracksCount)
                    let progress = await globalState.getProgress()

                    if progress.total > 0 {
                        updateScanStatus("Processing: \(progress.processed)/\(progress.total) files")
                    } else {
                        updateScanStatus("Processing: \(progress.processed) files")
                    }

                    await MainActor.run {
                        // Update NotificationManager with progress
                        let detail = self.scanProgressDetail(progress)
                        NotificationManager.shared.updateActivityProgress(
                            current: progress.processed,
                            total: progress.total > 0 ? progress.total : progress.processed,
                            detail: detail
                        )

                        // Check threshold during initial scan
                        if progress.isInitial {
                            NotificationCenter.default.post(name: .checkInitialScanThreshold, object: nil)
                        }
                    }
                } else if let totalFiles = totalFilesInFolder {
                    // Single folder progress
                    let currentProcessed = await scanState.getProcessedCount()

                    await MainActor.run {
                        self.scanStatusMessage = "Processing: \(currentProcessed)/\(totalFiles) files in \(folderName)"
                    }
                }
            }
        }

        Logger.info("Batch processing complete")
    }

    // MARK: - Track Processing

    /// Process a single file
    private func processFile(
        _ fileURL: URL,
        folderId: Int64,
        artworkMap: [URL: Data],
        lazyArtwork: LazyArtworkLoader? = nil,
        hardRefresh: Bool = false,
        existingTracksByPath: [String: Track] = [:],
        storedModDates: [String: Date]? = nil,
        artworkCache: ArtworkCompressionCache? = nil
    ) async -> (URL, TrackProcessResult) {
        // Artwork for this file's directory (eager from artworkMap, or lazy from deferred paths).
        // Only fetched where metadata is actually extracted: loading a cover reads, decodes and
        // recompresses the image, which is wasted work for files that turn out to be unchanged.
        let directory = fileURL.deletingLastPathComponent()
        func loadExternalArtwork() async -> (data: Data?, didInspect: Bool) {
            if let data = artworkMap[directory] { return (data, true) }
            if let lazyArtwork {
                let result = await lazyArtwork.getArtwork(for: directory)
                return (result.data, result.didInspect)
            }
            return (nil, true)
        }

        do {
            // Check if track already exists using prefetched dictionary
            if let existingTrack = existingTracksByPath[fileURL.path] {
                // Cheap skip for unchanged files: compare the file's modification date with the
                // prefetched stored one, so the full track row is only loaded when needed.
                // Same rule as the check below: only a stored date that differs by more than 1s
                // counts as modified.
                if !hardRefresh, let storedModDates {
                    let isModified: Bool
                    if let storedModDate = storedModDates[fileURL.path],
                       let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                       let modDate = attributes[.modificationDate] as? Date {
                        isModified = abs(modDate.timeIntervalSince(storedModDate)) > 1.0
                    } else {
                        isModified = false
                    }
                    if !isModified {
                        return (fileURL, .skipped)
                    }
                }

                // Fetch the full track for comparison and update
                guard let existingFullTrack = try await existingTrack.fullTrack(using: dbQueue) else {
                    // If we can't get full track, treat as new
                    let artwork = await loadExternalArtwork()
                    var metadata = await MetadataEngine.extractMetadata(
                        from: fileURL,
                        externalArtwork: artwork.data,
                        artworkCache: artworkCache
                    )
                    metadata.didInspectArtwork = metadata.didInspectArtwork
                        && (metadata.artworkData != nil || artwork.didInspect)
                    var fullTrack = FullTrack(url: fileURL)
                    fullTrack.folderId = folderId
                    applyMetadataToTrack(&fullTrack, from: metadata, at: fileURL)

                    return (fileURL, .new(fullTrack, metadata))
                }

                // Re-extract complete metadata on hardRefresh
                if hardRefresh {
                    let artwork = await loadExternalArtwork()
                    var metadata = await MetadataEngine.extractMetadata(
                        from: fileURL,
                        externalArtwork: artwork.data,
                        artworkCache: artworkCache
                    )
                    metadata.didInspectArtwork = metadata.didInspectArtwork
                        && (metadata.artworkData != nil || artwork.didInspect)
                    metadata.canReplaceAlbumArtwork = true

                    var updatedTrack = existingFullTrack
                    _ = updateTrackIfNeeded(&updatedTrack, with: metadata, at: fileURL)

                    // Always return as update during hard refresh
                    return (fileURL, .update(updatedTrack, metadata))
                }

                // Check if file has been modified
                if let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                   let modDate = attributes[.modificationDate] as? Date,
                   let storedModDate = existingFullTrack.dateModified {
                    let timeDifference = abs(modDate.timeIntervalSince(storedModDate))

                    if timeDifference > 1.0 {
                        // File modified, extract fresh metadata
                        let artwork = await loadExternalArtwork()
                        var metadata = await MetadataEngine.extractMetadata(
                            from: fileURL,
                            externalArtwork: artwork.data
                        )
                        metadata.didInspectArtwork = metadata.didInspectArtwork
                            && (metadata.artworkData != nil || artwork.didInspect)

                        var updatedTrack = existingFullTrack
                        let hasChanges = updateTrackIfNeeded(&updatedTrack, with: metadata, at: fileURL)

                        if hasChanges {
                            return (fileURL, .update(updatedTrack, metadata))
                        } else {
                            return (fileURL, .skipped)
                        }
                    }
                }

                // File not modified, skip
                return (fileURL, .skipped)
            }

            // New track - extract metadata
            let artwork = await loadExternalArtwork()
            var metadata = await MetadataEngine.extractMetadata(
                from: fileURL,
                externalArtwork: artwork.data,
                artworkCache: artworkCache
            )
            metadata.didInspectArtwork = metadata.didInspectArtwork
                && (metadata.artworkData != nil || artwork.didInspect)

            var fullTrack = FullTrack(url: fileURL)
            fullTrack.folderId = folderId
            applyMetadataToTrack(&fullTrack, from: metadata, at: fileURL)

            return (fileURL, .new(fullTrack, metadata))
        } catch {
            Logger.error("Error processing file \(fileURL.lastPathComponent): \(error)")
            return (fileURL, .skipped)
        }
    }

    /// Takes the trim times from the file, unless the user has set them in the app.
    private func importTrim(_ trim: TrackTrim, trackId: Int64, in db: Database) throws {
        try db.execute(
            sql: "UPDATE tracks SET start_ms = ?, end_ms = ? WHERE id = ? AND trim_edited = 0",
            arguments: [trim.startMs, trim.endMs, trackId]
        )
    }

    /// Process a new track with normalized data
    func processNewTrack(_ track: FullTrack, metadata: TrackMetadata, in db: Database, cache: ScanLookupCache? = nil) throws {
        var mutableTrack = track

        // Process album first (so we can link the track to it)
        try processTrackAlbum(&mutableTrack, in: db, cache: cache)
        try prepareTrackArtwork(&mutableTrack, metadata: metadata, in: db, cache: cache)

        // Insert the track
        try mutableTrack.insert(db)

        // Ensure we have a valid track ID (fallback to lastInsertedRowID if needed)
        if mutableTrack.trackId == nil {
            mutableTrack.trackId = db.lastInsertedRowID
        }

        guard let trackId = mutableTrack.trackId else {
            throw DatabaseError.invalidTrackId
        }

        Logger.info("Added new track: \(mutableTrack.title) (ID: \(trackId))")

        try importTrim(metadata.trim, trackId: trackId, in: db)

        // Process normalized relationships
        try processTrackArtists(mutableTrack, in: db, cache: cache)
        try processTrackGenres(mutableTrack, in: db, cache: cache)

        // Update artist artwork if this track has artwork
        if let artworkData = metadata.artworkData, !artworkData.isEmpty {
            let artistIds = try TrackArtist
                .filter(TrackArtist.Columns.trackId == trackId)
                .select(TrackArtist.Columns.artistId, as: Int64.self)
                .distinct()
                .fetchAll(db)

            // Every artist shares the one stored image instead of getting a copy.
            let artworkId = try ArtworkStore.intern(artworkData, in: db)
            for artistId in artistIds {
                try updateArtistArtwork(artistId, artworkId: artworkId, in: db)
            }
        }

        // Log interesting metadata
        #if DEBUG
        logTrackMetadata(mutableTrack)
        #endif
    }

    /// Process an updated track with normalized data
    func processUpdatedTrack(_ track: FullTrack, metadata: TrackMetadata, in db: Database, cache: ScanLookupCache? = nil) throws {
        var mutableTrack = track

        // Update album association
        try processTrackAlbum(&mutableTrack, in: db, cache: cache)
        try prepareTrackArtwork(&mutableTrack, metadata: metadata, in: db, cache: cache)

        // Statistics may have changed while the file was being read; keep the current ones.
        if let row = try Row.fetchOne(
            db,
            sql: "SELECT rating, play_count, last_played_date, is_favorite FROM tracks WHERE id = ?",
            arguments: [mutableTrack.trackId]
        ) {
            // A virtual track has no tags of its own to read a rating back from.
            if !mutableTrack.isWritable || TagWriter.supports(url: mutableTrack.url) {
                mutableTrack.rating = row["rating"]
            }
            mutableTrack.playCount = row["play_count"] ?? 0
            mutableTrack.lastPlayedDate = row["last_played_date"]
            mutableTrack.isFavorite = row["is_favorite"] ?? false
        }

        // Update the track
        try mutableTrack.update(db)

        guard let trackId = mutableTrack.trackId else {
            throw DatabaseError.invalidTrackId
        }

        Logger.info("Updated track: \(mutableTrack.title) (ID: \(trackId))")

        try importTrim(metadata.trim, trackId: trackId, in: db)

        // Clear existing relationships
        try TrackArtist
            .filter(TrackArtist.Columns.trackId == trackId)
            .deleteAll(db)

        try TrackGenre
            .filter(TrackGenre.Columns.trackId == trackId)
            .deleteAll(db)

        // Re-process normalized relationships
        try processTrackArtists(mutableTrack, in: db, cache: cache)
        try processTrackGenres(mutableTrack, in: db, cache: cache)

        // Update artist artwork if this track has artwork
        if let artworkData = metadata.artworkData, !artworkData.isEmpty {
            let artistIds = try TrackArtist
                .filter(TrackArtist.Columns.trackId == trackId)
                .select(TrackArtist.Columns.artistId, as: Int64.self)
                .distinct()
                .fetchAll(db)

            // Every artist shares the one stored image instead of getting a copy.
            let artworkId = try ArtworkStore.intern(artworkData, in: db)
            for artistId in artistIds {
                try updateArtistArtwork(artistId, artworkId: artworkId, in: db)
            }
        }
    }

    /// Keep per-track artwork only when it differs from the shared album cover.
    private func prepareTrackArtwork(
        _ track: inout FullTrack,
        metadata: TrackMetadata,
        in db: Database,
        cache: ScanLookupCache?
    ) throws {
        guard metadata.didInspectArtwork else { return }
        guard let artworkData = metadata.artworkData, !artworkData.isEmpty else {
            track.trackArtworkId = nil
            return
        }
        guard let albumId = track.albumId else {
            track.trackArtworkId = try ArtworkStore.intern(artworkData, in: db)
            return
        }

        let shouldReplaceAlbumArtwork = metadata.canReplaceAlbumArtwork
            && cache?.albumsWithSelectedArtwork.insert(albumId).inserted == true
        try updateAlbumArtwork(
            albumId,
            artworkData: artworkData,
            replacingExisting: shouldReplaceAlbumArtwork,
            in: db
        )
        let artworkId = try ArtworkStore.intern(artworkData, in: db)
        let albumArtworkId = try ArtworkStore.albumArtworkId(albumId, in: db)
        track.trackArtworkId = albumArtworkId == artworkId ? nil : artworkId
    }

    // MARK: - Metadata Logging

    private func logTrackMetadata(_ track: FullTrack) {
        // Log interesting metadata for debugging
        if let extendedMetadata = track.extendedMetadata {
            var interestingFields: [String] = []

            if let isrc = extendedMetadata.isrc { interestingFields.append("ISRC: \(isrc)") }
            if let label = extendedMetadata.label { interestingFields.append("Label: \(label)") }
            if let conductor = extendedMetadata.conductor { interestingFields.append("Conductor: \(conductor)") }
            if let producer = extendedMetadata.producer { interestingFields.append("Producer: \(producer)") }

            if !interestingFields.isEmpty {
                Logger.info("Extended metadata: \(interestingFields.joined(separator: ", "))")
            }
        }

        // Log multi-artist info
        if track.artist.contains(";") || track.artist.contains(",") || track.artist.contains("&") {
            Logger.info("Multi-artist track: \(track.artist)")
        }

        // Log album artist if different from artist
        if let albumArtist = track.albumArtist, albumArtist != track.artist {
            Logger.info("Album artist differs: \(albumArtist)")
        }
    }

    /// The duplicate columns of one track row.
    private struct DuplicateState: Equatable {
        let isDuplicate: Bool?
        let primaryTrackId: Int64?
        let groupId: String?
    }

    // MARK: - Duplicates Matching
    /// Detect and mark duplicate tracks in the library
    func detectAndMarkDuplicates() async {
        do {
            try await dbQueue.write { db in
                // Get all tracks (use lightweight Track for efficiency)
                let allTracks = try Track
                    .select(Track.lightweightSelection)
                    .fetchAll(db)

                // Group tracks by duplicate key
                var duplicateGroups: [String: [Track]] = [:]
                for track in allTracks {
                    duplicateGroups[track.duplicateKey, default: []].append(track)
                }

                // What is stored now, so that only rows that differ are written
                var stored: [Int64: DuplicateState] = [:]
                let rows = try Row.fetchCursor(db, sql: """
                    SELECT id, is_duplicate, primary_track_id, duplicate_group_id FROM tracks
                    """)
                while let row = try rows.next() {
                    stored[row["id"]] = DuplicateState(
                        isDuplicate: row["is_duplicate"],
                        primaryTrackId: row["primary_track_id"],
                        groupId: row["duplicate_group_id"]
                    )
                }

                var wanted: [Int64: DuplicateState] = [:]
                var usedGroupIds: Set<String> = []

                // Score every candidate up front, fetching their full rows in batches and
                // keeping only the scores
                let candidateIds = duplicateGroups.values
                    .filter { $0.count > 1 }
                    .flatMap { $0.compactMap(\.trackId) }
                var scores: [Int64: Int] = [:]
                for chunk in candidateIds.chunked(into: 500) {
                    let fullTracks = try FullTrack
                        .filter(chunk.contains(FullTrack.Columns.trackId))
                        .fetchAll(db)
                    for track in fullTracks {
                        if let trackId = track.trackId { scores[trackId] = track.qualityScore }
                    }
                }

                // Process each group that has duplicates
                for (_, tracks) in duplicateGroups where tracks.count > 1 {
                    // Highest quality first; the lower id wins a tie, so reruns agree
                    let sortedIds = tracks
                        .compactMap { track -> (id: Int64, score: Int)? in
                            guard let id = track.trackId, let score = scores[id] else { return nil }
                            return (id, score)
                        }
                        .sorted { ($0.score, $1.id) > ($1.score, $0.id) }
                        .map(\.id)

                    // The first track is the primary (highest quality)
                    guard let primaryId = sortedIds.first else { continue }

                    // Keep the group's ID if it has one that no other group took
                    var groupId = stored[primaryId]?.groupId ?? UUID().uuidString
                    if !usedGroupIds.insert(groupId).inserted {
                        groupId = UUID().uuidString
                        usedGroupIds.insert(groupId)
                    }

                    for trackId in sortedIds {
                        let isDuplicate = trackId != primaryId
                        wanted[trackId] = DuplicateState(
                            isDuplicate: isDuplicate,
                            primaryTrackId: isDuplicate ? primaryId : nil,
                            groupId: groupId
                        )
                    }
                }

                let unique = DuplicateState(isDuplicate: false, primaryTrackId: nil, groupId: nil)
                for (trackId, current) in stored {
                    let state = wanted[trackId] ?? unique
                    guard state != current else { continue }
                    try FullTrack
                        .filter(FullTrack.Columns.trackId == trackId)
                        .updateAll(
                            db,
                            FullTrack.Columns.isDuplicate.set(to: state.isDuplicate ?? false),
                            FullTrack.Columns.primaryTrackId.set(to: state.primaryTrackId),
                            FullTrack.Columns.duplicateGroupId.set(to: state.groupId)
                        )
                }

                // Log results
                let duplicateCount = try Track.filter(Track.Columns.isDuplicate == true).fetchCount(db)
                let groupCount = try Track
                    .select(Column("duplicate_group_id"), as: String?.self)
                    .distinct()
                    .filter(Column("duplicate_group_id") != nil)
                    .fetchCount(db)

                Logger.info("Duplicate detection complete: \(duplicateCount) duplicates found in \(groupCount) groups")
            }
        } catch {
            Logger.error("Failed to detect duplicates: \(error)")
        }
    }

    /// Get tracks respecting the hide duplicates setting
    func getTracksRespectingDuplicates(hideDuplicates: Bool) -> [Track] {
        do {
            return try dbQueue.read { db in
                if hideDuplicates {
                    return try Track
                        .filter(Track.Columns.isDuplicate == false)
                        .fetchAll(db)
                } else {
                    return try Track.fetchAll(db)
                }
            }
        } catch {
            Logger.error("Failed to fetch tracks: \(error)")
            return []
        }
    }
}
