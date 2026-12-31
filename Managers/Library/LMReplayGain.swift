//
// LibraryManager class extension
//
// Measures the loudness of every library track and writes its ReplayGain tags, on demand.
// Tracks are analyzed on all cores but one; the files are written one by one through
// `MetadataSyncService`.
//

import Foundation
import GRDB

struct ReplayGainOptions: Equatable {
    /// Replaces values the files already hold, instead of only adding missing ones.
    var overwrite = false
    var truePeak = true
}

struct ReplayGainRunResult: Equatable {
    /// Files that were given tags.
    var written = 0
    /// Tracks that already had all the tags.
    var skipped = 0
    /// Tracks in a format this doesn't cover.
    var unsupported = 0
    /// Tracks whose file couldn't be found.
    var missing = 0
    var failed = 0
    var cancelled = false

    var hadErrors: Bool { failed > 0 }
}

/// What is measured together: the tracks of one album, or a single track without one.
struct ReplayGainJob: Equatable {
    var urls: [URL] = []
    var isAlbum = false
    /// Tracks of the album in formats that can't be measured; any of them rules out album values.
    var unsupported = 0
}

extension LibraryManager {
    static let replayGainExtensions: Set<String> = ["mp3", "m4a", "alac", "flac", "opus"]

    enum ReplayGainMeasurement {
        case complete
        case missing
        case measured(ReplayGainTags)
        case failed(String)
    }

    @MainActor
    func startGeneratingReplayGain(options: ReplayGainOptions) {
        guard replayGainTask == nil else { return }
        replayGainTask = Task { @MainActor in
            await generateReplayGain(options: options)
            replayGainTask = nil
        }
    }

    /// Stops the run. Files already written keep their tags.
    @MainActor
    func cancelReplayGain() {
        guard let replayGainTask else { return }
        replayGainTask.cancel()
        replayGainStatus = String(localized: "Cancelling…")
    }

    /// Cancelling the calling task stops the run. A track the player is using is written
    /// last, with playback suspended meanwhile.
    ///
    /// Returns `nil` if it couldn't start because another library job is running.
    @MainActor
    @discardableResult
    func generateReplayGain(
        options: ReplayGainOptions,
        mayRewrite: @escaping @MainActor (URL) -> Bool = {
            AppCoordinator.shared?.playbackManager.mayRewrite($0) ?? true
        },
        didRewrite: @escaping @MainActor (URL) -> Void = {
            AppCoordinator.shared?.playbackManager.reloadQueueEntries(for: $0)
        },
        // Returns what brings playback back.
        suspendPlayback: @escaping @MainActor () -> (@MainActor () -> Void)? = {
            guard let coordinator = AppCoordinator.shared,
                  let session = coordinator.suspendPlayback() else { return nil }
            return { coordinator.resumePlayback(session) }
        }
    ) async -> ReplayGainRunResult? {
        guard !isGeneratingReplayGain, !isScanning, !isConsolidating, !isWritingStatistics else { return nil }
        isGeneratingReplayGain = true
        replayGainStatus = ""
        NotificationManager.shared.startActivity(String(localized: "Generating ReplayGain tags…"))

        var outcome: LibraryRefreshOutcome?
        defer {
            isGeneratingReplayGain = false
            replayGainStatus = ""
            // Set once the progress popup is gone, so that the row's flash is visible.
            lastReplayGainOutcome = outcome
            NotificationManager.shared.stopActivity()
        }

        let tracks: [(path: String, albumId: Int64?)]
        do {
            tracks = try await databaseManager.dbQueue.read { db in
                let sql = "SELECT path, album, album_id FROM tracks WHERE source_type = 'file' ORDER BY path"
                return try Row.fetchAll(db, sql: sql).map { row -> (path: String, albumId: Int64?) in
                    // "Unknown Album" stands in for no album at all.
                    let album: String? = row["album"]
                    let albumId: Int64? = album == "Unknown Album" ? nil : row["album_id"]
                    return (path: row["path"], albumId: albumId)
                }
            }
        } catch is CancellationError {
            NotificationManager.shared.addMessage(.info, String(localized: "Cancelled generating ReplayGain tags"))
            return ReplayGainRunResult(cancelled: true)
        } catch {
            Logger.warning("Could not list tracks for ReplayGain: \(error)")
            NotificationManager.shared.addMessage(.error, String(localized: "Couldn't generate ReplayGain tags"))
            outcome = LibraryRefreshOutcome(hadErrors: true)
            return nil
        }

        let jobs = Self.replayGainJobs(tracks)
        let total = jobs.reduce(0) { $0 + $1.urls.count }
        var result = ReplayGainRunResult()
        result.unsupported = jobs.reduce(0) { $0 + $1.unsupported }
        Logger.info("Generating ReplayGain for \(total) tracks...")

        var done = 0
        func report() {
            guard !Task.isCancelled else { return }
            replayGainStatus = String(localized: "\(done) of \(total) tracks")
            NotificationManager.shared.updateActivityProgress(current: done, total: total)
        }
        report()

        func write(_ tags: ReplayGainTags, to url: URL) async {
            do {
                try await databaseManager.fileSync.writeReplayGain(tags, to: url, overwrite: options.overwrite)
                result.written += 1
                didRewrite(url)
            } catch {
                Logger.warning("Could not add ReplayGain to \(url.path): \(error.localizedDescription)")
                result.failed += 1
            }
        }

        // Measured files that the player is using; tried once more at the end.
        var deferred: [(URL, ReplayGainTags)] = []
        // Decoding is CPU bound, so as many albums as there are cores, but one for the rest.
        let width = max(2, ProcessInfo.processInfo.activeProcessorCount - 1)

        await withTaskGroup(of: [(URL, ReplayGainMeasurement)].self) { group in
            var waiting = jobs.filter { !$0.urls.isEmpty }.makeIterator()
            func addNext() {
                guard let job = waiting.next() else { return }
                _ = group.addTaskUnlessCancelled(priority: .userInitiated) {
                    await LibraryManager.measureReplayGain(of: job, options: options)
                }
            }
            for _ in 0..<width {
                addNext()
            }

            while let finished = await group.next() {
                addNext()
                for (url, measurement) in finished {
                    // Drain what was under way, without writing any more.
                    if Task.isCancelled { break }
                    switch measurement {
                    case .complete:
                        result.skipped += 1
                    case .missing:
                        Logger.warning("Could not add ReplayGain, file not found: \(url.path)")
                        result.missing += 1
                    case .failed(let reason):
                        Logger.warning("Could not add ReplayGain to \(url.path): \(reason)")
                        result.failed += 1
                    case .measured(let tags):
                        if mayRewrite(url) {
                            await write(tags, to: url)
                        } else {
                            deferred.append((url, tags))
                        }
                    }
                    done += 1
                    report()
                }
            }
        }

        var playing: [(URL, ReplayGainTags)] = []
        for (url, tags) in deferred where !Task.isCancelled {
            if mayRewrite(url) {
                await write(tags, to: url)
            } else {
                playing.append((url, tags))
            }
        }
        if !playing.isEmpty, !Task.isCancelled {
            // As consolidation does: the queue comes back afterwards, paused where it was.
            let resume = suspendPlayback()
            for (url, tags) in playing {
                await write(tags, to: url)
            }
            resume?()
        }
        result.cancelled = Task.isCancelled

        Logger.info(
            "ReplayGain: \(result.written) written, \(result.skipped) already tagged, "
                + "\(result.unsupported) unsupported, \(result.missing) missing, \(result.failed) failed"
                + (result.cancelled ? ", cancelled" : "")
        )
        notify(result)
        // No green flash for a run that didn't finish.
        if !result.cancelled || result.hadErrors {
            outcome = LibraryRefreshOutcome(hadErrors: result.hadErrors)
        }
        return result
    }

    /// Groups the tracks by album, in the order given. A file listed twice counts once.
    static func replayGainJobs(_ tracks: [(path: String, albumId: Int64?)]) -> [ReplayGainJob] {
        var jobs: [ReplayGainJob] = []
        var albums: [Int64: Int] = [:]
        var seen: Set<String> = []
        for track in tracks where seen.insert(track.path).inserted {
            let index: Int
            if let albumId = track.albumId, let existing = albums[albumId] {
                index = existing
            } else {
                index = jobs.count
                jobs.append(ReplayGainJob(isAlbum: track.albumId != nil))
                if let albumId = track.albumId { albums[albumId] = index }
            }
            let url = URL(fileURLWithPath: track.path)
            if replayGainExtensions.contains(url.pathExtension.lowercased()) {
                jobs[index].urls.append(url)
            } else {
                jobs[index].unsupported += 1
            }
        }
        return jobs
    }

    /// Runs off the main thread, with an album's tracks measured side by side.
    ///
    /// An album's values need all of its tracks decoded, including those that already have
    /// every tag; those are still left as they are.
    static func measureReplayGain(
        of job: ReplayGainJob,
        options: ReplayGainOptions
    ) async -> [(URL, ReplayGainMeasurement)] {
        var outcomes: [(URL, ReplayGainMeasurement)] = []
        var present: [(url: URL, fields: ReplayGainFields)] = []
        for url in job.urls {
            guard FileManager.default.fileExists(atPath: url.path) else {
                outcomes.append((url, .missing))
                continue
            }
            do {
                present.append((url, options.overwrite ? [] : try TagWriter.loadReplayGain(from: url)))
            } catch {
                outcomes.append((url, .failed(error.localizedDescription)))
            }
        }

        var albumPossible = job.isAlbum && job.unsupported == 0 && outcomes.isEmpty
        let needsAlbum = albumPossible && present.contains { !$0.fields.isSuperset(of: .album) }

        var pending: [(url: URL, fields: ReplayGainFields)] = []
        for (url, fields) in present {
            if !needsAlbum, fields.isSuperset(of: .track) {
                outcomes.append((url, .complete))
            } else {
                pending.append((url, fields))
            }
        }

        typealias Decoded = (URL, ReplayGainFields, Result<LoudnessAnalyzer.Measurement, Error>)
        var measured: [(url: URL, fields: ReplayGainFields, track: LoudnessAnalyzer.Measurement)] = []
        await withTaskGroup(of: Decoded.self) { group in
            for (url, fields) in pending {
                _ = group.addTaskUnlessCancelled {
                    (url, fields, Result { try LoudnessAnalyzer.measure(url: url, truePeak: options.truePeak) })
                }
            }
            for await (url, fields, decoded) in group {
                switch decoded {
                case .success(let track):
                    measured.append((url, fields, track))
                case .failure(let error):
                    outcomes.append((url, .failed(error.localizedDescription)))
                    albumPossible = false
                }
            }
        }
        if Task.isCancelled { return [] }

        var album: (loudness: Double, peak: Double)?
        if needsAlbum, albumPossible {
            album = try? LoudnessAnalyzer.album(measured.map(\.track))
        }
        let required: ReplayGainFields = album == nil ? .track : .all
        for (url, fields, track) in measured {
            outcomes.append((url, fields.isSuperset(of: required) ? .complete : .measured(track.tags(album: album))))
        }
        return outcomes
    }

    private func notify(_ result: ReplayGainRunResult) {
        let notifications = NotificationManager.shared
        if result.cancelled {
            notifications.addMessage(.info, String(localized: "Cancelled generating ReplayGain tags"))
        }
        notifications.addMessage(.info, String(localized: "Added ReplayGain tags to \(result.written) files"))
        if result.skipped > 0 {
            notifications.addMessage(
                .info, String(localized: "Skipped \(result.skipped) tracks that already have ReplayGain tags")
            )
        }
        if result.unsupported > 0 {
            let count = result.unsupported
            notifications.addMessage(
                .info, String(localized: "Skipped \(count) tracks: ReplayGain isn't generated for their format")
            )
        }
        if result.missing > 0 {
            let count = result.missing
            notifications.addMessage(.warning, String(localized: "Skipped \(count) files that couldn't be found"))
        }
        if result.failed > 0 {
            notifications.addMessage(.error, String(localized: "Could not add ReplayGain to \(result.failed) tracks"))
        }
    }
}
