//
// ConsolidationJournal
//
// A plain-text, tab-separated log of everything the consolidation does to the filesystem.
// It is written ahead of the work (and flushed to disk), so it serves two purposes:
//
//  - After a crash or quit, the app reads the unfinished log and brings the database in line
//    with the files (see `LibraryManager.recoverInterruptedConsolidation`).
//  - It lets a person undo a run by hand: every MOVE, MOVEART, COPYART and RMART line names the
//    files involved. Undo last line first: move moved files back, delete copies, and copy the
//    twin back for removed ones.
//
// Lines:
//   ROOT   <folder id>  <path>               a library folder, once per folder at the start
//   BEGIN  <batch number>  <batch name>      moves of this batch are about to start
//   MOVE   <track id>  <folder id>  <from>  <to>   (folder id = library folder after the move)
//   MOVEART <from> <to>                        cover or artist image moved or renamed
//   COPYART <from> <to>                        cover image copied to another album folder
//   RMART  <path>  <twin>                      cover image removed; <twin> has the same content
//   COMMIT <batch number>                      files moved and database updated
//   REVERT <batch number>                      the database update failed; files moved back
//   RMDIR  <path>                              empty folder removed
//   SKIP   <reason>  <path>                    file left alone
//   END                                        the run is complete
//

import Foundation

struct ConsolidationJournal {
    struct Move: Equatable {
        let trackId: Int64
        let folderId: Int64
        let source: String
        let destination: String
    }

    /// What reading an unfinished log found.
    struct Unfinished: Equatable {
        /// Moves of a batch that began but never committed.
        let openBatchMoves: [Move]
        let openBatch: Int?
        /// The library folders (by id) as they were when the run started.
        var roots: [Int64: String] = [:]
    }

    /// `~/Library/Logs/<bundle id>/`, which is inside the container when the app is sandboxed.
    static var directory: URL? {
        if let directoryOverride { return directoryOverride }
        // Under test the real logs must stay untouched: they are the person's way to undo a run,
        // creating a log prunes old ones, and loading a library closes unfinished ones.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("AelitaTests-logs-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        return FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent(AppInfo.bundleIdentifier, isDirectory: true)
    }

    /// Set by tests that need a log folder of their own. Only serialized tests may change it.
    nonisolated(unsafe) static var directoryOverride: URL?

    /// The folder holds other logs too; only these are ours.
    private static func isConsolidationLog(_ url: URL) -> Bool {
        url.pathExtension == "log" && url.lastPathComponent.hasPrefix("consolidation-")
    }

    private final class Writer: @unchecked Sendable {
        let handle: FileHandle
        let lock = NSLock()

        init(handle: FileHandle) { self.handle = handle }
    }

    let url: URL
    private let writer: Writer

    /// Starts a new log. Returns nil when the log can't be created: nothing is moved without one.
    static func create(template: String) -> ConsolidationJournal? {
        guard let directory else { return nil }
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let url = directory.appendingPathComponent("consolidation-\(stamp).log")
            guard fileManager.createFile(atPath: url.path, contents: nil) else { return nil }
            let handle = try FileHandle(forWritingTo: url)
            let journal = ConsolidationJournal(url: url, writer: Writer(handle: handle))
            journal.write(["# Aelita consolidation \(stamp)", "# Template: \(template)"], flush: true)
            prune(keeping: url)
            return journal
        } catch {
            Logger.error("Failed to create the consolidation log: \(error)")
            return nil
        }
    }

    private init(url: URL, writer: Writer) {
        self.url = url
        self.writer = writer
    }

    // MARK: - Writing

    func begin(batch: Int, name: String, moves: [Move]) {
        var lines = ["BEGIN\t\(batch)\t\(Self.escape(name))"]
        lines += moves.map {
            "MOVE\t\($0.trackId)\t\($0.folderId)\t\(Self.escape($0.source))\t\(Self.escape($0.destination))"
        }
        write(lines, flush: true)
    }

    func libraryFolders(_ roots: [Int64: URL]) {
        write(roots.sorted { $0.key < $1.key }.map { "ROOT\t\($0.key)\t\(Self.escape($0.value.path))" }, flush: false)
    }

    func movedArt(from source: String, to destination: String) {
        write(["MOVEART\t\(Self.escape(source))\t\(Self.escape(destination))"], flush: false)
    }

    func copiedArt(from source: String, to destination: String) {
        write(["COPYART\t\(Self.escape(source))\t\(Self.escape(destination))"], flush: false)
    }

    func removedArt(_ path: String, sameAs twin: String) {
        write(["RMART\t\(Self.escape(path))\t\(Self.escape(twin))"], flush: false)
    }

    func commit(batch: Int) { write(["COMMIT\t\(batch)"], flush: true) }

    func revert(batch: Int) { write(["REVERT\t\(batch)"], flush: true) }

    func removedFolder(_ path: String) { write(["RMDIR\t\(Self.escape(path))"], flush: false) }

    func skipped(_ reason: String, path: String) {
        write(["SKIP\t\(reason)\t\(Self.escape(path))"], flush: false)
    }

    func note(_ text: String) { write(["# \(text)"], flush: false) }

    func finish() { write(["END"], flush: true) }

    private func write(_ lines: [String], flush: Bool) {
        writer.lock.lock()
        defer { writer.lock.unlock() }
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        do {
            try writer.handle.seekToEnd()
            try writer.handle.write(contentsOf: data)
            if flush { try writer.handle.synchronize() }
        } catch {
            Logger.error("Failed to write to the consolidation log: \(error)")
        }
    }

    /// Keeps the log folder from growing forever: the newest 20 logs stay.
    private static func prune(keeping current: URL) {
        guard let directory,
              let logs = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        let sorted = logs.filter(isConsolidationLog).sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in sorted.dropFirst(20) where old != current {
            try? FileManager.default.removeItem(at: old)
        }
    }

    // MARK: - Reading

    /// Logs that never reached `END`, oldest first.
    static func unfinishedLogs() -> [URL] {
        guard let directory,
              let logs = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return [] }
        return logs
            .filter(isConsolidationLog)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .filter { (try? String(contentsOf: $0, encoding: .utf8))?.contains("\nEND\n") == false }
    }

    static func parse(_ text: String) -> Unfinished {
        var open: [Move] = []
        var openBatch: Int?
        var roots: [Int64: String] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            switch fields[0] {
            case "BEGIN" where fields.count >= 2:
                openBatch = Int(fields[1])
                open = []
            case "MOVE" where fields.count >= 5:
                guard let trackId = Int64(fields[1]), let folderId = Int64(fields[2]) else { continue }
                open.append(Move(
                    trackId: trackId,
                    folderId: folderId,
                    source: unescape(fields[3]),
                    destination: unescape(fields[4])
                ))
            case "ROOT" where fields.count >= 3:
                if let id = Int64(fields[1]) { roots[id] = unescape(fields[2]) }
            case "COMMIT", "REVERT":
                openBatch = nil
                open = []
            default:
                break
            }
        }
        return Unfinished(openBatchMoves: open, openBatch: openBatch, roots: roots)
    }

    /// Appends the closing lines to a log that was left unfinished.
    static func close(_ url: URL, note: String) {
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data("# \(note)\nEND\n".utf8))
        try? handle.synchronize()
    }

    // MARK: - Escaping

    static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\t", with: "\\t")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    static func unescape(_ value: String) -> String {
        var result = ""
        var escaping = false
        for character in value {
            if escaping {
                switch character {
                case "t": result.append("\t")
                case "n": result.append("\n")
                default: result.append(character)
                }
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                result.append(character)
            }
        }
        return result
    }
}
