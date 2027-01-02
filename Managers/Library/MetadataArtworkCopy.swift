//
// MetadataSyncService extension
//
// Copies the library's covers to the files: a `cover.jpg` in each album folder, or a
// picture in every track's tag.
//

import Foundation
import GRDB

struct MetadataCopyOptions {
    enum ArtworkDestination: CaseIterable {
        case albumFolder, trackTags
    }

    var rating = true
    var playStats = true
    var artwork = false
    var overwriteArtwork = false
    var destination = ArtworkDestination.albumFolder

    var copiesStats: Bool { rating || playStats }
    var isEmpty: Bool { !copiesStats && !artwork }

    /// What is really asked for: the overwrite toggle keeps its state while disabled.
    var effective: MetadataCopyOptions {
        var options = self
        options.overwriteArtwork = artwork && overwriteArtwork
        return options
    }
}

/// One cover to be written.
struct ArtworkCopyJob {
    enum Target {
        /// The album folder, and the folders holding its tracks (disc folders differ from it).
        case folder(URL, trackFolders: [URL])
        /// `wasInSync` is whether the file was unchanged since the last scan.
        case track(id: Int64, url: URL, wasInSync: Bool)
    }

    let coverId: Int64
    /// An audio file of the album, whose pictures may hold a larger original of the cover.
    let source: URL
    let target: Target
}

extension MetadataSyncService {
    /// What to write, and how many folders are left alone because their tracks' covers differ.
    func artworkJobs(for destination: MetadataCopyOptions.ArtworkDestination) throws
        -> (jobs: [ArtworkCopyJob], mixedFolders: Int) {
        struct Entry {
            let id: Int64
            let file: URL
            let isOwnFile: Bool
            let ownCover: Int64?
            let albumCover: Int64?
            let scanned: Date?
        }

        let entries = try dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT t.id, t.path, t.source_type, t.source_ref, t.date_modified,
                       t.track_artwork_id, a.artwork_id AS album_artwork_id
                FROM tracks t
                LEFT JOIN albums a ON a.id = t.album_id
                ORDER BY t.path
                """).compactMap { row -> Entry? in
                    let path: String?
                    switch row["source_type"] as String {
                    case "file": path = row["path"]
                    case "cue": path = row["source_ref"]
                    default: path = nil // A server's song has no local file.
                    }
                    guard let path else { return nil }
                    return Entry(
                        id: row["id"],
                        file: URL(fileURLWithPath: path),
                        isOwnFile: row["source_type"] as String == "file",
                        ownCover: row["track_artwork_id"],
                        albumCover: row["album_artwork_id"],
                        scanned: row["date_modified"]
                    )
                }
        }

        switch destination {
        case .trackTags:
            // A CUE track shares its file with others, so it has no tag of its own.
            let jobs = entries.compactMap { entry -> ArtworkCopyJob? in
                guard entry.isOwnFile, let coverId = entry.ownCover ?? entry.albumCover else { return nil }
                let modified = Self.modificationDate(of: entry.file)
                var wasInSync = false
                if let modified, let scanned = entry.scanned {
                    wasInSync = abs(modified.timeIntervalSince(scanned)) <= 1
                }
                return ArtworkCopyJob(
                    coverId: coverId,
                    source: entry.file,
                    target: .track(id: entry.id, url: entry.file, wasInSync: wasInSync)
                )
            }
            return (jobs, 0)

        case .albumFolder:
            let folders = Dictionary(grouping: entries) { entry -> URL in
                let folder = entry.file.deletingLastPathComponent()
                return AlbumArtworkFetcher.isDiscFolder(folder.lastPathComponent)
                    ? folder.deletingLastPathComponent() : folder
            }
            var jobs: [ArtworkCopyJob] = []
            var mixed = 0
            for (folder, tracks) in folders.sorted(by: { $0.key.path < $1.key.path }) {
                // One file speaks for the whole folder, so every track has to agree on it.
                let covers = Set(tracks.map { $0.albumCover ?? $0.ownCover })
                if covers.count == 1, let coverId = covers.first ?? nil {
                    let trackFolders = Set(tracks.map { $0.file.deletingLastPathComponent() })
                    jobs.append(ArtworkCopyJob(
                        coverId: coverId,
                        source: tracks[0].file,
                        target: .folder(folder, trackFolders: trackFolders.sorted { $0.path < $1.path })
                    ))
                } else if covers.contains(where: { $0 != nil }) {
                    mixed += 1
                }
            }
            return (jobs, mixed)
        }
    }

    /// The cover as JPEG, from the largest original that can be found.
    func coverImage(for job: ArtworkCopyJob, maxDimension: CGFloat) async throws -> CoverImage {
        let stored = try await dbQueue.read { db in try ArtworkStore.data(id: job.coverId, in: db) }
        guard let stored,
              let image = await FullSizeCoverLoader.load(shown: stored, trackURL: job.source),
              let cover = ImageUtils.coverImage(image, maxDimension: maxDimension) else {
            throw TagWriteError.io("Couldn't prepare the cover of \(job.source.lastPathComponent)")
        }
        return cover
    }

    /// Writes `cover.jpg`. With `overwrite` it takes the place of every cover file the folder
    /// has; without, a folder that has one is left untouched and this returns false.
    func writeFolderCover(_ job: ArtworkCopyJob, overwrite: Bool) async throws -> Bool {
        guard case let .folder(folder, trackFolders) = job.target else { return false }
        let fileManager = FileManager.default
        // Fails for a disconnected drive, which would otherwise look like a folder without covers.
        _ = try fileManager.contentsOfDirectory(atPath: folder.path)

        let directories = [folder] + trackFolders.filter { $0.path != folder.path }
        func existingCovers() -> [URL] { directories.flatMap { AlbumArtFormat.coverFiles(in: $0) } }
        if !overwrite, !existingCovers().isEmpty { return false }

        let cover = try await coverImage(for: job, maxDimension: CoverImage.folderDimension)
        let existing = existingCovers()
        if !overwrite, !existing.isEmpty { return false }

        // The new file is complete on disk before any old one goes.
        let temporary = folder.appendingPathComponent(".cover.aelita-\(UUID().uuidString).tmp")
        defer { try? fileManager.removeItem(at: temporary) }
        try cover.data.write(to: temporary)

        // Any letter case: on most Macs `Cover.jpg` and `cover.jpg` are the same file.
        let replaced = existing.first {
            $0.deletingLastPathComponent().lastPathComponent == folder.lastPathComponent
                && $0.lastPathComponent.lowercased() == "cover.jpg"
        }
        if let replaced {
            _ = try fileManager.replaceItemAt(replaced, withItemAt: temporary)
        } else {
            try fileManager.moveItem(at: temporary, to: folder.appendingPathComponent("cover.jpg"))
        }
        for file in existing where file != replaced {
            try fileManager.removeItem(at: file)
        }
        return true
    }

    enum TagCoverResult {
        case written, kept, unsupported
    }

    func writeTagCover(_ job: ArtworkCopyJob, overwrite: Bool) async throws -> TagCoverResult {
        guard case let .track(trackId, url, wasInSync) = job.target else { return .unsupported }
        guard TagWriter.supports(url: url) else { return .unsupported }
        if !overwrite, try TagWriter.hasArtwork(at: url) { return .kept }

        let cover = try await coverImage(for: job, maxDimension: CoverImage.tagDimension)
        try TagWriter.applyArtwork(cover, to: url)

        // The library already has this cover. Without this the next scan would read it back as
        // a recompressed copy of the album's, and store it as the track's own.
        if wasInSync, let modified = Self.modificationDate(of: url) {
            try await dbQueue.write { db in
                try db.execute(sql: "UPDATE tracks SET date_modified = ? WHERE id = ?", arguments: [modified, trackId])
            }
        }
        return .written
    }

    private static func modificationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

}
