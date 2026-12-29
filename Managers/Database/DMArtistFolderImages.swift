//
// DatabaseManager class extension
//
// Artist images taken from the library's own folders, e.g. `Artist/folder.jpg`
// next to that artist's album folders.
//

import Foundation
import GRDB

extension DatabaseManager {
    struct ArtistImageChange {
        let name: String
        /// Nil when the folder image was deleted.
        let artworkData: Data?
    }

    private struct FolderArtist {
        let id: Int64
        let name: String
        let source: String?
        let imagePath: String?
        let imageDate: Date?
        /// `folderKey(name)`, kept because every track of the artist is compared with it.
        let key: String
        var directories: Set<URL> = []
    }

    /// The folder a track is in, and the watched folder it belongs to.
    private struct TrackLocation: Hashable {
        let directoryPath: String
        let rootPath: String
    }

    private struct DirectoryContents {
        let artistImage: URL?
        let hasAudio: Bool
    }

    /// `artist.*` is preferred over `folder.*`. Album cover names such as `cover` don't count.
    static let artistImageNames = ["artist", "folder"]

    /// Sources a folder image may replace: nothing chosen yet, an automatic download, or an
    /// earlier folder image. Images the user picked, imported or deleted are left alone.
    private static let replaceableSources: Set<String> = ["musicbrainz", "tmdb", "folder"]

    /// Gives every artist who has an image in their own folder that image. An artist's folder is
    /// one above their tracks (no higher than the watched folder) that is named after them and
    /// holds no audio itself, so an album cover is never mistaken for the artist.
    func applyArtistFolderImages() -> [ArtistImageChange] {
        var listings: [URL: DirectoryContents?] = [:]
        func contents(of directory: URL) -> DirectoryContents? {
            if let cached = listings[directory] { return cached }
            let result = Self.directoryContents(directory)
            listings[directory] = .some(result)
            return result
        }

        var changes: [ArtistImageChange] = []
        do {
            for artist in try folderArtists() {
                guard !Task.isCancelled else { break }
                do {
                    if let change = try applyFolderImage(to: artist, contents: contents) {
                        changes.append(change)
                    }
                } catch {
                    Logger.error("Failed to set folder image for artist ID \(artist.id): \(error)")
                }
            }
        } catch {
            Logger.error("Failed to look for artist folder images: \(error)")
        }
        return changes
    }

    private func applyFolderImage(
        to artist: FolderArtist,
        contents: (URL) -> DirectoryContents?
    ) throws -> ArtistImageChange? {
        // A stored folder image on a disconnected drive stays as it is.
        var storedImageRemoved = false
        if artist.source == "folder", let path = artist.imagePath {
            let stored = URL(fileURLWithPath: path)
            guard contents(stored.deletingLastPathComponent()) != nil else { return nil }
            storedImageRemoved = !FileManager.default.fileExists(atPath: path)
        }

        // Outermost first: in `Artist/Artist/track` the artist's folder is the upper one.
        let directories = artist.directories
            .sorted { ($0.pathComponents.count, $0.path) < ($1.pathComponents.count, $1.path) }
        var chosen: URL?
        for directory in directories {
            guard let found = contents(directory), !found.hasAudio, let candidate = found.artistImage else { continue }
            chosen = candidate
            break
        }

        guard let image = chosen else {
            guard storedImageRemoved else { return nil }
            try storeArtistFolderImage(nil, artistId: artist.id, path: nil, date: nil)
            return ArtistImageChange(name: artist.name, artworkData: nil)
        }

        let values = try image.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        guard let modified = values.contentModificationDate,
              let size = values.fileSize, size <= AlbumArtFormat.maxArtworkSize else { return nil }

        if artist.source == "folder", artist.imagePath == image.path,
           let date = artist.imageDate, abs(date.timeIntervalSince(modified)) < 1 {
            return nil
        }

        let original = try Data(contentsOf: image)
        guard let data = ImageUtils.compressImage(from: original, source: image.path) else { return nil }
        try storeArtistFolderImage(data, artistId: artist.id, path: image.path, date: modified)
        return ArtistImageChange(name: artist.name, artworkData: data)
    }

    /// Artists whose image may come from a folder, with the folders named after them.
    private func folderArtists() throws -> [FolderArtist] {
        let rows = try dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT a.id, a.name, a.image_source, a.image_url, a.image_updated_at,
                       t.path AS track_path, f.path AS root_path
                FROM artists a
                JOIN track_artists ta ON ta.artist_id = a.id
                JOIN tracks t ON t.id = ta.track_id
                JOIN folders f ON f.id = t.folder_id
                """)
        }

        // Most rows repeat an earlier row's folder, so the path and name work is done once
        // per folder rather than once per row.
        var keys: [String: String] = [:]
        func cachedKey(_ name: String) -> String {
            if let key = keys[name] { return key }
            let key = Self.folderKey(name)
            keys[name] = key
            return key
        }

        var ancestorCache: [TrackLocation: [(key: String, url: URL)]] = [:]
        func ancestors(of location: TrackLocation) -> [(key: String, url: URL)] {
            if let cached = ancestorCache[location] { return cached }
            let root = URL(fileURLWithPath: location.rootPath, isDirectory: true)
                .standardizedFileURL.pathComponents
            var directory = URL(fileURLWithPath: location.directoryPath, isDirectory: true)
                .standardizedFileURL
            var result: [(key: String, url: URL)] = []
            while directory.pathComponents.starts(with: root) {
                result.append((cachedKey(directory.lastPathComponent), directory))
                if directory.pathComponents.count == root.count { break }
                directory = directory.deletingLastPathComponent()
            }
            ancestorCache[location] = result
            return result
        }

        var artists: [Int64: FolderArtist] = [:]
        var visited: [Int64: Set<TrackLocation>] = [:]
        for row in rows {
            let id: Int64 = row["id"]
            let source: String? = row["image_source"]
            if let source, !Self.replaceableSources.contains(source) { continue }

            let location = TrackLocation(
                directoryPath: (row["track_path"] as String as NSString).deletingLastPathComponent,
                rootPath: row["root_path"]
            )
            guard visited[id, default: []].insert(location).inserted else { continue }

            var artist = artists[id] ?? FolderArtist(
                id: id,
                name: row["name"],
                source: source,
                imagePath: row["image_url"],
                imageDate: row["image_updated_at"],
                key: cachedKey(row["name"])
            )

            for ancestor in ancestors(of: location) where ancestor.key == artist.key {
                artist.directories.insert(ancestor.url)
            }
            artists[id] = artist
        }
        return artists.values.sorted { $0.id < $1.id }
    }

    /// Case, accents and punctuation are ignored, as folder names can't hold some
    /// characters: "AC/DC" is often stored as "AC_DC".
    static func folderKey(_ name: String) -> String {
        let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let key = folded.filter { $0.isLetter || $0.isNumber }
        return key.isEmpty ? folded : key
    }

    /// Nil when the directory can't be read.
    private static func directoryContents(_ directory: URL) -> DirectoryContents? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let images = files.filter { AlbumArtFormat.isSupported($0.pathExtension) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let artistImage = artistImageNames.lazy
            .compactMap { name in
                images.first { $0.deletingPathExtension().lastPathComponent.lowercased() == name }
            }
            .first
        let hasAudio = files.contains {
            AudioFormat.supportedExtensions.contains($0.pathExtension.lowercased())
        }
        return DirectoryContents(artistImage: artistImage, hasAudio: hasAudio)
    }

    /// The names of each track's artists, for carrying their images along with the files.
    func artistNames(forTrackIds ids: [Int64]) async throws -> [Int64: [String]] {
        try await dbQueue.read { db in
            var names: [Int64: [String]] = [:]
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = Array(ids[start..<min(start + 500, ids.count)])
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let rows = try Row.fetchAll(db, sql: """
                    SELECT ta.track_id, a.name
                    FROM track_artists ta
                    JOIN artists a ON a.id = ta.artist_id
                    WHERE ta.track_id IN (\(marks))
                    """, arguments: StatementArguments(chunk))
                for row in rows {
                    names[row["track_id"], default: []].append(row["name"])
                }
            }
            return names
        }
    }

    /// Follows folder images that were moved. Without this a stored path into a removed folder
    /// would look like a disconnected drive and never be updated again.
    /// Call while the old folders still exist, so that symlinks in their paths resolve.
    func relocateArtistFolderImages(_ paths: [String: String]) async throws {
        @Sendable func key(_ path: String) -> String {
            let url = URL(fileURLWithPath: path)
            return url.deletingLastPathComponent().resolvingSymlinksInPath()
                .appendingPathComponent(url.lastPathComponent).path
        }
        let moved = Dictionary(paths.map { (key($0.key), $0.value) }) { first, _ in first }
        guard !moved.isEmpty else { return }

        try await dbQueue.write { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, image_url FROM artists WHERE image_source = 'folder' AND image_url IS NOT NULL
                """)
            for row in rows {
                guard let new = moved[key(row["image_url"])] else { continue }
                let id: Int64 = row["id"]
                try db.execute(sql: "UPDATE artists SET image_url = ? WHERE id = ?", arguments: [new, id])
            }
        }
    }

    /// `date` is the image file's modification date, which tells a later pass whether it changed.
    /// Passing nil throughout removes the image and lets it be downloaded again.
    private func storeArtistFolderImage(_ data: Data?, artistId: Int64, path: String?, date: Date?) throws {
        try dbQueue.write { db in
            let previousId = try ArtworkStore.artistArtworkId(artistId, in: db)
            let newId = try data.map { try ArtworkStore.intern($0, in: db) }
            let source: String? = data == nil ? nil : "folder"
            try Artist
                .filter(Artist.Columns.id == artistId)
                .updateAll(
                    db,
                    Artist.Columns.artworkId.set(to: newId),
                    Artist.Columns.imageUrl.set(to: path),
                    Artist.Columns.imageSource.set(to: source),
                    Artist.Columns.imageUpdatedAt.set(to: date),
                    Artist.Columns.updatedAt.set(to: Date())
                )
            if previousId != newId { try ArtworkStore.releaseIfUnused(previousId, in: db) }
        }
    }
}
