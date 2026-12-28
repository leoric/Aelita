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
        var directories: Set<URL> = []
    }

    private struct DirectoryContents {
        let artistImage: URL?
        let hasAudio: Bool
    }

    /// `artist.*` is preferred over `folder.*`. Album cover names such as `cover` don't count.
    private static let artistImageNames = ["artist", "folder"]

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

        var artists: [Int64: FolderArtist] = [:]
        for row in rows {
            let id: Int64 = row["id"]
            let source: String? = row["image_source"]
            if let source, !Self.replaceableSources.contains(source) { continue }

            var artist = artists[id] ?? FolderArtist(
                id: id,
                name: row["name"],
                source: source,
                imagePath: row["image_url"],
                imageDate: row["image_updated_at"]
            )

            let key = Self.folderKey(artist.name)
            let root = URL(fileURLWithPath: row["root_path"] as String).standardizedFileURL
            var directory = URL(fileURLWithPath: row["track_path"] as String)
                .standardizedFileURL
                .deletingLastPathComponent()
            while directory.pathComponents.starts(with: root.pathComponents) {
                if Self.folderKey(directory.lastPathComponent) == key {
                    artist.directories.insert(directory)
                }
                if directory.pathComponents.count == root.pathComponents.count { break }
                directory = directory.deletingLastPathComponent()
            }
            artists[id] = artist
        }
        return artists.values.sorted { $0.id < $1.id }
    }

    /// Case, accents and punctuation are ignored, as folder names can't hold some
    /// characters: "AC/DC" is often stored as "AC_DC".
    private static func folderKey(_ name: String) -> String {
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
