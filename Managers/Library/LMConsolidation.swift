//
// LibraryManager class extension
//
// Consolidating the library: moves every track's file to where the filename template says it
// belongs. The track rows are kept and only their paths change, so play counts, ratings,
// favorites and playlists are unaffected.
//
// The work is done in batches, each its own unit:
//   1. compilations, one batch per album
//   2. everything else, one batch per album
//   3. empty folders are removed
// A batch is written to the journal (see `ConsolidationJournal`), its files are moved, the cover
// images go to every folder they went to, and then its database rows are updated in one
// transaction. Artist images follow after the last batch (`LMConsolidationArtistImages`). If
// the app stops in the middle, at most one batch is unfinished, and the journal tells
// `recoverInterruptedConsolidation()` how to finish it the next time the library loads.
//

import Foundation

extension LibraryManager {
    static let filenameTemplateKey = "consolidateFilenameTemplate"

    /// The template the user saved, or the default one.
    static var filenameTemplateSource: String {
        UserDefaults.standard.string(forKey: filenameTemplateKey) ?? FilenameTemplate.defaultSource
    }

    private struct PlannedMove {
        let trackId: Int64
        let source: URL
        let destination: URL
        /// The library folder the file belongs to afterwards.
        let folderId: Int64
        /// The library folder the file goes to.
        let root: URL
        let isCompilation: Bool
        /// Tracks with the same key are moved together.
        let batchKey: String
        let batchName: String

        func withDestination(_ destination: URL) -> PlannedMove {
            PlannedMove(
                trackId: trackId, source: source, destination: destination, folderId: folderId, root: root,
                isCompilation: isCompilation, batchKey: batchKey, batchName: batchName
            )
        }

        var journalMove: ConsolidationJournal.Move {
            ConsolidationJournal.Move(
                trackId: trackId, folderId: folderId, source: source.path, destination: destination.path
            )
        }
    }

    private struct Plan {
        var moves: [PlannedMove] = []
        var alreadyInPlace = 0
        var conflicts = 0
        var inUse = 0
        var unavailable = 0
        var cueFolder = 0
    }

    private struct Batch {
        let name: String
        let moves: [PlannedMove]
    }

    /// One change made to a cover or artist image, kept so that it can be undone.
    enum ArtStep {
        case moved(from: URL, to: URL)
        case copied(from: URL, to: URL)
        /// `file` was deleted because `twin` has the same content.
        case removed(file: URL, twin: URL)
    }

    private struct BatchResult {
        var moved: [PlannedMove] = []
        var art: [ArtStep] = []
        var failed = 0
    }

    // MARK: - Destinations

    /// The folders whose files are the person's own. A server's folder is a cache: a sync
    /// forgets files the server doesn't list, and cleanup or disconnecting deletes them.
    static func localFolders(_ folders: [Folder]) -> [Folder] {
        folders.filter { !RemoteTrackCache.contains($0.url) }
    }

    /// With several local folders, the one with the most tracks (the first added on a tie).
    static func consolidationTarget(among folders: [Folder]) -> Folder? {
        let local = localFolders(folders)
        guard local.count > 1 else { return nil }
        return local.max { ($0.trackCount, -($0.id ?? 0)) < ($1.trackCount, -($1.id ?? 0)) }
    }

    private static var serverTargetMessage: String {
        String(localized: "Files can't be moved into a server's folder")
    }

    // MARK: - Entry point

    /// - Parameter target: When set, every track is moved into this library folder, whichever
    ///   folder it came from. Otherwise each track stays in its own library folder.
    @MainActor
    func consolidateLibrary(into target: Folder? = nil) async {
        guard !isConsolidating, !isScanning, !isGeneratingReplayGain else { return }
        if let target, RemoteTrackCache.contains(target.url) {
            NotificationManager.shared.addMessage(.error, Self.serverTargetMessage)
            return
        }

        let template: FilenameTemplate
        do {
            template = try FilenameTemplate(Self.filenameTemplateSource)
        } catch {
            NotificationManager.shared.addMessage(.error, String(localized: "The filename template is invalid"))
            return
        }

        isConsolidating = true
        consolidationStatus = String(localized: "Preparing files…")
        NotificationManager.shared.startActivity(String(localized: "Consolidating library…"))
        defer {
            isConsolidating = false
            consolidationStatus = ""
            NotificationManager.shared.stopActivity()
        }

        // Without a log there would be no way back, so nothing is moved.
        guard let journal = ConsolidationJournal.create(template: template.source) else {
            NotificationManager.shared.addMessage(
                .error, String(localized: "Couldn't create the log file; no files were moved")
            )
            return
        }
        defer { journal.finish() }
        Logger.info("Consolidating the library, log: \(journal.url.path)")

        // Stop playing and empty the queue, as a person would before moving files by hand. The
        // queue comes back, with the new locations, when this function ends.
        let suspendedPlayback = AppCoordinator.shared?.suspendPlayback()
        defer {
            if let suspendedPlayback { AppCoordinator.shared?.resumePlayback(suspendedPlayback) }
        }

        let records: [ConsolidationRecord]
        let cueFolders: Set<String>
        do {
            records = try await databaseManager.consolidationRecords()
            cueFolders = try await databaseManager.consolidationExclusions().cueFolders
        } catch {
            Logger.error("Failed to read tracks for consolidation: \(error)")
            NotificationManager.shared.addMessage(.error, String(localized: "Couldn't consolidate the library"))
            lastConsolidationOutcome = LibraryRefreshOutcome(hadErrors: true)
            return
        }

        var roots: [Int64: URL] = [:]
        for folder in folders {
            if let id = folder.id { roots[id] = folder.url.standardizedFileURL }
        }
        var targetRoot: (id: Int64, url: URL)?
        if let id = target?.id, let url = roots[id] { targetRoot = (id, url) }
        let tracksInUse = idsOfTracksInUse()
        journal.libraryFolders(roots)

        let plan = await Task.detached(priority: .userInitiated) {
            Self.planMoves(
                records: records, roots: roots, target: targetRoot, template: template,
                tracksInUse: tracksInUse, cueFolders: cueFolders, journal: journal
            )
        }.value

        let totalMoves = plan.moves.count
        consolidationStatus = String(localized: "0 of \(totalMoves) files")
        let progressThrottle = ProgressThrottle()
        let batches = Self.makeBatches(plan.moves)

        var committed: [PlannedMove] = []
        var failed = 0
        var aborted = false
        for (index, batch) in batches.enumerated() {
            let number = index + 1
            let done = committed.count + failed
            let result = await Task.detached(priority: .userInitiated) {
                Self.moveBatch(
                    batch, number: number, journal: journal,
                    progress: (done: done, total: totalMoves)
                ) { [weak self] current, total in
                        guard progressThrottle.shouldFire() else { return }
                        Task { @MainActor in
                            self?.consolidationStatus = String(localized: "\(current) of \(total) files")
                        }
                }
            }.value
            failed += result.failed

            do {
                try await databaseManager.applyRelocatedPaths(result.moved.map(\.journalMove))
            } catch {
                // The files must stay where the library says they are.
                Logger.error("Failed to record batch \(number) '\(batch.name)', moving its files back: \(error)")
                await Task.detached(priority: .userInitiated) {
                    Self.revert(result, number: number, journal: journal)
                }.value
                aborted = true
                break
            }
            journal.commit(batch: number)
            committed += result.moved
            consolidationStatus = String(localized: "\(committed.count + failed) of \(totalMoves) files")
        }

        // Also after an abort: the batches committed before it stay moved. Before the empty
        // folders are removed, as an artist image may be all that is left in one.
        await relocateArtistImages(after: committed, libraryFolders: Array(roots.values), journal: journal)

        if !aborted {
            let rootURLs = Array(roots.values)
            let moved = committed
            await Task.detached(priority: .utility) {
                Self.removeEmptyFolders(after: moved, libraryFolders: rootURLs, journal: journal)
            }.value
        }

        if !committed.isEmpty { await refreshAfterConsolidation() }
        report(plan: plan, moved: committed.count, failed: failed, aborted: aborted)

        let summary = "moved \(committed.count) files in \(batches.count) batches, "
            + "\(plan.alreadyInPlace) already in place, \(plan.conflicts) skipped (name taken), "
            + "\(plan.inUse) skipped (in use), \(plan.unavailable) skipped (not found), "
            + "\(plan.cueFolder) skipped (CUE folder), \(failed) failed"
        journal.note("Finished: " + summary)
        if aborted {
            Logger.error("Consolidation stopped early: \(summary), log: \(journal.url.path)")
        } else {
            Logger.info("Consolidation finished: \(summary), log: \(journal.url.path)")
        }
        lastConsolidationOutcome = LibraryRefreshOutcome(hadErrors: aborted || failed > 0)
    }

    private func relocateArtistImages(
        after moves: [PlannedMove], libraryFolders: [URL], journal: ConsolidationJournal
    ) async {
        guard !moves.isEmpty else { return }
        do {
            let names = try await databaseManager.artistNames(forTrackIds: moves.map(\.trackId))
            let imageMoves = moves.map {
                ArtistImageMove(
                    source: $0.source, destination: $0.destination, root: $0.root, artists: names[$0.trackId] ?? []
                )
            }
            let relocated = await Task.detached(priority: .userInitiated) {
                Self.carryArtistImages(imageMoves, libraryFolders: libraryFolders, journal: journal)
            }.value
            try await databaseManager.relocateArtistFolderImages(relocated)
        } catch {
            Logger.error("Failed to carry artist images along: \(error)")
        }
    }

    // MARK: - Preview

    struct ConsolidationPreview {
        struct Row: Identifiable {
            let id: Int
            /// Relative to the library folder the file is in.
            let source: String
            /// Relative to the library folder the file goes to.
            let destination: String
        }

        struct Pair {
            let source: String
            let destination: String
        }

        /// How many rows the table shows; a library can have hundreds of thousands of files.
        static let rowLimit = 1000

        /// The first `rowLimit` rows.
        var rows: [Row] = []
        /// How many moves the rows leave out.
        var hiddenMoveCount = 0
        /// Every move with absolute paths, for exporting.
        var allMoves: [Pair] = []
        var moveCount = 0
        var alreadyInPlace = 0
        var conflicts = 0
        var inUse = 0
        var unavailable = 0
        /// Moves skipped because the new folder has a CUE sheet.
        var cueFolder = 0
        /// CUE and server tracks, which consolidation doesn't move.
        var leftAlone = 0
        /// Set when the template can't be used; nothing else is filled in then.
        var templateError: String?
    }

    /// What `consolidateLibrary(into:)` would do right now, in the order it would do it. Touches nothing.
    @MainActor
    func consolidationPreview(into target: Folder?) async -> ConsolidationPreview {
        let template: FilenameTemplate
        do {
            template = try FilenameTemplate(Self.filenameTemplateSource)
        } catch {
            return ConsolidationPreview(templateError: error.localizedDescription)
        }

        if let target, RemoteTrackCache.contains(target.url) {
            return ConsolidationPreview(templateError: Self.serverTargetMessage)
        }

        guard let records = try? await databaseManager.consolidationRecords(),
              let exclusions = try? await databaseManager.consolidationExclusions() else {
            return ConsolidationPreview(templateError: String(localized: "Couldn't read the library"))
        }

        var roots: [Int64: URL] = [:]
        for folder in folders {
            if let id = folder.id { roots[id] = folder.url.standardizedFileURL }
        }
        var targetRoot: (id: Int64, url: URL)?
        if let id = target?.id, let url = roots[id] { targetRoot = (id, url) }
        // The run stops playback and empties the queue first, so nothing is in use.
        let tracksInUse = Set<Int64>()

        return await Task.detached(priority: .userInitiated) {
            let plan = Self.planMoves(
                records: records, roots: roots, target: targetRoot, template: template,
                tracksInUse: tracksInUse, cueFolders: exclusions.cueFolders, journal: nil
            )
            var preview = ConsolidationPreview(
                moveCount: plan.moves.count, alreadyInPlace: plan.alreadyInPlace, conflicts: plan.conflicts,
                inUse: plan.inUse, unavailable: plan.unavailable
            )
            preview.cueFolder = plan.cueFolder
            preview.leftAlone = exclusions.leftAlone
            let ordered = Self.makeBatches(plan.moves).flatMap(\.moves)
            let shown = Self.previewRows(for: ordered, roots: roots, limit: ConsolidationPreview.rowLimit)
            preview.rows = shown.rows
            preview.hiddenMoveCount = ordered.count - shown.moves
            preview.allMoves = ordered.map { ConsolidationPreview.Pair(source: $0.source.path, destination: $0.destination.path) }
            return preview
        }.value
    }

    /// One row per move, relative to the library folders.
    nonisolated private static func previewRows(
        for moves: [PlannedMove], roots: [Int64: URL], limit: Int
    ) -> (rows: [ConsolidationPreview.Row], moves: Int) {
        func relative(_ url: URL, to root: URL?) -> String {
            guard let root, url.path.hasPrefix(root.path + "/") else {
                return (url.path as NSString).abbreviatingWithTildeInPath
            }
            return String(url.path.dropFirst(root.path.count + 1))
        }

        var rows: [ConsolidationPreview.Row] = []
        for move in moves.prefix(limit) {
            guard let destinationRoot = roots[move.folderId] else { continue }
            // The source is shown against the library folder it is in, unless it is outside all of them.
            let sourceRoot = roots.values.first { move.source.path.hasPrefix($0.path + "/") }
            rows.append(.init(
                id: rows.count,
                source: relative(move.source, to: sourceRoot),
                destination: relative(move.destination, to: destinationRoot)
            ))
        }
        return (rows, rows.count)
    }

    // MARK: - Recovery

    /// Finishes what an interrupted consolidation left behind: for the batch that was moving
    /// when the app stopped, files that arrived get their database rows updated. Runs when the
    /// library loads, before any scan could mistake the moved files for new ones.
    func recoverInterruptedConsolidation() {
        guard !isConsolidating else { return }
        let fileManager = FileManager.default
        for log in ConsolidationJournal.unfinishedLogs() {
            guard let text = try? String(contentsOf: log, encoding: .utf8) else { continue }
            let unfinished = ConsolidationJournal.parse(text)
            let arrived = unfinished.openBatchMoves.filter {
                fileManager.fileExists(atPath: $0.destination) && !fileManager.fileExists(atPath: $0.source)
            }
            let verifier = DestinationFolderResolver()
            let recorded = arrived.map { move -> ConsolidationJournal.Move in
                guard let root = unfinished.roots[move.folderId] else { return move }
                return ConsolidationJournal.Move(
                    trackId: move.trackId, folderId: move.folderId, source: move.source,
                    destination: verifier.onDiskPath(move.destination, below: root)
                )
            }
            do {
                try databaseManager.applyRelocatedPathsSync(recorded)
            } catch {
                // Left unfinished, so the next launch tries again.
                Logger.error("Failed to recover the interrupted consolidation \(log.lastPathComponent): \(error)")
                continue
            }
            let batch = unfinished.openBatch.map { String($0) } ?? "none"
            ConsolidationJournal.close(log, note: "Recovered at launch: batch \(batch), \(arrived.count) moves recorded")
            guard unfinished.openBatch != nil else { continue }
            Logger.info("Recovered an interrupted consolidation (\(arrived.count) files), log: \(log.path)")
            NotificationManager.shared.addMessage(
                .info,
                String(localized: "Finished an interrupted library consolidation (\(arrived.count) files)")
            )
        }
    }

    // MARK: - Planning

    /// Tracks being played or waiting in the queue keep their files: the playback engine
    /// holds their locations.
    @MainActor
    private func idsOfTracksInUse() -> Set<Int64> {
        guard let playlistManager = AppCoordinator.shared?.playlistManager else { return [] }
        var ids = Set(playlistManager.currentQueue.compactMap(\.trackId))
        if let current = playlistManager.audioPlayer?.currentTrack?.trackId { ids.insert(current) }
        return ids
    }

    nonisolated private static func planMoves(
        records: [ConsolidationRecord],
        roots: [Int64: URL],
        target: (id: Int64, url: URL)?,
        template: FilenameTemplate,
        tracksInUse: Set<Int64>,
        cueFolders: Set<String>,
        journal: ConsolidationJournal?
    ) -> Plan {
        var plan = Plan()
        let consensus = FilenameTagValues.albumConsensus(of: records.map(\.tags))
        let folderResolver = DestinationFolderResolver()
        // Volumes are usually case-insensitive, so "A.mp3" and "a.mp3" are the same place.
        // Current locations stay taken even when their file is moving away: batches run in
        // another order than this loop, and no two rows may share a path at any moment.
        var occupied = Set(records.map { $0.path.lowercased() })

        for record in records.sorted(by: { $0.path < $1.path }) {
            let destinationFolderId = target?.id ?? record.folderId
            // Files of a folder on a disconnected volume must not be recreated elsewhere.
            guard let root = target?.url ?? roots[record.folderId],
                  roots[record.folderId] != nil,
                  FileManager.default.fileExists(atPath: record.path) else {
                journal?.skipped("UNAVAILABLE", path: record.path)
                plan.unavailable += 1
                continue
            }
            if tracksInUse.contains(record.trackId) {
                journal?.skipped("IN-USE", path: record.path)
                plan.inUse += 1
                continue
            }

            let source = URL(fileURLWithPath: record.path)
            // An album is one folder even when its tracks spell the title differently or only some
            // of them carry the year.
            var tags = record.tags.lookup(fileStem: source.deletingPathExtension().lastPathComponent)
            if let key = record.tags.albumKey, let albumConsensus = consensus[key] {
                albumConsensus.apply(to: &tags)
            }
            let relativePath = folderResolver.resolve(
                template.relativePath(tags: tags, originalURL: source), below: root
            )
            let destination = URL(fileURLWithPath: (root.path as NSString).appendingPathComponent(relativePath))

            if destination.path == source.path {
                plan.alreadyInPlace += 1
                continue
            }

            // A scan hides disc-image formats next to a CUE sheet, so the track would vanish.
            let destinationFolder = destination.standardizedFileURL.deletingLastPathComponent().path.lowercased()
            if CuePlanner.discImageExtensions.contains(destination.pathExtension.lowercased()),
               cueFolders.contains(destinationFolder) {
                journal?.skipped("CUE-FOLDER", path: record.path)
                plan.cueFolder += 1
                continue
            }

            let destinationKey = destination.path.lowercased()
            let isCaseOnlyChange = destinationKey == source.path.lowercased()
            if !isCaseOnlyChange,
               occupied.contains(destinationKey) || FileManager.default.fileExists(atPath: destination.path) {
                Logger.warning("Not moving \(source.path): \(destination.path) is taken")
                journal?.skipped("CONFLICT", path: record.path)
                plan.conflicts += 1
                continue
            }
            occupied.insert(destinationKey)

            let batch = batchIdentity(tags: tags, folderId: destinationFolderId, source: source)
            plan.moves.append(PlannedMove(
                trackId: record.trackId,
                source: source,
                destination: destination,
                folderId: destinationFolderId,
                root: root,
                isCompilation: batch.isCompilation,
                batchKey: batch.key,
                batchName: batch.name
            ))
        }
        return plan
    }

    /// Compilations are batched by album alone, other tracks by album artist and album. Tracks
    /// without an album are batched by the folder they are in.
    nonisolated private static func batchIdentity(
        tags: [String: String], folderId: Int64, source: URL
    ) -> (key: String, name: String, isCompilation: Bool) {
        let albumArtist = tags["album artist"]
        let isCompilation = tags["compilation"] != nil
            || ["various artists", "compilations"].contains(albumArtist?.lowercased() ?? "")
        let folder = source.deletingLastPathComponent().path

        guard let album = tags["album"] else {
            return ("d|\(folderId)|\(folder)", folder, isCompilation)
        }
        if isCompilation {
            return ("c|\(folderId)|\(album.lowercased())", album, true)
        }
        let artist = albumArtist ?? tags["artist"] ?? ""
        return ("a|\(folderId)|\(artist.lowercased())|\(album.lowercased())", "\(artist) – \(album)", false)
    }

    /// Compilations first, then everything else; one batch per album in a stable order.
    nonisolated private static func makeBatches(_ moves: [PlannedMove]) -> [Batch] {
        let grouped = Dictionary(grouping: moves, by: \.batchKey)
        func batches(compilations: Bool) -> [Batch] {
            grouped
                .filter { $0.value[0].isCompilation == compilations }
                .sorted { $0.key < $1.key }
                .map { Batch(name: $0.value[0].batchName, moves: $0.value.sorted { $0.source.path < $1.source.path }) }
        }
        return batches(compilations: true) + batches(compilations: false)
    }

    // MARK: - Moving files

    /// Lets the progress text update a few times a second rather than once per file.
    private final class ProgressThrottle: @unchecked Sendable {
        private let lock = NSLock()
        private var last = Date.distantPast

        func shouldFire() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            let now = Date()
            guard now.timeIntervalSince(last) >= 0.2 else { return false }
            last = now
            return true
        }
    }

    /// Journals a batch, then moves its files and takes the cover images along.
    nonisolated private static func moveBatch(
        _ batch: Batch,
        number: Int,
        journal: ConsolidationJournal,
        progress: (done: Int, total: Int),
        onProgress: @Sendable (_ current: Int, _ total: Int) -> Void
    ) -> BatchResult {
        let fileManager = FileManager.default
        var result = BatchResult()
        journal.begin(batch: number, name: batch.name, moves: batch.moves.map(\.journalMove))

        for move in batch.moves {
            do {
                try fileManager.createDirectory(
                    at: move.destination.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try moveFile(from: move.source, to: move.destination)
                result.moved.append(move)
            } catch {
                Logger.error("Failed to move \(move.source.path) to \(move.destination.path): \(error)")
                journal.note("FAILED \(move.source.path): \(error.localizedDescription)")
                result.failed += 1
            }
            let current = progress.done + result.moved.count + result.failed
            NotificationManager.shared.updateActivityProgress(
                current: current,
                total: progress.total,
                detail: batch.name
            )
            onProgress(current, progress.total)
        }

        // Record the files where they really are, spelled as the filesystem has them.
        let verifier = DestinationFolderResolver()
        result.moved = result.moved.map { move -> PlannedMove in
            let actual = verifier.onDiskPath(move.destination.path, below: move.root.path)
            guard actual != move.destination.path else { return move }
            journal.note("SPELLING \(move.destination.path) -> \(actual)")
            return move.withDestination(URL(fileURLWithPath: actual))
        }

        let audioExtensions = Set(AudioFormat.supportedExtensions.map { $0.lowercased() })
        let bySource = Dictionary(grouping: result.moved) { $0.source.deletingLastPathComponent().path }
        for (folderPath, moves) in bySource.sorted(by: { $0.key < $1.key }) {
            // A rename within the folder, or of its capitalization, takes the cover nowhere.
            let targets = Set(moves.map { $0.destination.deletingLastPathComponent().path })
                .filter { $0.lowercased() != folderPath.lowercased() }
                .sorted()
            guard !targets.isEmpty else { continue }
            let folder = URL(fileURLWithPath: folderPath)
            // The originals go once no audio is left anywhere in the folder, subfolders
            // (scans, extra discs) included. A later batch may be the one that empties it.
            result.art += carryArt(
                AlbumArtFormat.coverFilesAndBackups(in: folder),
                as: .cover,
                to: targets.map { URL(fileURLWithPath: $0) },
                removingOriginals: !containsAudio(in: folder, extensions: audioExtensions),
                journal: journal
            )
        }
        return result
    }

    // MARK: - Cover and artist images

    /// What sets one kind of image apart when two of them meet in a folder.
    struct ArtKind: Sendable {
        /// The images of this kind in a folder, renamed older ones included.
        let files: @Sendable (URL) -> [URL]
        let isBackup: @Sendable (URL) -> Bool
        /// An older image is renamed to `<backupStem>_<N>`.
        let backupStem: String

        static let cover = ArtKind(
            files: { AlbumArtFormat.coverFilesAndBackups(in: $0) },
            isBackup: { AlbumArtFormat.isBackup($0) },
            backupStem: "cover"
        )
    }

    /// Puts each of `images` into every folder of `targets`. With `removingOriginals` it is
    /// also taken out of its folder, but only once every target has it.
    nonisolated static func carryArt(
        _ images: [URL], as kind: ArtKind, to targets: [URL], removingOriginals: Bool, journal: ConsolidationJournal
    ) -> [ArtStep] {
        let fileManager = FileManager.default
        var steps: [ArtStep] = []
        for cover in images {
            var delivered = true
            var held: URL?
            for (index, target) in targets.enumerated() {
                // The last target can take the file itself instead of a copy.
                let move = removingOriginals && delivered && index == targets.count - 1
                do {
                    held = try placeArt(cover, as: kind, in: target, move: move, steps: &steps, journal: journal)
                } catch {
                    Logger.error("Failed to put \(cover.path) into \(target.path): \(error)")
                    journal.note("FAILED \(cover.path): \(error.localizedDescription)")
                    delivered = false
                }
            }
            // Still there if the last target already had the same image.
            guard removingOriginals, delivered, let twin = held, fileManager.fileExists(atPath: cover.path),
                  (try? fileManager.removeItem(at: cover)) != nil else { continue }
            journal.removedArt(cover.path, sameAs: twin.path)
            steps.append(.removed(file: cover, twin: twin))
        }
        return steps
    }

    /// Makes `folder` hold the image in `cover`. Of two different images with one name, the newer
    /// keeps the name and the older is renamed with a number. An image already there isn't added again.
    /// - Returns: The file in `folder` that has the image.
    nonisolated private static func placeArt(
        _ cover: URL, as kind: ArtKind, in folder: URL, move: Bool,
        steps: inout [ArtStep], journal: ConsolidationJournal
    ) throws -> URL {
        let fileManager = FileManager.default
        let name = cover.lastPathComponent
        let existing = kind.files(folder)
        let occupant = existing.first { $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }
        let isBackup = kind.isBackup(cover)
        let takesName = !isBackup && occupant.map { modificationDate(cover) > modificationDate($0) } == true

        // An image that is about to take the name is only a duplicate of the one holding it.
        let twin = existing.first { file in
            (file == occupant || (!takesName && (isBackup || kind.isBackup(file))))
                && fileManager.contentsEqual(atPath: cover.path, andPath: file.path)
        }
        if let twin { return twin }

        var destination = folder.appendingPathComponent(name)
        if let occupant {
            if takesName {
                let backup = freeBackupURL(in: folder, stem: kind.backupStem, extension: occupant.pathExtension)
                try fileManager.moveItem(at: occupant, to: backup)
                journal.movedArt(from: occupant.path, to: backup.path)
                steps.append(.moved(from: occupant, to: backup))
            } else {
                destination = freeBackupURL(in: folder, stem: kind.backupStem, extension: cover.pathExtension)
            }
        }

        if move {
            try fileManager.moveItem(at: cover, to: destination)
            journal.movedArt(from: cover.path, to: destination.path)
            steps.append(.moved(from: cover, to: destination))
        } else {
            // A copy keeps the modification date, so later comparisons still hold.
            try fileManager.copyItem(at: cover, to: destination)
            journal.copiedArt(from: cover.path, to: destination.path)
            steps.append(.copied(from: cover, to: destination))
        }
        return destination
    }

    nonisolated private static func freeBackupURL(in folder: URL, stem: String, extension fileExtension: String) -> URL {
        var number = 1
        while true {
            let url = folder.appendingPathComponent("\(stem)_\(number).\(fileExtension)")
            if !FileManager.default.fileExists(atPath: url.path) { return url }
            number += 1
        }
    }

    nonisolated private static func modificationDate(_ url: URL) -> Date {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.modificationDate] as? Date ?? .distantPast
    }

    nonisolated private static func containsAudio(in folder: URL, extensions: Set<String>) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return false }
        for case let url as URL in enumerator where extensions.contains(url.pathExtension.lowercased()) {
            return true
        }
        return false
    }

    nonisolated private static func revert(_ result: BatchResult, number: Int, journal: ConsolidationJournal) {
        // Newest step first, so a twin is still there when its duplicate is copied back.
        for step in result.art.reversed() {
            switch step {
            case let .moved(from, to): try? moveFile(from: to, to: from)
            case let .copied(_, to): try? FileManager.default.removeItem(at: to)
            case let .removed(file, twin): try? FileManager.default.copyItem(at: twin, to: file)
            }
        }
        for move in result.moved.reversed() {
            do {
                try moveFile(from: move.destination, to: move.source)
            } catch {
                Logger.error("Failed to move \(move.destination.path) back to \(move.source.path): \(error)")
                journal.note("REVERT FAILED \(move.destination.path)")
            }
        }
        journal.revert(batch: number)
    }

    nonisolated private static func moveFile(from source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        guard source.path != destination.path, source.path.lowercased() == destination.path.lowercased() else {
            try fileManager.moveItem(at: source, to: destination)
            return
        }
        // Only the capitalization changes, which a case-insensitive volume refuses as a direct move.
        let temporary = source.deletingLastPathComponent().appendingPathComponent(".aelita-\(UUID().uuidString)")
        try fileManager.moveItem(at: source, to: temporary)
        do {
            try fileManager.moveItem(at: temporary, to: destination)
        } catch {
            try? fileManager.moveItem(at: temporary, to: source)
            throw error
        }
    }

    // MARK: - Tidying up

    /// Removes folders the moves emptied, never the library folders themselves.
    nonisolated private static func removeEmptyFolders(
        after moves: [PlannedMove], libraryFolders: [URL], journal: ConsolidationJournal
    ) {
        let fileManager = FileManager.default
        let libraryPaths = libraryFolders.map { $0.standardizedFileURL.path }
        // Deepest first, so a parent is looked at after its children are gone.
        let folders = Set(moves.map { $0.source.deletingLastPathComponent().standardizedFileURL.path })
            .sorted { $0.count > $1.count }

        for folder in folders {
            var current = URL(fileURLWithPath: folder)
            while libraryPaths.contains(where: { current.path.hasPrefix($0 + "/") }) {
                guard let items = try? fileManager.contentsOfDirectory(at: current, includingPropertiesForKeys: nil),
                      items.allSatisfy({ $0.lastPathComponent == ".DS_Store" }) else { break }
                for item in items { try? fileManager.removeItem(at: item) }
                guard (try? fileManager.removeItem(at: current)) != nil else { break }
                journal.removedFolder(current.path)
                current = current.deletingLastPathComponent()
            }
        }
    }

    // MARK: - After the move

    @MainActor
    private func refreshAfterConsolidation() async {
        // Lists and views hold copies of the tracks with their old locations.
        scheduleLibraryReload(delay: 0)
        NotificationCenter.default.post(name: .libraryDataDidChange, object: nil)

        if let playlistManager = AppCoordinator.shared?.playlistManager {
            let loaded = playlistManager.playlists.filter {
                !$0.tracks.isEmpty && ($0.type == .regular || $0.type == .smart)
            }
            for playlist in loaded { playlistManager.reloadPlaylistTracks(id: playlist.id) }
        }

        await reresolveStickyDiscoverSections()
        await reloadDiscoverRecentlyPlayed()
    }

    @MainActor
    private func report(plan: Plan, moved: Int, failed: Int, aborted: Bool) {
        if aborted {
            NotificationManager.shared.addMessage(
                .error,
                String(localized: "Consolidation stopped because the library database couldn't be updated; the last album was put back")
            )
        }
        if moved > 0 {
            let message = moved == 1
                ? String(localized: "Moved 1 file")
                : String(localized: "Moved \(moved) files")
            NotificationManager.shared.addMessage(.info, message)
        } else if !aborted, failed == 0, plan.conflicts == 0, plan.inUse == 0,
                  plan.cueFolder == 0 {
            NotificationManager.shared.addMessage(.info, String(localized: "The library is already consolidated"))
        }

        if plan.conflicts > 0 {
            NotificationManager.shared.addMessage(
                .warning,
                String(localized: "Skipped \(plan.conflicts) files because a file with the new name already exists")
            )
        }
        if plan.cueFolder > 0 {
            NotificationManager.shared.addMessage(
                .warning,
                String(localized: "Skipped \(plan.cueFolder) files whose new folder has a CUE sheet")
            )
        }
        if plan.unavailable > 0 {
            NotificationManager.shared.addMessage(
                .warning,
                String(localized: "Skipped \(plan.unavailable) files that couldn't be found")
            )
        }
        if plan.inUse > 0 {
            NotificationManager.shared.addMessage(
                .warning,
                String(localized: "Skipped \(plan.inUse) files that are playing or in the queue; clear the queue and consolidate again")
            )
        }
        if failed > 0 {
            NotificationManager.shared.addMessage(.error, String(localized: "Couldn't move \(failed) files"))
        }
    }
}
