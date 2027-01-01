//
// DatabaseManager class extension
//
// Mirrors a Subsonic server's songs into the library. Each account has a folder row whose
// path is the account's cache directory, so removing the folder removes the server.
//

import Foundation
import GRDB

extension DatabaseManager {
    func addSubsonicFolder(_ account: SubsonicAccount) async throws -> Folder {
        try FileManager.default.createDirectory(at: account.directory, withIntermediateDirectories: true)
        return try await dbQueue.write { db in
            let path = account.directory.path
            if let existing = try Folder.filter(Folder.Columns.path == path).fetchOne(db) {
                return existing
            }
            var folder = Folder(url: account.directory)
            folder.name = account.displayName
            try folder.insert(db)
            guard let inserted = try Folder.filter(Folder.Columns.path == path).fetchOne(db) else {
                throw DatabaseError.invalidFolderId
            }
            return inserted
        }
    }

    /// The cached file names of a server folder's tracks.
    func subsonicFileNames(in folder: Folder) async throws -> Set<String> {
        guard let folderId = folder.id else { throw DatabaseError.invalidFolderId }
        let tracks = try await dbQueue.read { db in
            try Track.filter(Track.Columns.folderId == folderId).fetchAll(db)
        }
        return Set(tracks.map(\.url.lastPathComponent))
    }

    func renameFolder(_ folder: Folder, to name: String) async throws {
        try await dbQueue.write { db in
            var renamed = folder
            renamed.name = name
            try renamed.update(db)
        }
    }

    func syncSubsonicFolder(_ folder: Folder, account: SubsonicAccount, hardRefresh: Bool) async throws {
        guard let folderId = folder.id, let client = account.client else {
            throw DatabaseError.scanFailed("The password for this server is missing; connect it again")
        }
        // Throws on any failed page, so a half-read server never removes tracks.
        let songs = try await client.allSongs()

        let existing = try await dbQueue.read { db in
            try Track.filter(Track.Columns.folderId == folderId).fetchAll(db)
        }
        if songs.isEmpty, !existing.isEmpty {
            // Most likely the server is rescanning; keep what is there.
            Logger.warning("\(account.displayName) reported no songs; keeping \(existing.count) tracks")
            return
        }
        let existingByPath = Dictionary(existing.map { ($0.url.path, $0) }) { first, _ in first }

        let entries = songs.map { song -> (song: SubsonicSong, url: URL) in
            (song, account.directory.appendingPathComponent(song.fileName, isDirectory: false))
        }
        let present = Set(entries.map(\.url.path))
        try await cleanupAfterTrackRemoval(existing.filter { !present.contains($0.url.path) })

        let changed = entries.filter { entry in
            guard !hardRefresh, let track = existingByPath[entry.url.path] else { return true }
            let song = entry.song
            return track.title != song.title
                || track.artist != (song.artist ?? "Unknown Artist")
                || track.album != (song.album ?? "Unknown Album")
                || track.genre != (song.genre ?? "Unknown Genre")
                || track.trackNumber != song.track
                || track.discNumber != song.discNumber
                || abs(track.duration - (song.duration ?? 0)) > 1
        }

        var covers: [String: Data] = [:]
        let lookupCache = ScanLookupCache()
        var done = 0
        for chunk in changed.chunked(into: 100) {
            for entry in chunk {
                guard let id = entry.song.coverArt, covers[entry.song.albumId ?? id] == nil,
                      let data = try? await client.coverArt(id: id) else { continue }
                covers[entry.song.albumId ?? id] = ImageUtils.compressImage(from: data, source: id) ?? data
            }

            let records = chunk.map { entry in
                subsonicRecord(
                    for: entry.song, at: entry.url, folderId: folderId,
                    artwork: covers[entry.song.albumId ?? entry.song.coverArt ?? ""],
                    existing: existingByPath[entry.url.path]
                )
            }
            try await dbQueue.write { db in
                for (track, metadata) in records {
                    do {
                        if track.trackId == nil {
                            try self.processNewTrack(track, metadata: metadata, in: db, cache: lookupCache)
                        } else {
                            try self.processUpdatedTrack(track, metadata: metadata, in: db, cache: lookupCache)
                        }
                    } catch {
                        Logger.error("Failed to import server song \(track.title): \(error)")
                    }
                }
            }
            done += chunk.count
            updateScanStatus("Processing: \(done)/\(changed.count) files")
        }

        try await updateFolderTrackCount(folder)
        Logger.info("Synced \(account.displayName): \(songs.count) songs, \(changed.count) added or changed")
    }

    private func subsonicRecord(
        for song: SubsonicSong,
        at url: URL,
        folderId: Int64,
        artwork: Data?,
        existing: Track?
    ) -> (FullTrack, TrackMetadata) {
        var metadata = TrackMetadata(url: url)
        metadata.title = song.title
        metadata.artist = song.artist
        metadata.album = song.album
        metadata.albumArtist = song.displayAlbumArtist
        metadata.composer = song.displayComposer
        metadata.genre = song.genre
        metadata.year = song.year.map(String.init)
        metadata.trackNumber = song.track
        metadata.discNumber = song.discNumber
        metadata.duration = song.duration ?? 0
        metadata.bitrate = song.bitRate
        metadata.sampleRate = song.samplingRate
        metadata.channels = song.channelCount
        metadata.bitDepth = song.bitDepth
        metadata.bpm = song.bpm.flatMap { $0 > 0 ? $0 : nil }
        metadata.codec = song.suffix?.uppercased()
        metadata.lossless = ["flac", "wav", "ape", "wv", "aiff", "aif", "tta"].contains(song.suffix?.lowercased() ?? "")
        metadata.artworkData = artwork
        metadata.didInspectArtwork = artwork != nil

        var track = FullTrack(url: url)
        track.source = .subsonic(songId: song.id)
        track.folderId = folderId
        applyMetadataToTrack(&track, from: metadata, at: url)
        // `applyMetadataToTrack` reads these from a cached copy, which may not exist.
        track.fileSize = song.size
        track.dateModified = nil
        track.trackId = existing?.trackId
        track.dateAdded = existing?.dateAdded
        return (track, metadata)
    }
}
