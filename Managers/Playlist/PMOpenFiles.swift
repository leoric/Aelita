//
// PlaylistManager class extension
//
// Plays audio files and M3U playlists opened from Finder. Files in the library play from their
// library records; any other file plays for this session only and is never added to the library.
//

import AppKit
import Foundation

extension PlaylistManager {
    static let playlistFileExtensions: Set<String> = ["m3u", "m3u8"]

    /// One song asked for, and the paths it might be found at.
    private struct OpenEntry {
        let candidates: [String]
        let isFromPlaylist: Bool
    }

    private enum FileAccess {
        case readable, denied, missing

        init(path: String) {
            let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK)
            if descriptor >= 0 {
                close(descriptor)
                self = .readable
            } else {
                self = errno == ENOENT ? .missing : .denied
            }
        }
    }

    /// Replaces the play queue with the opened files, in order, and starts playing.
    func openFiles(_ urls: [URL]) async {
        guard let dbManager = libraryManager?.databaseManager else { return }

        let entries = urls.flatMap(openEntries)
        var tracks: [Track?] = []
        var blocked: [String] = []

        for entry in entries {
            let (track, deniedPath) = await resolve(entry, in: dbManager)
            tracks.append(track)
            if let deniedPath { blocked.append(deniedPath) }
        }

        // The sandbox grants the opened playlist itself, not the files it lists.
        if !blocked.isEmpty, !Task.isCancelled, await requestAccess(to: blocked) {
            for index in entries.indices where tracks[index] == nil {
                tracks[index] = await resolve(entries[index], in: dbManager).track
            }
        }

        // As on import, a playlist entry whose path has gone may match a library file by name.
        let lost = entries.indices.filter { tracks[$0] == nil && entries[$0].isFromPlaylist }
        if !lost.isEmpty {
            let names = lost.map { (entries[$0].candidates[0] as NSString).lastPathComponent }
            let matches = await dbManager.findTracksByFilenames(names)
            for (index, name) in zip(lost, names) {
                tracks[index] = matches[name.lowercased()]
            }
        }

        // A newer open request takes over.
        guard !Task.isCancelled else { return }

        let queue = tracks.compactMap { $0 }
        let skipped = entries.count - queue.count

        await MainActor.run {
            if queue.isEmpty {
                NotificationManager.shared.addMessage(.error, String(localized: "None of the opened files could be played"))
                return
            }
            if skipped > 0 {
                NotificationManager.shared.addMessage(.info, String(localized: "Skipped \(skipped) unavailable files"))
            }
            AppCoordinator.shared?.cancelPlaybackRestoration()
            currentQueueSource = .library
            playTrack(queue[0], fromTracks: queue)
        }
    }

    private func openEntries(for url: URL) -> [OpenEntry] {
        guard Self.playlistFileExtensions.contains(url.pathExtension.lowercased()) else {
            return [OpenEntry(candidates: [url.standardizedFileURL.path], isFromPlaylist: false)]
        }

        guard let content = (try? String(contentsOf: url, encoding: .utf8))
                ?? (try? String(contentsOf: url, encoding: .isoLatin1)) else {
            Logger.error("Failed to read playlist '\(url.lastPathComponent)'")
            return []
        }

        let directory = url.deletingLastPathComponent()
        return parseM3UContent(content).map {
            OpenEntry(
                candidates: generatePathVariations($0, sourceDirectory: directory),
                isFromPlaylist: true
            )
        }
    }

    /// The track for `entry`, or the path the sandbox refused to read.
    private func resolve(
        _ entry: OpenEntry,
        in dbManager: DatabaseManager
    ) async -> (track: Track?, deniedPath: String?) {
        let paths = entry.candidates.filter { $0.hasPrefix("/") }

        for path in paths {
            if let track = await dbManager.findTrackByPath(path) { return (track, nil) }
        }

        var deniedPath: String?
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard AudioFormat.isSupported(url.pathExtension) else { continue }
            switch FileAccess(path: path) {
            case .readable: return (await externalTrack(at: url), nil)
            case .denied: deniedPath = deniedPath ?? path
            case .missing: break
            }
        }
        return (nil, deniedPath)
    }

    /// A track built from the file's own tags. It has no database ID, which keeps it out of
    /// play counts, favorites, playlists and the saved session.
    private func externalTrack(at url: URL) async -> Track {
        let metadata = await MetadataEngine.extractMetadata(from: url)
        var track = Track(url: url)
        track.title = metadata.title?.nilIfEmpty ?? track.title
        track.artist = metadata.artist?.nilIfEmpty ?? track.artist
        track.album = metadata.album?.nilIfEmpty ?? track.album
        track.genre = metadata.genre?.nilIfEmpty ?? track.genre
        track.composer = metadata.composer?.nilIfEmpty ?? track.composer
        track.year = metadata.year?.nilIfEmpty ?? track.year
        track.albumArtist = metadata.albumArtist
        track.trackNumber = metadata.trackNumber
        track.discNumber = metadata.discNumber
        track.duration = HelperUtils.sanitizedDuration(metadata.duration)
        track.lossless = metadata.lossless
        track.codec = metadata.codec
        track.bitrate = metadata.bitrate
        track.sampleRate = metadata.sampleRate
        track.channels = metadata.channels
        track.setArtworkData(metadata.artworkData)
        return track
    }

    /// Asks for the folder holding `paths`. The grant lasts until the app quits.
    @MainActor
    private func requestAccess(to paths: [String]) -> Bool {
        var common = URL(fileURLWithPath: paths[0]).deletingLastPathComponent().pathComponents
        for path in paths.dropFirst() {
            let components = URL(fileURLWithPath: path).deletingLastPathComponent().pathComponents
            common = zip(common, components).prefix { $0 == $1 }.map(\.0)
        }

        let panel = NSOpenPanel()
        panel.message = String(localized: "Allow access to the folder containing the songs in this playlist.")
        panel.prompt = String(localized: "Allow Access")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: NSString.path(withComponents: common))
        NSApp.activate()
        return panel.runModal() == .OK
    }
}
