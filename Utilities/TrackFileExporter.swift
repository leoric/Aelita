import Foundation

/// Copies the audio files behind a set of tracks into a folder, keeping each file's folder
/// structure (as opposed to exporting an M3U file that merely points at them).
///
/// For a whole playlist, a file keeps the path it has below its library folder, so `~/Music/Artist/Album/01.flac`
/// lands at `<destination>/Artist/Album/01.flac`. When the tracks come from more than one library
/// folder, each file is additionally placed under the name of its library folder so the
/// structures of different library folders cannot mix. A selection is exported flat instead:
/// every file goes directly into the destination.
enum TrackFileExporter {
    /// One file to copy and where it goes, relative to the export destination.
    struct PlannedFile: Equatable {
        let source: URL
        let relativePath: String
    }

    struct Failure {
        let source: URL
        let error: Error
    }

    struct Summary {
        var copied = 0
        /// Files that already are at their destination (exporting into the library itself).
        var skipped = 0
        var failures: [Failure] = []
    }

    // MARK: - Planning

    /// Where each distinct track file goes. A file that appears more than once is planned once.
    /// With `preserveFolderStructure` off, every file goes directly into the destination.
    static func plan(
        trackURLs: [URL],
        libraryFolderURLs: [URL],
        preserveFolderStructure: Bool = true
    ) -> [PlannedFile] {
        let roots = libraryFolderURLs.map { $0.standardizedFileURL.pathComponents }

        struct Entry {
            let source: URL
            let root: [String]?
            let relative: [String]
        }

        var seen = Set<String>()
        var entries: [Entry] = []
        for url in trackURLs {
            let source = url.standardizedFileURL
            guard seen.insert(source.path).inserted else { continue }

            let components = source.pathComponents
            guard preserveFolderStructure else {
                entries.append(Entry(source: source, root: nil, relative: [source.lastPathComponent]))
                continue
            }
            // With nested library folders, the deepest one is the file's own.
            let root = roots
                .filter { $0.count < components.count && components.starts(with: $0) }
                .max { $0.count < $1.count }

            if let root {
                entries.append(Entry(source: source, root: root, relative: Array(components.dropFirst(root.count))))
            } else {
                // Not inside any library folder: keep the containing folder so the file is not
                // dropped loose among everything else.
                entries.append(Entry(source: source, root: nil, relative: Array(components.suffix(2))))
            }
        }

        let distinctRoots = Set(entries.compactMap(\.root))
        let prefixWithLibraryFolder = distinctRoots.count > 1

        var used = Set<String>()
        return entries.map { entry in
            var parts = entry.relative
            if prefixWithLibraryFolder, let name = entry.root?.last, name != "/" {
                parts.insert(name, at: 0)
            }

            var path = parts.joined(separator: "/")
            var number = 2
            while used.contains(path.lowercased()) {
                path = (parts.dropLast() + [numbered(parts[parts.count - 1], number)]).joined(separator: "/")
                number += 1
            }
            used.insert(path.lowercased())
            return PlannedFile(source: entry.source, relativePath: path)
        }
    }

    /// "Song.flac" → "Song (2).flac"
    private static func numbered(_ fileName: String, _ number: Int) -> String {
        let name = fileName as NSString
        let ext = name.pathExtension
        let base = name.deletingPathExtension
        return ext.isEmpty ? "\(base) (\(number))" : "\(base) (\(number)).\(ext)"
    }

    // MARK: - Copying

    /// Copy `files` below `destination`, creating folders as needed. A file already present at
    /// its destination is replaced, which is what the save panel confirmed when the user picked
    /// an existing folder. One failing file does not stop the others.
    static func copy(
        _ files: [PlannedFile],
        to destination: URL,
        progress: (@Sendable (_ completed: Int, _ total: Int) -> Void)? = nil
    ) async -> Summary {
        await Task.detached(priority: .userInitiated) {
            var summary = Summary()
            let fileManager = FileManager.default

            for (index, file) in files.enumerated() {
                let target = destination.appendingPathComponent(file.relativePath).standardizedFileURL
                if target.path == file.source.path {
                    summary.skipped += 1
                } else {
                    do {
                        try copyFile(from: file.source, to: target, using: fileManager)
                        summary.copied += 1
                    } catch {
                        Logger.error("Failed to export '\(file.source.path)': \(error)")
                        summary.failures.append(Failure(source: file.source, error: error))
                    }
                }
                progress?(index + 1, files.count)
            }
            return summary
        }.value
    }

    private static func copyFile(from source: URL, to target: URL, using fileManager: FileManager) throws {
        let directory = target.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        guard fileManager.fileExists(atPath: target.path) else {
            try fileManager.copyItem(at: source, to: target)
            return
        }

        // Replace via a temporary sibling so a failed copy never destroys the existing file.
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).export")
        do {
            try fileManager.copyItem(at: source, to: temporary)
            _ = try fileManager.replaceItemAt(target, withItemAt: temporary)
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }
}
