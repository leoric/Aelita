//
// DatabaseManager class extension
//
// Imports the virtual tracks of CUE sheets. Audio properties and artwork come from the
// audio file; names come from the sheet.
//

import Foundation
import GRDB

extension DatabaseManager {
    func processCueTracks(
        _ plans: [CueTrackPlan],
        folderId: Int64,
        artworkPaths: [URL: URL],
        existingTracksByPath: [String: Track],
        storedModDates: [String: Date],
        hardRefresh: Bool
    ) async throws {
        guard !plans.isEmpty else { return }

        func modificationDate(_ url: URL) -> Date {
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
                ?? .distantPast
        }

        let lazyArtwork = LazyArtworkLoader(artworkPaths: artworkPaths)
        let artworkCache = ArtworkCompressionCache()
        let lookupCache = ScanLookupCache()

        for (audioURL, group) in Dictionary(grouping: plans, by: \.audioURL).sorted(by: { $0.key.path < $1.key.path }) {
            let audioDate = modificationDate(audioURL)
            var sheetDates: [URL: Date] = [:]
            for plan in group where sheetDates[plan.cueURL] == nil {
                sheetDates[plan.cueURL] = max(audioDate, modificationDate(plan.cueURL))
            }

            let outdated = group.filter { plan in
                guard !hardRefresh, let existing = existingTracksByPath[plan.url.path],
                      let stored = storedModDates[plan.url.path], let current = sheetDates[plan.cueURL],
                      existing.source == source(of: plan) else { return true }
                return abs(stored.timeIntervalSince(current)) > 1
            }
            guard !outdated.isEmpty else { continue }

            let artwork = await lazyArtwork.getArtwork(for: audioURL.deletingLastPathComponent())
            var fileMetadata = await MetadataEngine.extractMetadata(
                from: audioURL, externalArtwork: artwork.data, artworkCache: artworkCache
            )
            fileMetadata.didInspectArtwork = fileMetadata.didInspectArtwork
                && (fileMetadata.artworkData != nil || artwork.didInspect)
            fileMetadata.canReplaceAlbumArtwork = hardRefresh

            let records = outdated.map { plan in
                cueRecord(
                    for: plan, from: fileMetadata, folderId: folderId,
                    modified: sheetDates[plan.cueURL] ?? audioDate, existing: existingTracksByPath[plan.url.path]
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
                        Logger.error("Failed to import CUE track \(track.title): \(error)")
                    }
                }
            }
        }
    }

    private func source(of plan: CueTrackPlan) -> TrackSource {
        .cue(audioPath: plan.audioURL.path, startMs: plan.track.startMs, endMs: plan.endMs)
    }

    private func cueRecord(
        for plan: CueTrackPlan,
        from file: TrackMetadata,
        folderId: Int64,
        modified: Date,
        existing: Track?
    ) -> (FullTrack, TrackMetadata) {
        let sheet = plan.sheet
        let entry = plan.track
        var metadata = file

        metadata.title = entry.title ?? String(format: "Track %02d", entry.number)
        metadata.artist = entry.performer ?? sheet.performer ?? file.artist
        metadata.albumArtist = sheet.performer ?? file.albumArtist
        metadata.album = sheet.title ?? file.album
        metadata.composer = entry.songwriter ?? sheet.songwriter ?? file.composer
        metadata.genre = sheet.rem["GENRE"] ?? file.genre
        metadata.year = sheet.rem["DATE"] ?? file.year
        metadata.discNumber = sheet.rem["DISCNUMBER"].flatMap { Int($0) } ?? file.discNumber
        metadata.totalDiscs = sheet.rem["TOTALDISCS"].flatMap { Int($0) } ?? file.totalDiscs
        metadata.trackNumber = entry.number
        metadata.totalTracks = sheet.tracks.count

        let segment = AudioSegment(startMs: entry.startMs, endMs: plan.endMs)
        metadata.duration = segment.duration(in: file.duration)

        // These tags describe the whole disc image, not one track of it.
        metadata.rating = nil
        metadata.trim = TrackTrim()
        metadata.sortTitle = nil
        metadata.sortArtist = nil
        metadata.extended = ExtendedMetadata()
        metadata.extended.isrc = entry.isrc
        // The release type is the one disc-wide tag kept: albums are grouped by it.
        metadata.extended.releaseType = file.extended.releaseType

        var track = FullTrack(url: plan.url)
        track.source = source(of: plan)
        track.folderId = folderId
        applyMetadataToTrack(&track, from: metadata, at: plan.url)
        track.dateModified = modified
        let size = (try? plan.audioURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        if let size, file.duration > 0 {
            track.fileSize = Int64(Double(size) * min(metadata.duration / file.duration, 1))
        }
        track.trackId = existing?.trackId
        track.dateAdded = existing?.dateAdded
        return (track, metadata)
    }
}
