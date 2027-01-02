//
// PlaylistManager class extension
//
// Exporting tracks as files: copies the audio files of a selection (flat) or of a whole playlist
// (preserving their folder structure) to a folder of the user's choosing. This is distinct from
// exporting a playlist, which writes an M3U/TOML file that only refers to the tracks.
//

import AppKit
import Foundation

extension PlaylistManager {
    // MARK: - What can be exported

    /// Whether there is a whole file to copy: not for a CUE track, which is part of a file,
    /// or a server song that hasn't been downloaded.
    static func canExport(_ track: Track) -> Bool {
        track.segment == nil && RemoteTrackCache.isReady(track.url)
    }

    static func exportable(_ tracks: [Track]) -> (tracks: [Track], omittedCount: Int) {
        let exportable = tracks.filter(canExport)
        return (exportable, tracks.count - exportable.count)
    }

    private static func reportOmitted(_ count: Int) {
        guard count > 0 else { return }
        NotificationManager.shared.addMessage(
            .info,
            String(localized: "Left \(count) tracks out of the export: they are part of a CUE sheet or not downloaded yet")
        )
    }

    // MARK: - Selection

    /// Ask for a folder and copy the files of `tracks` directly into it, without subfolders.
    func showExportTracksPanel(for tracks: [Track]) {
        // Menu actions are plain closures, so hop to the main actor for the panel.
        Task { @MainActor in
            presentExportTracksPanel(for: tracks)
        }
    }

    @MainActor
    private func presentExportTracksPanel(for tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        let (exportable, omittedCount) = Self.exportable(tracks)
        guard !exportable.isEmpty else {
            // Nothing to copy, so don't ask for a folder.
            Self.reportOmitted(omittedCount)
            return
        }

        let panel = NSOpenPanel()
        panel.title = String(localized: "Export Tracks")
        panel.message = exportable.count == 1
            ? String(localized: "Choose where to copy the track file.")
            : String(localized: "Choose where to copy the \(exportable.count) track files.")
        panel.prompt = String(localized: "Export")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false

        panel.begin { [weak self] response in
            guard response == .OK, let folderURL = panel.url, let self else { return }
            Task { @MainActor in
                self.exportTrackFiles(
                    tracks,
                    to: folderURL,
                    destinationName: folderURL.lastPathComponent,
                    preserveFolderStructure: false
                )
            }
        }
    }

    // MARK: - Playlist

    /// Ask where to export a playlist's tracks and copy them into a folder named after the
    /// playlist (the name can be changed in the panel).
    func showExportPlaylistTracksPanel(for playlist: Playlist) {
        Task { @MainActor in
            // A smart playlist that has not been opened yet still has to be loaded.
            let tracks = await tracksForExport(playlist)
            guard !tracks.isEmpty else {
                NotificationManager.shared.addMessage(
                    .info,
                    String(localized: "'\(DefaultPlaylists.displayName(for: playlist))' has no tracks to export.")
                )
                return
            }
            presentExportPlaylistTracksPanel(for: playlist, tracks: tracks)
        }
    }

    @MainActor
    private func presentExportPlaylistTracksPanel(for playlist: Playlist, tracks: [Track]) {
        let playlistName = DefaultPlaylists.displayName(for: playlist)
        let (exportable, omittedCount) = Self.exportable(tracks)
        guard !exportable.isEmpty else {
            Self.reportOmitted(omittedCount)
            return
        }

        // A save panel is the one standard panel with an editable name that defaults to the
        // playlist name; the chosen "file" is created as a folder instead.
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Tracks")
        panel.message = String(localized: """
            The track files are copied into a folder with this name, keeping their folder structure.
            """)
        panel.prompt = String(localized: "Export")
        panel.nameFieldLabel = String(localized: "Folder:")
        panel.nameFieldStringValue = FilesystemUtils.sanitizeFilename(playlistName)
        panel.canCreateDirectories = true

        panel.begin { [weak self] response in
            guard response == .OK, let folderURL = panel.url, let self else { return }
            Task { @MainActor in
                self.exportTrackFiles(
                    tracks,
                    to: folderURL,
                    destinationName: folderURL.lastPathComponent,
                    preserveFolderStructure: true
                )
            }
        }
    }

    // MARK: - Copying

    /// Create `destination` if needed and copy the tracks' files into it, reporting progress
    /// and the outcome in the notification tray. Returns the copying task, if one was started.
    @MainActor
    @discardableResult
    func exportTrackFiles(
        _ tracks: [Track],
        to destination: URL,
        destinationName: String,
        preserveFolderStructure: Bool
    ) -> Task<Void, Never>? {
        let (exportable, omittedCount) = Self.exportable(tracks)
        guard !exportable.isEmpty else {
            Self.reportOmitted(omittedCount)
            return nil
        }

        do {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        } catch {
            Logger.error("Failed to create export folder '\(destination.path)': \(error)")
            NotificationManager.shared.addMessage(
                .error,
                String(localized: "Failed to export tracks: \(error.localizedDescription)")
            )
            return nil
        }

        let files = TrackFileExporter.plan(
            trackURLs: exportable.map(\.url),
            libraryFolderURLs: libraryManager?.folders.map(\.url) ?? [],
            preserveFolderStructure: preserveFolderStructure
        )

        NotificationManager.shared.startActivity(String(localized: "Exporting tracks…"))
        return Task {
            let summary = await TrackFileExporter.copy(files, to: destination) { completed, total in
                NotificationManager.shared.updateActivityProgress(current: completed, total: total)
            }

            await MainActor.run {
                NotificationManager.shared.stopActivity()
                Self.reportTrackExport(summary, total: files.count, destinationName: destinationName)
                Self.reportOmitted(omittedCount)
            }
        }
    }

    @MainActor
    private static func reportTrackExport(_ summary: TrackFileExporter.Summary, total: Int, destinationName: String) {
        let done = summary.copied + summary.skipped
        if summary.failures.isEmpty {
            NotificationManager.shared.addMessage(
                .info,
                String(localized: "Exported \(done) of \(total) tracks to '\(destinationName)'")
            )
        } else {
            let reason = summary.failures.first?.error.localizedDescription ?? ""
            NotificationManager.shared.addMessage(
                .error,
                String(localized: """
                    Exported \(done) of \(total) tracks to '\(destinationName)'; \
                    \(summary.failures.count) failed: \(reason)
                    """)
            )
        }
    }
}
