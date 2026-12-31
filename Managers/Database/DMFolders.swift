//
// DatabaseManager class extension
//
// This extension contains all the folder management methods which allow mapping folders in the app
// and create corresponding records in `folders` table in the db, and scanning folders for tracks.
//

import Foundation
import GRDB

actor ScanState {
    var processedCount = 0
    var failedFiles: [(url: URL, error: Error)] = []
    var skippedFiles: [(url: URL, extension: String)] = []
    
    func incrementProcessed(by count: Int) {
        processedCount += count
    }
    
    func addFailedFiles(_ files: [(url: URL, error: Error)]) {
        failedFiles.append(contentsOf: files)
    }
    
    func addSkippedFiles(_ files: [(url: URL, extension: String)]) {
        skippedFiles.append(contentsOf: files)
    }
    
    func getProcessedCount() -> Int { processedCount }
    func getFailedFiles() -> [(url: URL, error: Error)] { failedFiles }
    func getSkippedFiles() -> [(url: URL, extension: String)] { skippedFiles }
}

struct GlobalScanProgress {
    let processed: Int
    let total: Int
    let added: Int
    let removed: Int
    let isInitial: Bool
}

actor GlobalScanState {
    let totalFiles: Int
    let isInitialScan: Bool
    var processedFiles = 0
    var tracksAdded = 0
    var tracksRemoved = 0
    
    init(totalFiles: Int, isInitialScan: Bool = false) {
        self.totalFiles = totalFiles
        self.isInitialScan = isInitialScan
    }
    
    func incrementProcessed(by count: Int) {
        processedFiles += count
    }
    
    func incrementTracksAdded(by count: Int) {
        tracksAdded += count
    }

    func incrementTracksRemoved(by count: Int) {
        tracksRemoved += count
    }

    func getProgress() -> GlobalScanProgress {
        GlobalScanProgress(
            processed: processedFiles,
            total: totalFiles,
            added: tracksAdded,
            removed: tracksRemoved,
            isInitial: isInitialScan
        )
    }
}

private enum FolderRelocationError: LocalizedError {
    case missingFolderID
    case destinationAlreadyWatched(String)
    case trackOutsideFolder(String)
    case trackPathConflict(String)

    var errorDescription: String? {
        switch self {
        case .missingFolderID:
            return "Cannot relocate a folder without a database ID"
        case .destinationAlreadyWatched(let path):
            return "A watched folder already exists at \(path)"
        case .trackOutsideFolder(let path):
            return "Track path is outside its watched folder: \(path)"
        case .trackPathConflict(let path):
            return "A track already exists at the relocated path: \(path)"
        }
    }
}

/// Result of a single-pass folder enumeration
struct FolderEnumerationResult {
    let musicFiles: [URL]
    let unsupportedFiles: [(url: URL, extension: String)]
    let artworkMap: [URL: Data]
    let artworkPaths: [URL: URL]   // directory -> artwork file URL (for deferred loading on slow FS)
    let failedPaths: [String]
    let cueFiles: [URL]
}

extension DatabaseManager {
    func addFolders(_ urls: [URL], bookmarkDataMap: [URL: Data], completion: @escaping (Result<[Folder], Error>) -> Void) {
        Task(priority: .utility) {
            do {
                let folders = try await addFoldersAsync(urls, bookmarkDataMap: bookmarkDataMap)
                await MainActor.run {
                    completion(.success(folders))
                }
            } catch {
                await MainActor.run {
                    completion(.failure(error))
                    Logger.error("Failed to add folders: \(error)")
                    NotificationManager.shared.addMessage(.error, String(localized: "Failed to add folders"))
                }
            }
        }
    }

    func addFoldersAsync(_ urls: [URL], bookmarkDataMap: [URL: Data]) async throws -> [Folder] {
        await MainActor.run {
            self.isScanning = true
            self.scanStatusMessage = String(localized: "Adding folders…")
        }

        let addedFolders = try await dbQueue.write { db -> [Folder] in
            var folders: [Folder] = []

            for url in urls {
                let bookmarkData = bookmarkDataMap[url]
                var folder = Folder(url: url, bookmarkData: bookmarkData)

                // Get the file system modification date
                if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                   let fsModDate = attributes[.modificationDate] as? Date {
                    folder.dateUpdated = fsModDate
                }

                // Check if folder already exists
                if let existing = try Folder
                    .filter(Folder.Columns.path == url.path)
                    .fetchOne(db) {
                    // Update bookmark data if folder exists
                    var updatedFolder = existing
                    updatedFolder.bookmarkData = bookmarkData
                    try updatedFolder.update(db)
                    folders.append(updatedFolder)
                    Logger.info("Folder already exists: \(existing.name) with ID: \(existing.id ?? -1), updated bookmark")
                } else {
                    // Insert new folder
                    try folder.insert(db)

                    // Fetch the inserted folder to get the generated ID
                    if let insertedFolder = try Folder
                        .filter(Folder.Columns.path == url.path)
                        .fetchOne(db) {
                        folders.append(insertedFolder)
                        Logger.info("Added new folder: \(insertedFolder.name) with ID: \(insertedFolder.id ?? -1)")
                    }
                }
            }
            
            return folders
        }
        
        // Post .initialScanStarted before folders publish so the shell cannot flash
        // the main UI with an empty track list.
        let existingTrackCount = try await dbQueue.read { db in
            try Track.fetchCount(db)
        }
        let isInitialScan = existingTrackCount == 0

        await MainActor.run {
            if isInitialScan {
                NotificationCenter.default.post(name: .initialScanStarted, object: nil)
            }
            NotificationCenter.default.post(name: .foldersAddedToDatabase, object: addedFolders)
        }

        if !addedFolders.isEmpty {
            try await scanFoldersForTracks(addedFolders, showActivityInTray: true, isInitialScan: isInitialScan)
        }

        await MainActor.run {
            self.isScanning = false
            self.scanStatusMessage = ""
            
            if isInitialScan {
                NotificationCenter.default.post(name: .initialScanCompleted, object: nil)
            }
        }
        
        // Wait for DB operations to finish before notifying scan completion
        try? await dbQueue.writeWithoutTransaction { _ in }
        if !isInitialScan {
            await MainActor.run {
                NotificationCenter.default.post(name: .libraryDataDidChange, object: nil)
            }
        }

        return addedFolders
    }

    func getAllFolders() -> [Folder] {
        do {
            return try dbQueue.read { db in
                try Folder
                    .order(Folder.Columns.name)
                    .fetchAll(db)
            }
        } catch {
            Logger.error("Failed to fetch folders: \(error)")
            return []
        }
    }

    func refreshFolder(
        _ folder: Folder,
        hardRefresh: Bool = false,
        manageActivityIndicator: Bool = true,
        globalScanState: GlobalScanState? = nil,
        runPostScanMaintenance: Bool = true,
        isAutomatic: Bool = false,
        _ completion: @escaping (Result<Void, Error>) -> Void
    ) {
        Task {
            do {
                await MainActor.run {
                    self.beginScanActivity()
                    self.scanStatusMessage = String(localized: "Refreshing \(folder.name)…")
                    if manageActivityIndicator {
                        NotificationManager.shared.startActivity(String(localized: "Refreshing \(folder.name)…"))
                    }
                }

                // Log the current state
                let trackCountBefore = trackCountInFolder(folder.id ?? -1)
                Logger.info("Starting refresh for folder \(folder.name) with \(trackCountBefore) tracks")

                ArtistParser.loadKnownArtists()
                // Balanced unload on every exit path (success or throw) so the retain count
                // can't leak or double-decrement a concurrent scan's data.
                defer { ArtistParser.unloadKnownArtists() }

                // Scan the folder - this will check for metadata updates
                let folderMetadataUpdated = try await scanSingleFolder(
                    folder,
                    supportedExtensions: AudioFormat.supportedExtensions,
                    hardRefresh: hardRefresh,
                    globalScanState: globalScanState,
                    isAutomatic: isAutomatic
                )

                // Update folder's metadata, unless the scan's own finalize step already did
                // (it recomputes the folder hash, which walks every file).
                if !folderMetadataUpdated, let folderId = folder.id {
                    try await updateFolderMetadata(folderId)
                }

                // Log the result
                let trackCountAfter = trackCountInFolder(folder.id ?? -1)
                Logger.info("Completed refresh for folder \(folder.name) with \(trackCountAfter) tracks (was \(trackCountBefore))")

                // Library-wide cleanup. A multi-folder refresh defers this and runs it once at the end.
                if runPostScanMaintenance {
                    try await performPostScanMaintenance()
                }

                await MainActor.run {
                    self.endScanActivity()
                    if manageActivityIndicator {
                        NotificationManager.shared.stopActivity()
                    }
                    completion(.success(()))
                }
            } catch {
                await MainActor.run {
                    self.endScanActivity()
                    if manageActivityIndicator {
                        NotificationManager.shared.stopActivity()
                    }
                    completion(.failure(error))
                    Logger.error("Failed to refresh folder \(folder.name): \(error)")
                    NotificationManager.shared.addMessage(.error, String(localized: "Failed to refresh folder \(folder.name)"))
                }
            }
        }
    }

    /// Marks one scan activity as started. Pair every call with `endScanActivity()`.
    @MainActor
    func beginScanActivity() {
        activeFolderRefreshes += 1
        isScanning = true
    }

    /// Ends one scan activity. Scanning state clears only when no other activity is running,
    /// so a small folder finishing first no longer hides a large folder's ongoing scan.
    @MainActor
    func endScanActivity() {
        activeFolderRefreshes = max(0, activeFolderRefreshes - 1)
        if activeFolderRefreshes == 0 {
            isScanning = false
            scanStatusMessage = ""
        }
    }

    /// Library-wide cleanup after folders were scanned. Stats count non-duplicate tracks,
    /// so this runs after duplicate marking.
    func performPostScanMaintenance() async throws {
        try await normalizeCompilationAlbums()
        await detectAndMarkDuplicates()
        try await dbQueue.write { db in
            try self.updateEntityStats(in: db)
        }
        try await cleanupOrphanedData()
    }

    /// Cheap row count for logging; unlike `getTracksForFolder` it loads no tracks or artwork.
    func trackCountInFolder(_ folderId: Int64) -> Int {
        (try? dbQueue.read { db in
            try Track.filter(Track.Columns.folderId == folderId).fetchCount(db)
        }) ?? 0
    }

    func removeFolder(_ folder: Folder, completion: @escaping (Result<Void, Error>) -> Void) {
        Task {
            do {
                _ = try await dbQueue.write { db in
                    // Delete the folder (cascades to tracks and junction tables)
                    try folder.delete(db)
                }
                SubsonicAccount.owning(folder.url)?.remove()
                
                // Now run comprehensive cleanup for any orphaned data
                try await cleanupOrphanedData()
                
                Logger.info("Removed folder '\(folder.name)' and cleaned up orphaned data")
                
                await MainActor.run {
                    completion(.success(()))
                }
            } catch {
                await MainActor.run {
                    completion(.failure(error))
                    Logger.error("Failed to remove folder '\(folder.name)': \(error)")
                    NotificationManager.shared.addMessage(.error, String(localized: "Failed to remove folder '\(folder.name)'"))
                }
            }
        }
    }

    /// Rebase a watched folder after its bookmark follows a filesystem rename.
    /// Existing IDs and scan metadata are preserved, so relocation does not re-ingest tracks.
    func relocateFolder(_ folder: Folder, to resolvedURL: URL, bookmarkData: Data) throws -> Folder {
        guard let folderId = folder.id else {
            throw FolderRelocationError.missingFolderID
        }

        let oldPath = folder.url.standardizedFileURL.path
        let newURL = resolvedURL.standardizedFileURL
        let newPath = newURL.path
        guard oldPath != newPath else { return folder }

        return try dbQueue.write { db in
            let destinationIsWatched = try Folder
                .filter(Folder.Columns.path == newPath)
                .filter(Folder.Columns.id != folderId)
                .fetchCount(db) > 0
            guard !destinationIsWatched else {
                throw FolderRelocationError.destinationAlreadyWatched(newPath)
            }

            let tracks = try Track
                .select(Track.Columns.trackId, Track.Columns.path)
                .filter(Track.Columns.folderId == folderId)
                .asRequest(of: Row.self)
                .fetchAll(db)
            var relocatedTracks: [(id: Int64, path: String)] = []
            relocatedTracks.reserveCapacity(tracks.count)

            for track in tracks {
                let trackId: Int64 = track["id"]
                let trackPath: String = track["path"]
                guard let relocatedPath = rebasedPath(trackPath, from: oldPath, to: newPath) else {
                    throw FolderRelocationError.trackOutsideFolder(trackPath)
                }
                relocatedTracks.append((trackId, relocatedPath))
            }

            for chunk in relocatedTracks.chunked(into: 500) {
                let paths = chunk.map(\.path)
                let conflictingPath = try Track
                    .select(Track.Columns.path)
                    .filter(paths.contains(Track.Columns.path))
                    .filter(Track.Columns.folderId != folderId)
                    .asRequest(of: String.self)
                    .fetchOne(db)
                guard let conflictingPath else { continue }
                throw FolderRelocationError.trackPathConflict(conflictingPath)
            }

            let relocatedPathExpression = SQL(
                "\(newPath) || substr(\(Track.Columns.path), length(\(oldPath)) + 1)"
            ).sqlExpression
            try Track
                .filter(Track.Columns.folderId == folderId)
                .updateAll(db, Track.Columns.path.set(to: relocatedPathExpression))

            try db.execute(
                sql: """
                UPDATE tracks SET source_ref = ? || substr(source_ref, length(?) + 1)
                WHERE folder_id = ? AND source_type = 'cue' AND substr(source_ref, 1, length(?)) = ?
                """,
                arguments: [newPath, oldPath, folderId, oldPath + "/", oldPath + "/"]
            )

            let folderPins = try PinnedItem
                .select(PinnedItem.Columns.id, PinnedItem.Columns.filterValue)
                .filter(PinnedItem.Columns.itemType == PinnedItem.ItemType.folder.rawValue)
                .asRequest(of: Row.self)
                .fetchAll(db)
            for pin in folderPins {
                let pinId: Int64 = pin["id"]
                let pinPath: String? = pin["filter_value"]
                guard let pinPath,
                      let relocatedPath = rebasedPath(pinPath, from: oldPath, to: newPath) else {
                    continue
                }

                if pinPath == oldPath {
                    try PinnedItem
                        .filter(PinnedItem.Columns.id == pinId)
                        .updateAll(
                            db,
                            PinnedItem.Columns.filterValue.set(to: relocatedPath),
                            PinnedItem.Columns.displayName.set(to: newURL.lastPathComponent)
                        )
                } else {
                    try PinnedItem
                        .filter(PinnedItem.Columns.id == pinId)
                        .updateAll(
                            db,
                            PinnedItem.Columns.filterValue.set(to: relocatedPath)
                        )
                }
            }

            var relocatedFolder = Folder(url: newURL, id: folderId, bookmarkData: bookmarkData)
            relocatedFolder.trackCount = folder.trackCount
            relocatedFolder.dateAdded = folder.dateAdded
            relocatedFolder.dateUpdated = folder.dateUpdated
            relocatedFolder.shasumHash = folder.shasumHash
            try relocatedFolder.update(db)
            return relocatedFolder
        }
    }

    private func rebasedPath(_ path: String, from oldRoot: String, to newRoot: String) -> String? {
        if path == oldRoot {
            return newRoot
        }

        let descendantPrefix = oldRoot.hasSuffix("/") ? oldRoot : "\(oldRoot)/"
        guard path.hasPrefix(descendantPrefix) else { return nil }

        return URL(fileURLWithPath: newRoot, isDirectory: true)
            .appendingPathComponent(String(path.dropFirst(descendantPrefix.count)))
            .standardizedFileURL
            .path
    }

    func updateFolderBookmark(_ folderId: Int64, expectedPath: String, bookmarkData: Data) async throws {
        _ = try await dbQueue.write { db in
            try Folder
                .filter(Folder.Columns.id == folderId)
                .filter(Folder.Columns.path == expectedPath)
                .updateAll(db, Folder.Columns.bookmarkData.set(to: bookmarkData))
        }
    }
    
    func updateFolderMetadata(_ folderId: Int64) async throws {
        // First, get the folder and calculate hash outside the database transaction
        let folderData = try await dbQueue.read { db in
            try Folder.fetchOne(db, key: folderId)
        }
        
        guard let folder = folderData else { return }
        
        let hash = await FilesystemUtils.computeFolderHash(for: folder.url)
        
        try await dbQueue.write { db in
            guard var folder = try Folder.fetchOne(db, key: folderId) else { return }
            
            // Get and store the file system's modification date
            if let attributes = try? FileManager.default.attributesOfItem(atPath: folder.url.path),
               let fsModDate = attributes[.modificationDate] as? Date {
                folder.dateUpdated = fsModDate
            } else {
                // Fallback to current date if we can't get FS date
                folder.dateUpdated = Date()
            }
            
            // Store the calculated hash
            if let hash = hash {
                folder.shasumHash = hash
                Logger.info("Updated hash for folder \(folder.name)")
            } else {
                Logger.warning("Failed to calculate hash for folder \(folder.name)")
            }
            
            // Update track count
            let trackCount = try Track
                .filter(Track.Columns.folderId == folderId)
                .filter(Track.Columns.isDuplicate == false)
                .fetchCount(db)
            folder.trackCount = trackCount
            
            try folder.update(db)
        }
    }

    func countFilesInFolder(_ folder: Folder, supportedExtensions: [String]) async -> Int {
        guard let enumerator = FileManager.default.enumerator(
            at: folder.url,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return 0 }
        
        var count = 0
        while let fileURL = enumerator.nextObject() as? URL {
            let ext = fileURL.pathExtension.lowercased()
            guard !ext.isEmpty, supportedExtensions.contains(ext),
                  let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]),
                  values.isRegularFile == true,
                  FileManager.default.isReadableFile(atPath: fileURL.path) else {
                continue
            }
            count += 1
        }
        return count
    }
    
    func scanFoldersForTracks(
        _ folders: [Folder],
        showActivityInTray: Bool = true,
        isInitialScan: Bool = false
    ) async throws {
        let supportedExtensions = AudioFormat.supportedExtensions
        let totalFolders = folders.count

        if showActivityInTray && totalFolders > 0 {
            await MainActor.run {
                let message = isInitialScan
                    ? String(localized: "Scanning your music library…")
                    : String(localized: "Scanning \(totalFolders) folders…")
                NotificationManager.shared.startActivity(message)
            }
        }

        // Count total files for progress tracking (skip on slow/network filesystems)
        let isSlowFS = folders.first.map { FilesystemUtils.isSlowFilesystem(url: $0.url) } ?? false
        var totalFiles = 0
        if !isSlowFS {
            for folder in folders {
                totalFiles += await countFilesInFolder(folder, supportedExtensions: supportedExtensions)
            }
        }
        let globalScanState = GlobalScanState(totalFiles: totalFiles, isInitialScan: isInitialScan)
        
        ArtistParser.loadKnownArtists()
        // Balanced unload on every exit path, including a throw from the post-scan steps below.
        defer { ArtistParser.unloadKnownArtists() }

        var processedFolders = 0

        for folder in folders {
            do {
                try await scanSingleFolder(
                    folder,
                    supportedExtensions: supportedExtensions,
                    globalScanState: globalScanState
                )
                processedFolders += 1
            } catch {
                Logger.error("Failed to scan folder \(folder.name): \(error)")
                Task.detached { @MainActor in
                    NotificationManager.shared.addMessage(.error, String(localized: "Failed to scan folder '\(folder.name)'"))
                }
            }
            
            if processedFolders.isMultiple(of: 2) {
                await Task.yield()
            }
        }

        // Post-scan cleanup. Stats count non-duplicate tracks, so run after duplicate marking.
        try await normalizeCompilationAlbums()
        await detectAndMarkDuplicates()
        try await dbQueue.write { db in
            try self.updateEntityStats(in: db)
        }
        try await cleanupOrphanedData()

        await MainActor.run {
            self.scanStatusMessage = String(localized: "Scan complete")
            if showActivityInTray {
                NotificationManager.shared.stopActivity()
            }
            
            let completionMessage = isInitialScan
                ? String(localized: "Library scan complete: \(self.getTotalTrackCount()) tracks found")
                : String(localized: "Added \(totalFolders) folders to library")
            NotificationManager.shared.addMessage(.info, completionMessage)
        }
    }
    
    func updateFolderTrackCount(_ folder: Folder) async throws {
        try await dbQueue.write { db in
            let count = try Track
                .filter(Track.Columns.folderId == folder.id)
                .fetchCount(db)

            var updatedFolder = folder
            updatedFolder.trackCount = count
            updatedFolder.dateUpdated = Date()
            try updatedFolder.update(db)
        }
    }

    /// - Returns: `true` when the scan's finalize step already refreshed the folder's stored
    ///   metadata (hash, date, track count), so the caller need not repeat it.
    @discardableResult
    func scanSingleFolder(
        _ folder: Folder,
        supportedExtensions: [String],
        hardRefresh: Bool = false,
        globalScanState: GlobalScanState? = nil,
        isAutomatic: Bool = false
    ) async throws -> Bool {
        guard let folderId = folder.id else {
            Logger.error("Folder has no ID")
            throw DatabaseError.invalidFolderId
        }
        
        // A server's library folder is refreshed from the server, not from its cached files.
        if let account = SubsonicAccount.owning(folder.url) {
            try await syncSubsonicFolder(folder, account: account, hardRefresh: hardRefresh)
            return true
        }

        let scanState = ScanState()
        let scanStart = Date()

        // Single-pass enumeration: collect music files, unsupported files, and artwork
        // Artwork files are always loaded lazily, only for directories that contain a file
        // being processed. Loading them during enumeration decodes and recompresses every
        // cover image on every scan, even when no file changed.
        let enumeration = try enumerateFolderContents(
            from: folder.url,
            supportedExtensions: supportedExtensions,
            deferArtworkLoading: true
        )
        let cuePlan = CuePlanner.plan(cueFiles: enumeration.cueFiles, audioFiles: enumeration.musicFiles)
        let musicFiles = enumeration.musicFiles.filter { !cuePlan.hidden.contains($0.path) }
        let artworkMap = enumeration.artworkMap
        let artworkPaths = enumeration.artworkPaths

        // An unreadable sheet keeps the tracks it defined earlier.
        let failedPaths = enumeration.failedPaths + cuePlan.unreadable
        if !failedPaths.isEmpty {
            let sample = failedPaths.prefix(3).joined(separator: ", ")
            Logger.warning(
                "Incomplete scan of \(folder.name); preserving tracks under unreadable paths. "
                    + "Failed paths (\(failedPaths.count)): \(sample)"
            )
            await MainActor.run {
                let message = failedPaths.count == 1
                    ? String(localized: "Couldn't read 1 item in '\(folder.name)', existing tracks there were kept")
                    : String(localized: "Couldn't read \(failedPaths.count) items in '\(folder.name)', existing tracks there were kept")
                NotificationManager.shared.addMessage(.warning, message)
            }
        }

        Logger.info(
            "Enumerated \(musicFiles.count) audio files in \(folder.name) "
                + "in \(String(format: "%.1f", Date().timeIntervalSince(scanStart)))s"
        )

        await scanState.addSkippedFiles(enumeration.unsupportedFiles)

        let artworkCount = artworkMap.count + artworkPaths.count
        if artworkCount > 0 {
            Logger.info("Found artwork in \(artworkCount) directories within \(folder.name)")
        }

        // Pre-fetch existing tracks for this folder to avoid per-file DB lookups, plus each
        // track's stored file modification date so unchanged files can be skipped without
        // loading their full row.
        let (existingTracks, existingTracksByPath, storedModDates) = try await dbQueue.read { db in
            let tracks = try Track
                .filter(Track.Columns.folderId == folderId)
                .fetchAll(db)

            var modDatesById: [Int64: Date] = [:]
            let dateRows = try Row.fetchAll(
                db,
                sql: "SELECT id, date_modified FROM tracks WHERE folder_id = ? AND date_modified IS NOT NULL",
                arguments: [folderId]
            )
            for row in dateRows {
                if let id: Int64 = row["id"], let date: Date = row["date_modified"] {
                    modDatesById[id] = date
                }
            }

            var tracksByPath: [String: Track] = [:]
            var modDatesByPath: [String: Date] = [:]
            for track in tracks.sorted(by: { ($0.trackId ?? .max) < ($1.trackId ?? .max) }) {
                let path = track.url.path
                if let existing = tracksByPath[path] {
                    Logger.warning(
                        "Duplicate normalized track path in folder \(folder.name): \(path) "
                            + "(keeping ID \(existing.trackId ?? -1), ignoring ID \(track.trackId ?? -1))"
                    )
                    continue
                }
                tracksByPath[path] = track
                if let id = track.trackId, let date = modDatesById[id] {
                    modDatesByPath[path] = date
                }
            }
            return (tracks, tracksByPath, modDatesByPath)
        }

        // Remove tracks that no longer exist (skip on fresh scan when folder has no tracks)
        if !existingTracks.isEmpty {
            try await removeDeletedTracks(
                existingTracks: existingTracks,
                foundPaths: Set(musicFiles).union(cuePlan.tracks.map(\.url)),
                folderName: folder.name,
                hasRemainingFiles: !musicFiles.isEmpty || !cuePlan.tracks.isEmpty,
                protectedPaths: failedPaths,
                globalScanState: globalScanState,
                isAutomatic: isAutomatic
            )
        }

        // If no music files found, we're done
        if musicFiles.isEmpty && cuePlan.tracks.isEmpty {
            try await updateFolderTrackCount(folder)
            return false
        }

        Logger.info(
            "Prepared \(folder.name) for processing after "
                + "\(String(format: "%.1f", Date().timeIntervalSince(scanStart)))s "
                + "(\(existingTracksByPath.count) existing tracks)"
        )

        try await processCueTracks(
            cuePlan.tracks,
            folderId: folderId,
            artworkPaths: artworkPaths,
            existingTracksByPath: existingTracksByPath,
            storedModDates: storedModDates,
            hardRefresh: hardRefresh
        )
        // Files represented by sheets count as done.
        await scanState.incrementProcessed(by: cuePlan.hidden.count)
        await globalScanState?.incrementProcessed(by: cuePlan.hidden.count)

        // Process music files in batches
        try await processMusicFilesInBatches(
            musicFiles: musicFiles,
            folderId: folderId,
            artworkMap: artworkMap,
            artworkPaths: artworkPaths,
            folderName: folder.name,
            hardRefresh: hardRefresh,
            existingTracksByPath: existingTracksByPath,
            storedModDates: storedModDates,
            scanState: scanState,
            globalScanState: globalScanState
        )
        
        // Update metadata and report results
        try await finalizeScan(
            folderId: folderId,
            folder: folder,
            scanState: scanState
        )
        return true
    }
    // MARK: - Private Helpers

    /// Single-pass enumeration: collect music files, unsupported files, and folder artwork
    /// - Parameter deferArtworkLoading: When true, collect artwork paths without reading the image files
    private func enumerateFolderContents(
        from folderURL: URL,
        supportedExtensions: [String],
        deferArtworkLoading: Bool = false
    ) throws -> FolderEnumerationResult {
        let fileManager = FileManager.default

        // A URL caches what it was told, and off the main thread nothing clears that cache.
        // Without this a folder that has since disappeared can still look available.
        var root = folderURL
        root.removeAllCachedResourceValues()

        let rootValues: URLResourceValues
        do {
            rootValues = try root.resourceValues(forKeys: [.isDirectoryKey, .isReadableKey])
        } catch {
            throw DatabaseError.scanFailed("Folder is unavailable or unreadable")
        }
        guard rootValues.isDirectory == true, rootValues.isReadable == true else {
            throw DatabaseError.scanFailed("Folder is unavailable or unreadable")
        }

        var failedPaths: [String] = []
        guard let enumerator = fileManager.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { url, error in
                failedPaths.append(url.path)
                Logger.warning("Failed to enumerate \(url.path): \(error)")
                return true
            }
        ) else {
            throw DatabaseError.scanFailed("Unable to enumerate folder contents")
        }

        var musicFiles: [URL] = []
        var unsupportedFiles: [(url: URL, extension: String)] = []
        var artworkMap: [URL: Data] = [:]
        var artworkPaths: [URL: URL] = [:]
        var directoriesWithArtwork: Set<URL> = []
        var musicPaths: Set<String> = []
        var cueFiles: [URL] = []

        while let fileURL = enumerator.nextObject() as? URL {
            let fileExtension = fileURL.pathExtension.lowercased()
            let filename = fileURL.deletingPathExtension().lastPathComponent
            let isSupportedAudio = supportedExtensions.contains(fileExtension)
            let isArtwork = AlbumArtFormat.knownFilenames.contains(filename)
                && AlbumArtFormat.isSupported(fileExtension)
            let isUnsupportedAudio = AudioFormat.isNotSupported(fileExtension)
            if fileExtension == "cue" {
                cueFiles.append(fileURL)
                continue
            }
            guard isSupportedAudio || isArtwork || isUnsupportedAudio else { continue }

            let resourceValues: URLResourceValues
            do {
                resourceValues = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            } catch {
                failedPaths.append(fileURL.path)
                Logger.warning("Failed to inspect \(fileURL.path): \(error)")
                continue
            }

            guard resourceValues.isRegularFile == true else { continue }

            guard !fileExtension.isEmpty else { continue }

            if isSupportedAudio {
                guard fileManager.isReadableFile(atPath: fileURL.path) else {
                    failedPaths.append(fileURL.path)
                    Logger.warning("Audio file is unreadable: \(fileURL.path)")
                    continue
                }

                let path = fileURL.path
                if musicPaths.insert(path).inserted {
                    musicFiles.append(fileURL)
                } else {
                    Logger.warning("Skipping duplicate normalized file path while scanning: \(path)")
                }
            } else if isUnsupportedAudio {
                unsupportedFiles.append((url: fileURL, extension: fileExtension))
                Logger.info("Skipped unsupported audio file: \(fileURL.lastPathComponent) (.\(fileExtension))")
            }

            // Check for artwork files (cover.jpg, folder.png, etc.)
            let directory = fileURL.deletingLastPathComponent()
            if !directoriesWithArtwork.contains(directory) {
                if isArtwork {
                    directoriesWithArtwork.insert(directory)
                    if deferArtworkLoading {
                        // On slow FS, just record the path for lazy loading later
                        artworkPaths[directory] = fileURL
                    } else if let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                        if size > AlbumArtFormat.maxArtworkSize {
                            Logger.warning("Skipping oversized artwork: \(fileURL.lastPathComponent) (\(size) bytes)")
                        } else if let data = try? Data(contentsOf: fileURL) {
                            artworkMap[directory] = ImageUtils.compressImage(from: data, source: fileURL.path) ?? data
                        } else {
                            // Retry lazily during metadata extraction and preserve existing art if that also fails.
                            artworkPaths[directory] = fileURL
                        }
                    }
                }
            }
        }

        let finalRootValues: URLResourceValues
        do {
            finalRootValues = try folderURL.resourceValues(forKeys: [.isDirectoryKey, .isReadableKey])
        } catch {
            throw DatabaseError.scanFailed("Folder became unavailable during scanning")
        }
        guard finalRootValues.isDirectory == true, finalRootValues.isReadable == true else {
            throw DatabaseError.scanFailed("Folder became unavailable during scanning")
        }

        return FolderEnumerationResult(
            musicFiles: musicFiles,
            unsupportedFiles: unsupportedFiles,
            artworkMap: artworkMap,
            artworkPaths: artworkPaths,
            failedPaths: failedPaths,
            cueFiles: cueFiles
        )
    }

    /// Remove tracks from database that no longer exist in the filesystem
    private func removeDeletedTracks(
        existingTracks: [Track],
        foundPaths: Set<URL>,
        folderName: String,
        hasRemainingFiles: Bool,
        protectedPaths: [String] = [],
        globalScanState: GlobalScanState? = nil,
        isAutomatic: Bool = false
    ) async throws {
        let foundPathStrings = Set(foundPaths.map { $0.path })
        let tracksToRemove = existingTracks.filter { track in
            let path = track.url.path
            guard !foundPathStrings.contains(path) else { return false }
            return !protectedPaths.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        let trackIdsToRemove = tracksToRemove.compactMap { $0.trackId }
        
        guard !trackIdsToRemove.isEmpty else { return }
        
        let removedCount = trackIdsToRemove.count

        await globalScanState?.incrementTracksRemoved(by: removedCount)
        if let globalScanState {
            let progress = await globalScanState.getProgress()
            let detail = scanProgressDetail(progress)
            await MainActor.run {
                NotificationManager.shared.updateActivityProgress(
                    current: progress.processed,
                    total: progress.total > 0 ? progress.total : progress.processed,
                    detail: detail
                )
            }
        }
        
        // Remove tracks and their orphaned metadata in one transaction.
        try await cleanupAfterTrackRemoval(tracksToRemove)
        
        // Report results to user
        guard !isAutomatic else { return }
        await MainActor.run {
            if !hasRemainingFiles {
                NotificationManager.shared.addMessage(.info, String(localized: "Folder '\(folderName)' is now empty, removed \(removedCount) tracks"))
            } else {
                let message = removedCount == 1
                    ? String(localized: "Removed 1 missing track from '\(folderName)'")
                    : String(localized: "Removed \(removedCount) missing tracks from '\(folderName)'")
                NotificationManager.shared.addMessage(.info, message)
            }
        }
    }

    func scanProgressDetail(_ progress: GlobalScanProgress) -> String {
        let base = progress.total > 0
            ? String(localized: "\(progress.processed) of \(progress.total) files processed")
            : String(localized: "\(progress.processed) files processed")

        var changes: [String] = []
        if progress.added > 0 {
            changes.append(progress.isInitial
                ? String(localized: "\(progress.added) tracks found")
                : String(localized: "\(progress.added) new tracks found"))
        }
        if progress.removed > 0 {
            changes.append(String(localized: "\(progress.removed) tracks removed"))
        }

        guard !changes.isEmpty else { return base }
        return base + " • " + changes.joined(separator: " • ")
    }

    private func processMusicFilesInBatches(
        musicFiles: [URL],
        folderId: Int64,
        artworkMap: [URL: Data],
        artworkPaths: [URL: URL] = [:],
        folderName: String,
        hardRefresh: Bool = false,
        existingTracksByPath: [String: Track],
        storedModDates: [String: Date]? = nil,
        scanState: ScanState,
        globalScanState: GlobalScanState? = nil
    ) async throws {
        let totalFiles = musicFiles.count
        let batchSize = 500
        let fileBatches = musicFiles.chunked(into: batchSize)

        for batch in fileBatches {
            let batchWithFolderId = batch.map { url in (url: url, folderId: folderId) }

            do {
                try await processBatch(
                    batchWithFolderId,
                    artworkMap: artworkMap,
                    artworkPaths: artworkPaths,
                    hardRefresh: hardRefresh,
                    existingTracksByPath: existingTracksByPath,
                    storedModDates: storedModDates,
                    scanState: scanState,
                    folderName: folderName,
                    totalFilesInFolder: totalFiles,
                    globalScanState: globalScanState
                )
            } catch {
                let failures = batch.map { (url: $0, error: error) }
                await scanState.addFailedFiles(failures)
                Logger.error("Failed to process batch in folder \(folderName): \(error)")
            }
        }
    }

    /// Finalize the scan - update metadata, detect duplicates, and report results
    private func finalizeScan(
        folderId: Int64,
        folder: Folder,
        scanState: ScanState
    ) async throws {
        // Update folder metadata
        try await updateFolderMetadata(folderId)
        
        // Get final counts
        let processedCount = await scanState.getProcessedCount()
        let failedFiles = await scanState.getFailedFiles()
        let skippedFiles = await scanState.getSkippedFiles()
        
        // Report failed files
        if !failedFiles.isEmpty {
            await MainActor.run {
                let message = failedFiles.count == 1
                    ? String(localized: "Failed to process 1 file in '\(folder.name)'")
                    : String(localized: "Failed to process \(failedFiles.count) files in '\(folder.name)'")
                NotificationManager.shared.addMessage(.warning, message)
            }
        }
        
        // Report skipped files
        if !skippedFiles.isEmpty {
            let extensionCounts = Dictionary(grouping: skippedFiles) { $0.extension }
                .mapValues { $0.count }
                .sorted { $0.value > $1.value }
            
            let topExtensions = extensionCounts.prefix(3)
                .map { ".\($0.key.uppercased()) (\($0.value))" }
                .joined(separator: ", ")
            
            await MainActor.run {
                let message = skippedFiles.count == 1
                    ? String(localized: "1 file skipped in '\(folder.name)' - unsupported format")
                    : String(localized: "\(skippedFiles.count) files skipped in '\(folder.name)' - unsupported formats: \(topExtensions)")
                NotificationManager.shared.addMessage(.warning, message)
            }
        }
        
        Logger.info(
            """
            Completed scanning folder \(folder.name): \(processedCount) processed, \
            \(failedFiles.count) failed, \(skippedFiles.count) skipped
            """
        )
    }
}
