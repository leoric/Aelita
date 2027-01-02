//
// MetadataSyncService
//
// The single mediator between audio files and the database. Statistics changes and tag
// edits go through it, and it is the only code that writes to files. Being an actor, two
// writes can never overlap.
//
// For statistics it remembers what each file last held (`track_file_sync`), which tells
// apart "the file was changed elsewhere" from "the library was changed here". A write that
// fails, or that is made while writing is turned off, stays pending and is retried.
//

import Foundation
import GRDB

actor MetadataSyncService {
    static let writeKey = "writeStatsToFiles"
    static let policyKey = "statsConflictPolicy"

    let dbQueue: any DatabaseWriter

    private let defaults: UserDefaults

    init(dbQueue: any DatabaseWriter, defaults: UserDefaults = .standard) {
        self.dbQueue = dbQueue
        self.defaults = defaults
    }

    private var isWritingEnabled: Bool {
        defaults.object(forKey: Self.writeKey) as? Bool ?? true
    }

    private var policy: ConflictPolicy {
        defaults.string(forKey: Self.policyKey).flatMap(ConflictPolicy.init) ?? .library
    }

    // MARK: - Statistics

    /// Records a change made in the app. Returns once the database is up to date; the
    /// file is written afterwards.
    @discardableResult
    func change(_ change: StatsChange, trackId: Int64) throws -> LibraryStats? {
        let stats = try sync(trackId, change: change, mayWrite: false)
        scheduledWrites += 1
        Task {
            self.flush([trackId])
            self.scheduledWrites -= 1
        }
        return stats
    }

    private var scheduledWrites = 0

    /// Returns once every file write scheduled by `change` has run.
    func finishScheduledWrites() async {
        while scheduledWrites > 0 {
            await Task.yield()
        }
    }

    /// Compares the files just scanned with the library.
    func reconcile(urls: [URL]) {
        guard !urls.isEmpty else { return }
        var ids: [Int64] = []
        for paths in urls.map(\.path).chunked(into: Self.batchSize) {
            let found = try? dbQueue.read { db in
                try Int64.fetchAll(
                    db,
                    sql: "SELECT id FROM tracks WHERE path IN (\(Self.placeholders(paths.count)))",
                    arguments: StatementArguments(paths)
                )
            }
            ids.append(contentsOf: found ?? [])
        }
        flush(ids)
    }

    /// Writes everything still waiting to reach its file.
    func flushPending() {
        guard isWritingEnabled else { return }
        let ids = try? dbQueue.read { db in
            try Int64.fetchAll(db, sql: "SELECT track_id FROM track_file_sync WHERE pending")
        }
        flush(ids ?? [])
        let trimIds = try? dbQueue.read { db in
            try Int64.fetchAll(db, sql: "SELECT id FROM tracks WHERE trim_pending")
        }
        flushTrims(trimIds ?? [])
    }

    // MARK: - Force write

    struct ForceWriteResult {
        /// Files that were rewritten.
        var written = 0
        /// Tracks whose format can't be written.
        var skipped = 0
        var failed = 0
        /// Tracks whose library statistics were brought up to date from their files.
        var changedIds: [Int64] = []
        /// Cover files or tags written.
        var artworkWritten = 0
        /// Folders or tracks whose existing artwork stayed.
        var artworkKept = 0
        /// Tracks whose format can't hold a cover written here.
        var artworkSkipped = 0
        var artworkFailed = 0
        /// Folders holding tracks with different covers.
        var mixedFolders = 0
    }

    private var isForceWriting = false

    /// Writes what `options` selects into the files, also while automatic writing is
    /// turned off. The library's rating and favorite replace the file's. A higher play count
    /// or a later last played date in a file is kept there and taken over into the library.
    /// Returns `nil` if a run is already under way.
    func forceWriteStats(
        options: MetadataCopyOptions = MetadataCopyOptions(),
        progress: @Sendable (_ current: Int, _ total: Int) -> Void = { _, _ in }
    ) async throws -> ForceWriteResult? {
        guard !isForceWriting else { return nil }
        isForceWriting = true
        defer { isForceWriting = false }

        let start = Date()
        var result = ForceWriteResult()
        let ids = options.copiesStats ? try idsWithStats() : []
        // Listed before any write, while the files' dates still match the last scan.
        var jobs: [ArtworkCopyJob] = []
        if options.artwork {
            (jobs, result.mixedFolders) = try artworkJobs(for: options.destination)
        }
        let total = ids.count + jobs.count
        Logger.info("Copying metadata to files: statistics of \(ids.count) tracks, \(jobs.count) covers...")

        var done = 0
        var lastReport = Date.distantPast
        func report() {
            // Every report redraws views, so not one per file.
            if done == total || Date().timeIntervalSince(lastReport) >= 0.1 {
                lastReport = Date()
                progress(done, total)
            }
        }
        progress(0, total)
        for trackId in ids {
            do {
                try forceWrite(trackId, options: options, into: &result)
            } catch {
                Logger.error("Failed to write statistics of track \(trackId): \(error)")
                result.failed += 1
            }
            done += 1
            report()
            // Lets ratings and play counts made meanwhile in between two files.
            await Task.yield()
        }
        for job in jobs {
            do {
                switch options.destination {
                case .albumFolder:
                    if try await writeFolderCover(job, overwrite: options.overwriteArtwork) {
                        result.artworkWritten += 1
                    } else {
                        result.artworkKept += 1
                    }
                case .trackTags:
                    switch try await writeTagCover(job, overwrite: options.overwriteArtwork) {
                    case .written: result.artworkWritten += 1
                    case .kept: result.artworkKept += 1
                    case .unsupported: result.artworkSkipped += 1
                    }
                }
            } catch {
                Logger.error("Failed to copy artwork of \(job.source.lastPathComponent): \(error)")
                result.artworkFailed += 1
            }
            done += 1
            report()
            await Task.yield()
        }
        let duration = String(format: "%.1f", Date().timeIntervalSince(start))
        Logger.info(
            "Copied metadata in \(duration) s: \(result.written) files updated, \(result.skipped) skipped, "
                + "\(result.failed) failed, \(result.changedIds.count) library entries updated from files, "
                + "\(result.artworkWritten) covers written, \(result.artworkFailed) failed"
        )
        return result
    }

    /// Tracks the library has something to write for, including a cleared rating that
    /// has not reached its file yet.
    private func idsWithStats() throws -> [Int64] {
        try dbQueue.read { db in
            try Int64.fetchAll(
                db,
                sql: """
                    SELECT t.id FROM tracks t
                    LEFT JOIN track_file_sync s ON s.track_id = t.id
                    WHERE t.rating > 0 OR t.play_count > 0 OR t.last_played_date IS NOT NULL OR t.is_favorite OR s.pending
                    """
            )
        }
    }

    private func forceWrite(
        _ trackId: Int64,
        options: MetadataCopyOptions,
        into result: inout ForceWriteResult
    ) throws {
        guard let record = try load(trackId) else { return }
        guard TagWriter.supports(url: record.url) else {
            result.skipped += 1
            return
        }

        let file: TrackStats
        do {
            file = try TagWriter.loadStats(from: record.url)
        } catch {
            // Try again with the other pending writes.
            try store(trackId, stats: record.library, base: record.base, pending: true)
            throw error
        }

        var stats = StatsReconciler.merge(library: record.library, base: record.base, file: file, policy: policy)
        // The library wins. An unrated or unmarked track takes over the file's rating or
        // favorite, unless it was cleared here.
        let libraryFirst = StatsReconciler.merge(
            library: record.library, base: record.base, file: file, policy: .library
        )
        stats.rating = record.library.rating > 0 ? record.library.rating : libraryFirst.rating
        stats.isFavorite = record.library.isFavorite || libraryFirst.isFavorite

        // What wasn't selected stays as it is, in the library and in what is known of the file,
        // so that the normal sync still sees it. Favorites go with the rating.
        if !options.rating {
            stats.rating = record.library.rating
            stats.isFavorite = record.library.isFavorite
        }
        if !options.playStats {
            stats.playCount = record.library.playCount
            stats.lastPlayed = record.library.lastPlayed
        }
        func kept(_ observed: TrackStats) -> TrackStats {
            var base = observed
            if !options.rating {
                base.rating = record.base.rating
                base.isFavorite = record.base.isFavorite
            }
            if !options.playStats {
                base.playCount = record.base.playCount
                base.lastPlayed = record.base.lastPlayed
            }
            return base
        }
        let stillPending = record.pending && !(options.rating && options.playStats)

        var differences = StatsReconciler.differences(from: file, to: stats)
        if !options.rating {
            differences.rating = nil
            differences.isFavorite = nil
        }
        if !options.playStats {
            differences.playCount = nil
            differences.lastPlayed = nil
        }
        let needsWrite = differences.rating != nil || differences.playCount != nil
            || differences.lastPlayed != nil || differences.isFavorite != nil

        try store(
            trackId,
            stats: stats,
            base: kept(Self.observed(file, fallback: record.base)),
            pending: needsWrite || stillPending
        )
        if stats != record.library { result.changedIds.append(trackId) }
        guard needsWrite else { return }

        try TagWriter.applyStats(differences, to: record.url)
        let written = try TagWriter.loadStats(from: record.url)
        let expected = TrackStats(
            rating: stats.rating,
            playCount: stats.playCount,
            lastPlayed: stats.lastPlayed,
            isFavorite: stats.isFavorite
        )
        try store(trackId, stats: stats, base: kept(Self.observed(written, fallback: expected)), pending: stillPending)
        result.written += 1
    }

    // MARK: - Trim

    /// Stores trim times set in the app. Returns once the database is up to date; the file
    /// is written afterwards, if writing is enabled and the format can be written.
    func setTrim(_ trim: TrackTrim, trackId: Int64) throws {
        try dbQueue.write { db in
            guard let path = try String.fetchOne(db, sql: "SELECT path FROM tracks WHERE id = ?", arguments: [trackId])
            else { return }
            try db.execute(
                sql: "UPDATE tracks SET start_ms = ?, end_ms = ?, trim_edited = 1, trim_pending = ? WHERE id = ?",
                arguments: [trim.startMs, trim.endMs, TagWriter.supports(url: URL(fileURLWithPath: path)), trackId]
            )
        }
        scheduledWrites += 1
        Task {
            self.flushTrims([trackId])
            self.scheduledWrites -= 1
        }
    }

    private func flushTrims(_ trackIds: [Int64]) {
        guard isWritingEnabled else { return }
        var failures = 0
        for trackId in trackIds {
            do {
                try writeTrim(trackId)
            } catch {
                Logger.error("Failed to write trim times of track \(trackId): \(error)")
                failures += 1
            }
        }
        guard failures > 0 else { return }
        let count = failures
        Task { @MainActor in
            NotificationManager.shared.addMessage(
                .error,
                String(localized: "Start and stop times of \(count) tracks are saved in the library and will be written to their files later")
            )
        }
    }

    private func writeTrim(_ trackId: Int64) throws {
        let row = try dbQueue.read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT path, start_ms, end_ms FROM tracks WHERE id = ? AND trim_pending",
                arguments: [trackId]
            )
        }
        guard let row else { return }

        let path: String = row["path"]
        let url = URL(fileURLWithPath: path)
        let trim = TrackTrim(startMs: row["start_ms"], endMs: row["end_ms"])
        // Leave the file alone when it already says the same.
        if try TagWriter.loadTrim(from: url) != trim {
            try TagWriter.applyTrim(trim, to: url)
        }
        try dbQueue.write { db in
            try db.execute(sql: "UPDATE tracks SET trim_pending = 0 WHERE id = ?", arguments: [trackId])
        }
    }

    private func flush(_ trackIds: [Int64]) {
        var seen = Set<Int64>()
        let ids = trackIds.filter { seen.insert($0).inserted }
        guard !ids.isEmpty else { return }

        var failures = 0
        if ids.count == 1 {
            failures = syncEach(ids)
        } else {
            for chunk in ids.chunked(into: Self.batchSize) {
                do {
                    failures += try syncBatch(chunk, mayWrite: isWritingEnabled)
                } catch {
                    Logger.warning("Batched statistics sync failed, retrying track by track: \(error)")
                    failures += syncEach(chunk)
                }
            }
        }
        guard failures > 0 else { return }
        let count = failures
        Task { @MainActor in
            NotificationManager.shared.addMessage(
                .error,
                String(localized: "Statistics of \(count) tracks are saved in the library and will be written to their files later")
            )
        }
    }

    /// Syncs tracks one at a time. Returns how many failed.
    private func syncEach(_ trackIds: [Int64]) -> Int {
        var failures = 0
        for trackId in trackIds {
            do {
                try sync(trackId, change: nil, mayWrite: isWritingEnabled)
            } catch {
                Logger.error("Failed to sync statistics of track \(trackId): \(error)")
                failures += 1
            }
        }
        return failures
    }

    /// Tracks handled per database round trip.
    private static let batchSize = 500

    private static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }

    private struct SyncRecord {
        let trackId: Int64
        let url: URL
        let library: LibraryStats
        let base: TrackStats
        let pending: Bool
        /// Whether `track_file_sync` already has a row, and `tracks` has no NULL statistics.
        /// Only then can an unchanged result skip its write.
        let isStored: Bool
    }

    private struct StatsUpdate {
        let trackId: Int64
        let stats: LibraryStats
        let base: TrackStats
        let pending: Bool
    }

    /// `load` for many tracks: two joined reads per chunk instead of two per track.
    private func loadRecords(_ trackIds: [Int64]) throws -> [SyncRecord] {
        var records: [SyncRecord] = []
        for chunk in trackIds.chunked(into: Self.batchSize) {
            let rows = try dbQueue.read { db in
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT t.id AS id, t.path AS path, t.rating AS rating, t.play_count AS play_count,
                               t.last_played_date AS last_played_date, t.is_favorite AS is_favorite,
                               s.track_id AS sync_id, s.rating AS s_rating, s.play_count AS s_play_count,
                               s.last_played AS s_last_played, s.favorite AS s_favorite, s.pending AS s_pending
                        FROM tracks t
                        LEFT JOIN track_file_sync s ON s.track_id = t.id
                        WHERE t.id IN (\(Self.placeholders(chunk.count)))
                        """,
                    arguments: StatementArguments(chunk)
                )
            }
            for row in rows {
                let id: Int64 = row["id"]
                let path: String = row["path"]
                let playCount: Int? = row["play_count"]
                let isFavorite: Bool? = row["is_favorite"]
                let syncId: Int64? = row["sync_id"]
                let pending: Bool = row["s_pending"] ?? false
                records.append(SyncRecord(
                    trackId: id,
                    url: URL(fileURLWithPath: path),
                    library: LibraryStats(
                        rating: row["rating"] ?? 0,
                        playCount: playCount ?? 0,
                        lastPlayed: row["last_played_date"],
                        isFavorite: isFavorite ?? false
                    ),
                    base: TrackStats(
                        rating: row["s_rating"],
                        playCount: row["s_play_count"],
                        lastPlayed: row["s_last_played"],
                        isFavorite: row["s_favorite"]
                    ),
                    pending: pending,
                    isStored: syncId != nil && playCount != nil && isFavorite != nil
                ))
            }
        }
        return records
    }

    /// Reads the statistics of many files at once. A file that can't be read gives `nil`.
    ///
    /// This blocks until every read is done instead of suspending, so the actor stays
    /// uninterrupted and no other change can slip in between reading and storing.
    private static func readStats(of urls: [URL]) -> [TrackStats?] {
        guard !urls.isEmpty else { return [] }
        // Safe to share: each iteration writes only its own slot, and the slots are read
        // only after `concurrentPerform` has returned
        nonisolated(unsafe) let slots = UnsafeMutablePointer<TrackStats?>.allocate(capacity: urls.count)
        slots.initialize(repeating: nil, count: urls.count)
        defer {
            slots.deinitialize(count: urls.count)
            slots.deallocate()
        }
        DispatchQueue.concurrentPerform(iterations: urls.count) { index in
            slots[index] = try? TagWriter.loadStats(from: urls[index])
        }
        return (0..<urls.count).map { slots[$0] }
    }

    private static func isSame(_ first: TrackStats, _ second: TrackStats) -> Bool {
        first.rating == second.rating
            && first.playCount == second.playCount
            && first.lastPlayed == second.lastPlayed
            && first.isFavorite == second.isFavorite
    }

    /// `sync` for many tracks with no pending app change: the same merge, but with the
    /// file reads running concurrently and all results stored in one transaction.
    /// Returns how many file writes failed. Throws if the database fails.
    private func syncBatch(_ trackIds: [Int64], mayWrite: Bool) throws -> Int {
        let records = try loadRecords(trackIds)

        let supported = records.map { TagWriter.supports(url: $0.url) }
        let readable = records.indices.filter { supported[$0] }
        let readResults = Self.readStats(of: readable.map { records[$0].url })
        var fileStats = [Int: TrackStats]()
        for (position, index) in readable.enumerated() {
            if let stats = readResults[position] { fileStats[index] = stats }
        }

        var updates: [StatsUpdate] = []
        var needsWrite: [Int64] = []
        for (index, record) in records.enumerated() {
            let file = fileStats[index]
            var base = record.base
            var stats = record.library
            if let file {
                stats = StatsReconciler.merge(library: stats, base: base, file: file, policy: policy)
            }

            var pending = supported[index] && record.pending
            if let file {
                pending = pending || StatsReconciler.isStale(file, comparedTo: stats)
                base = Self.observed(file, fallback: base)
            }

            if pending, mayWrite, file != nil { needsWrite.append(record.trackId) }

            let isUnchanged = record.isStored
                && stats == record.library
                && Self.isSame(base, record.base)
                && pending == record.pending
            if !isUnchanged {
                updates.append(StatsUpdate(trackId: record.trackId, stats: stats, base: base, pending: pending))
            }
        }
        try store(updates)

        // Writing to files is rare (only changes the file lacks) and stays one at a time.
        // Each of these starts from what was just stored.
        var failures = 0
        for trackId in needsWrite {
            do {
                try sync(trackId, change: nil, mayWrite: true)
            } catch {
                Logger.error("Failed to sync statistics of track \(trackId): \(error)")
                failures += 1
            }
        }
        return failures
    }

    /// Merges file and library, applies `change` on top, stores the result and, if
    /// allowed, brings the file up to date. Throws if the database or the file write fails;
    /// in the latter case the database already holds the result and it stays pending.
    @discardableResult
    private func sync(_ trackId: Int64, change: StatsChange?, mayWrite: Bool) throws -> LibraryStats? {
        guard let record = try load(trackId) else { return nil }
        var base = record.base

        let supported = TagWriter.supports(url: record.url)
        let file = supported ? try? TagWriter.loadStats(from: record.url) : nil

        var stats = record.library
        if let file {
            stats = StatsReconciler.merge(library: stats, base: base, file: file, policy: policy)
        }
        change?.apply(to: &stats)

        var pending = supported && (record.pending || change != nil)
        if let file {
            pending = pending || StatsReconciler.isStale(file, comparedTo: stats)
            base = Self.observed(file, fallback: base)
        }
        // The new base is stored together with the merged values, so that an interrupted
        // write can't count the same plays twice.
        try store(trackId, stats: stats, base: base, pending: pending)

        guard pending, mayWrite, let file else { return stats }

        let differences = StatsReconciler.differences(from: file, to: stats)
        try TagWriter.applyStats(differences, to: record.url)

        let written = try TagWriter.loadStats(from: record.url)
        let expected = TrackStats(
            rating: stats.rating,
            playCount: stats.playCount,
            lastPlayed: stats.lastPlayed,
            isFavorite: stats.isFavorite
        )
        try store(trackId, stats: stats, base: Self.observed(written, fallback: expected), pending: false)
        return stats
    }

    private static func observed(_ file: TrackStats, fallback: TrackStats) -> TrackStats {
        TrackStats(
            rating: file.rating ?? fallback.rating,
            playCount: file.playCount ?? fallback.playCount,
            lastPlayed: file.lastPlayed ?? fallback.lastPlayed,
            isFavorite: file.isFavorite ?? fallback.isFavorite
        )
    }

    private func load(_ trackId: Int64) throws -> (url: URL, library: LibraryStats, base: TrackStats, pending: Bool)? {
        try dbQueue.read { db in
            guard let track = try Row.fetchOne(
                db,
                sql: "SELECT path, rating, play_count, last_played_date, is_favorite FROM tracks WHERE id = ?",
                arguments: [trackId]
            ) else { return nil }
            let saved = try Row.fetchOne(
                db,
                sql: "SELECT * FROM track_file_sync WHERE track_id = ?",
                arguments: [trackId]
            )

            let path: String = track["path"]
            let library = LibraryStats(
                rating: track["rating"] ?? 0,
                playCount: track["play_count"] ?? 0,
                lastPlayed: track["last_played_date"],
                isFavorite: track["is_favorite"] ?? false
            )
            var base = TrackStats()
            var pending = false
            if let saved {
                base = TrackStats(
                    rating: saved["rating"],
                    playCount: saved["play_count"],
                    lastPlayed: saved["last_played"],
                    isFavorite: saved["favorite"]
                )
                pending = saved["pending"]
            }
            return (URL(fileURLWithPath: path), library, base, pending)
        }
    }

    private func store(_ trackId: Int64, stats: LibraryStats, base: TrackStats, pending: Bool) throws {
        try store([StatsUpdate(trackId: trackId, stats: stats, base: base, pending: pending)])
    }

    /// Stores any number of results in one transaction.
    private func store(_ updates: [StatsUpdate]) throws {
        guard !updates.isEmpty else { return }
        try dbQueue.write { db in
            for update in updates {
                try db.execute(
                    sql: """
                        UPDATE tracks SET rating = ?, play_count = ?, last_played_date = ?, is_favorite = ?
                        WHERE id = ?
                        """,
                    arguments: [
                        update.stats.rating == 0 ? nil : update.stats.rating,
                        update.stats.playCount,
                        update.stats.lastPlayed,
                        update.stats.isFavorite,
                        update.trackId
                    ]
                )
                try db.execute(
                    sql: """
                        INSERT OR REPLACE INTO track_file_sync
                            (track_id, rating, play_count, last_played, favorite, pending)
                        VALUES (?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        update.trackId,
                        update.base.rating,
                        update.base.playCount,
                        update.base.lastPlayed,
                        update.base.isFavorite,
                        update.pending
                    ]
                )
            }
        }
    }

    // MARK: - ReplayGain

    /// Adds the tags the file doesn't have yet; existing values are replaced only when
    /// `overwrite` is set.
    func writeReplayGain(_ tags: ReplayGainTags, to url: URL, overwrite: Bool = false) throws {
        try TagWriter.applyReplayGain(tags, to: url, overwrite: overwrite)
    }

    // MARK: - Tags

    /// Writes the edit to every file, undoing the already-written ones if one fails.
    func writeTags(_ edit: TagEdit, to tracks: [Track]) throws -> [TagUndoState.Entry] {
        var entries: [TagUndoState.Entry] = []
        do {
            for track in tracks {
                let snapshot = try TagWriter.apply(edit, to: track.url)
                entries.append(TagUndoState.Entry(track: track, snapshot: snapshot))
            }
        } catch {
            for entry in entries.reversed() {
                try? TagWriter.restore(entry.snapshot, to: entry.track.url)
            }
            throw error
        }
        return entries
    }

    func restoreTags(_ entries: [TagUndoState.Entry]) throws {
        for entry in entries {
            try TagWriter.restore(entry.snapshot, to: entry.track.url)
        }
    }
}
