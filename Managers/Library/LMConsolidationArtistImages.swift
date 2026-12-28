//
// LibraryManager class extension
//
// Consolidation's step for artist images (`Artist/artist.jpg`, `Artist/folder.jpg`). Unlike
// cover images they belong to the artist's folder, not to an album's, so they are carried
// after all batches, when it is known what is left in each old folder. The rules for what
// counts as an artist image are those of `applyArtistFolderImages()`.
//

import Foundation

/// One moved file, with the names of its track's artists.
struct ArtistImageMove: Sendable {
    let source: URL
    let destination: URL
    /// The library folder the file went to.
    let root: URL
    let artists: [String]
}

extension LibraryManager {
    /// Moves (or, while audio remains under the old folder, copies) artist images to the
    /// folder now named after the artist. An image with no such folder to go to stays put.
    /// Two different images with one name are handled like covers (see `carryArt`).
    /// - Returns: Where each image that left its old place can be found now.
    nonisolated static func carryArtistImages(
        _ moves: [ArtistImageMove], libraryFolders: [URL], journal: ConsolidationJournal
    ) -> [String: String] {
        // Folders that had tracks of their own, where `folder.*` is a cover.
        let movedFrom = Set(moves.map { $0.source.deletingLastPathComponent().path.lowercased() })

        var targets: [String: Set<String>] = [:]
        for move in moves {
            let sourceRoot = libraryFolders
                .filter { move.source.pathComponents.starts(with: $0.pathComponents) }
                .max { $0.pathComponents.count < $1.pathComponents.count }
            guard let sourceRoot else { continue }

            for key in Set(move.artists.map(DatabaseManager.folderKey)) {
                // The outermost match, as the library picks it.
                guard let new = foldersNamed(key, above: move.destination, upTo: move.root).last else { continue }
                for old in foldersNamed(key, above: move.source, upTo: sourceRoot)
                where old.path.lowercased() != new.path.lowercased() {
                    targets[old.path, default: []].insert(new.path)
                }
            }
        }

        var relocated: [String: String] = [:]
        for (folderPath, newPaths) in targets.sorted(by: { $0.key < $1.key }) {
            let folder = URL(fileURLWithPath: folderPath, isDirectory: true)
            let heldTracks = movedFrom.contains(folderPath.lowercased()) || holdsAudio(folder, deep: false)
            let removingOriginals = !holdsAudio(folder, deep: true)

            for image in ArtKind.artist.files(folder) {
                let isFolderImage = image.deletingPathExtension().lastPathComponent.lowercased() == "folder"
                if isFolderImage && heldTracks { continue }

                // Next to tracks, `folder.*` would be taken for their cover.
                let folders = newPaths.sorted()
                    .map { URL(fileURLWithPath: $0, isDirectory: true) }
                    .filter { !isFolderImage || !holdsAudio($0, deep: false) }
                guard !folders.isEmpty else { continue }

                let steps = carryArt(
                    [image], as: .artist, to: folders, removingOriginals: removingOriginals, journal: journal
                )
                // Where the image went, if it left its old place.
                for step in steps {
                    switch step {
                    case let .moved(from, to) where from.path == image.path: relocated[image.path] = to.path
                    case let .removed(file, twin) where file.path == image.path: relocated[image.path] = twin.path
                    default: break
                    }
                }
            }
        }
        return relocated
    }

    /// The folders above `file`, up to and including `root`, whose name matches `key`,
    /// innermost first.
    nonisolated private static func foldersNamed(_ key: String, above file: URL, upTo root: URL) -> [URL] {
        var found: [URL] = []
        var folder = file.deletingLastPathComponent()
        while folder.pathComponents.starts(with: root.pathComponents) {
            if DatabaseManager.folderKey(folder.lastPathComponent) == key { found.append(folder) }
            if folder.pathComponents.count == root.pathComponents.count { break }
            folder = folder.deletingLastPathComponent()
        }
        return found
    }

    nonisolated private static func holdsAudio(_ folder: URL, deep: Bool) -> Bool {
        let options: FileManager.DirectoryEnumerationOptions = deep
            ? [.skipsHiddenFiles]
            : [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: nil, options: options
        ) else { return false }
        for case let url as URL in enumerator
        where AudioFormat.supportedExtensions.contains(url.pathExtension.lowercased()) {
            return true
        }
        return false
    }
}

extension LibraryManager.ArtKind {
    /// `artist.*` and `folder.*`, then the older ones renamed to `artist_<N>`.
    static let artist = LibraryManager.ArtKind(
        files: { folder in
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .map { folder.appendingPathComponent($0) }
                .filter { !$0.lastPathComponent.hasPrefix(".") && AlbumArtFormat.isSupported($0.pathExtension) }
            let images = files.filter {
                DatabaseManager.artistImageNames.contains($0.deletingPathExtension().lastPathComponent.lowercased())
            }
            return images + files.filter(isArtistBackup)
        },
        isBackup: isArtistBackup,
        backupStem: "artist"
    )

    @Sendable nonisolated private static func isArtistBackup(_ url: URL) -> Bool {
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        guard stem.hasPrefix("artist_"), AlbumArtFormat.isSupported(url.pathExtension) else { return false }
        let number = stem.dropFirst("artist_".count)
        return !number.isEmpty && number.allSatisfy(\.isNumber)
    }
}
