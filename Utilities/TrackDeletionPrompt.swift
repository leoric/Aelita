import AppKit

/// What to do with the audio files when tracks are deleted from the library.
enum TrackDeletionMode {
    /// Remove the tracks from the library only; the files stay where they are.
    case keepFiles
    /// Remove the tracks from the library and move their files to the Bin.
    case moveToBin
}

/// Entry point for "Delete…" (context menu and delete keys): asks what to do with
/// the files, then deletes.
enum TrackDeletion {
    @MainActor
    static func request(_ tracks: [Track]) {
        guard !tracks.isEmpty,
              let libraryManager = AppCoordinator.shared?.libraryManager else { return }

        let alert = makeAlert(for: tracks, libraryFolders: libraryManager.folders)
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard let mode = Self.mode(for: response) else { return }
            Task { await libraryManager.deleteTracks(tracks, mode: mode) }
        }

        if let window = NSApp.keyWindow {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    /// The choice behind the alert's button, by the order `makeAlert` adds them.
    /// Nil for Cancel and any other way of dismissing it.
    static func mode(for response: NSApplication.ModalResponse) -> TrackDeletionMode? {
        switch response {
        case .alertFirstButtonReturn: return .keepFiles
        case .alertSecondButtonReturn: return .moveToBin
        default: return nil
        }
    }

    @MainActor
    static func makeAlert(for tracks: [Track], libraryFolders: [Folder]) -> NSAlert {
        let alert = NSAlert()
        var details: [String] = []
        var unrelated = false

        if tracks.count == 1, let track = tracks.first {
            alert.messageText = String(localized: "Delete “\(track.title)”?")
            details.append(track.url.path)
        } else {
            alert.messageText = String(localized: "Delete \(tracks.count) tracks?")
            let analysis = TrackPathAnalysis(
                trackURLs: tracks.map(\.url),
                libraryFolderURLs: libraryFolders.map(\.url)
            )
            details.append(analysis.commonDirectory
                ?? String(localized: "The tracks have no location in common."))
            unrelated = !analysis.sharesPathInsideLibraryFolder
            if unrelated {
                details.append(String(localized: """
                    Warning: these tracks have nothing in common in their location inside your \
                    library folder. You are about to delete multiple unrelated tracks.
                    """))
            }
        }

        details.append(String(localized: """
            “Keep in Finder” removes the tracks from the library only; the files stay where they are \
            and WILL be re-added on the next refresh.
            """))
        // CUE and server tracks have no file of their own to bin.
        let keptCount = tracks.filter { !$0.isWritable }.count
        let canBin = keptCount < tracks.count
        if !canBin {
            details.append(String(localized: "“Move to Bin” isn't available: CUE and server tracks have no file of their own."))
        } else if keptCount > 0 {
            details.append(String(
                localized: "“Move to Bin” keeps \(keptCount) tracks: CUE and server tracks have no file of their own."
            ))
        }

        alert.informativeText = details.joined(separator: "\n\n")
        alert.alertStyle = unrelated ? .critical : .warning

        // The least destructive choice is the default button.
        alert.addButton(withTitle: String(localized: "Keep in Finder"))
        let bin = alert.addButton(withTitle: String(localized: "Move to Bin"))
        bin.hasDestructiveAction = true
        bin.isEnabled = canBin
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert
    }
}

/// Entry point for the delete keys in an editable playlist: asks, then removes the tracks
/// from that playlist only.
enum PlaylistRemoval {
    @MainActor
    static func request(_ tracks: [Track], from playlist: Playlist, using playlistManager: PlaylistManager) {
        let name = DefaultPlaylists.displayName(for: playlist)
        let alert = NSAlert()
        if tracks.count == 1, let track = tracks.first {
            alert.messageText = String(localized: "Remove “\(track.title)” from “\(name)”?")
        } else {
            alert.messageText = String(localized: "Remove \(tracks.count) tracks from “\(name)”?")
        }
        alert.addButton(withTitle: String(localized: "Remove")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))

        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            Task { await playlistManager.removeTracksFromPlaylist(tracks: tracks, playlistID: playlist.id) }
        }

        if let window = NSApp.keyWindow {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }
}
