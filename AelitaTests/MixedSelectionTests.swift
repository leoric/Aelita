import Foundation
import Testing
@testable import Aelita

// An action on a selection applies to the tracks that support it, leaves the rest alone
// and says so.

/// Whether a notification with this title arrives after the first `count`.
private func notified(_ title: String, after count: Int) async -> Bool {
    await waitUntil { NotificationManager.shared.messages.dropFirst(count).contains { $0.title == title } }
}

private func cueTrack(in directory: URL, extension ext: String = "flac") -> Track {
    var track = Track(url: directory.appendingPathComponent("album.cue/01.\(ext)"))
    let audio = directory.appendingPathComponent("disc.\(ext)").path
    track.source = .cue(audioPath: audio, startMs: 0, endMs: 1000)
    return track
}

private func serverTrack(_ url: URL) -> Track {
    var track = Track(url: url)
    track.source = .subsonic(songId: url.deletingPathExtension().lastPathComponent)
    return track
}

extension SharedState {
    @Suite("Mixed selections")
    struct MixedSelectionTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        private func temporaryDirectory() throws -> URL {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        @Test("export copies whole files and reports the CUE tracks and missing server songs")
        @MainActor
        func export() async throws {
            let directory = try temporaryDirectory()
            let cache = RemoteTrackCache.root.appendingPathComponent("test-\(UUID().uuidString)")
            defer {
                try? FileManager.default.removeItem(at: directory)
                try? FileManager.default.removeItem(at: cache)
            }
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            let wav = directory.appendingPathComponent("a.wav")
            let downloaded = cache.appendingPathComponent("here.flac")
            for url in [wav, downloaded, directory.appendingPathComponent("disc.flac")] {
                try Data("audio".utf8).write(to: url)
            }
            let tracks = [
                Track(url: wav), cueTrack(in: directory), serverTrack(downloaded),
                serverTrack(cache.appendingPathComponent("missing.flac"))
            ]
            let destination = directory.appendingPathComponent("out")
            let before = NotificationManager.shared.messages.count

            let task = PlaylistManager().exportTrackFiles(
                tracks, to: destination, destinationName: "out", preserveFolderStructure: false
            )
            await task?.value

            let copied = try FileManager.default.contentsOfDirectory(atPath: destination.path)
            #expect(copied.sorted() == ["a.wav", "here.flac"])
            let omitted = String(
                localized: "Left \(2) tracks out of the export: they are part of a CUE sheet or not downloaded yet"
            )
            #expect(await notified(omitted, after: before))
        }

        @Test("export with nothing to copy creates nothing and says why")
        @MainActor
        func nothingToExport() async throws {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let destination = directory.appendingPathComponent("out")
            let before = NotificationManager.shared.messages.count

            let task = PlaylistManager().exportTrackFiles(
                [cueTrack(in: directory)], to: destination, destinationName: "out", preserveFolderStructure: false
            )

            #expect(task == nil)
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            let omitted = String(
                localized: "Left \(1) tracks out of the export: they are part of a CUE sheet or not downloaded yet"
            )
            #expect(await notified(omitted, after: before))
        }

        @Test("a tag edit writes and undoes only the editable tracks")
        @MainActor
        func tagEdit() async throws {
            let files = try TaggedFiles()
            let mp3 = try await files.scan([.mp3])
            files.manager.tracks = mp3
            let wav = files.directory.appendingPathComponent("a.wav")
            let disc = files.directory.appendingPathComponent("disc.flac")
            for url in [wav, disc] { try Data("untouched".utf8).write(to: url) }
            let selection = mp3 + [Track(url: wav), cueTrack(in: files.directory)]
            let before = NotificationManager.shared.messages.count

            let result = await files.manager.applyTagEdit(TagEdit(title: "Fresh Title"), to: selection)
            await files.manager.tagEditTail?.value

            #expect(result.updatedCount == 1)
            #expect(result.skippedCount == 2)
            #expect(try files.column("title") == ["Fresh Title"])
            for url in [wav, disc] { #expect(try Data(contentsOf: url) == Data("untouched".utf8)) }
            #expect(files.manager.lastTagEdit?.entries.map(\.track.url) == mp3.map(\.url))
            let skipped = String(localized: "Skipped \(2) tracks: their format can't be edited")
            #expect(await notified(skipped, after: before))

            let undone = await files.manager.undoLastTagEdit()
            await files.manager.tagEditTail?.value

            #expect(undone.updatedCount == 1)
            #expect(try files.column("title") == ["Old"])
        }

        @Test("the tag fields show the values of the editable tracks only")
        func tagFields() {
            var editable = FullTrack(url: URL(fileURLWithPath: "/m/a.mp3"))
            editable.title = "Shared"
            var other = FullTrack(url: URL(fileURLWithPath: "/m/b.wav"))
            other.title = "Different"

            let form = TagForm(fullTracks: [editable, other])

            #expect(form.values[.title] == "Shared")
            #expect(!form.mixedFields.contains(.title))
        }

        @Test("the delete prompt says what Move to Bin will keep, and disables it when that is all")
        @MainActor
        func deletePrompt() {
            let cue = cueTrack(in: URL(fileURLWithPath: "/m"))
            let file = Track(url: URL(fileURLWithPath: "/m/a.mp3"))
            let kept = String(
                localized: "“Move to Bin” keeps \(1) tracks: CUE and server tracks have no file of their own."
            )
            let unavailable = String(
                localized: "“Move to Bin” isn't available: CUE and server tracks have no file of their own."
            )

            let mixed = TrackDeletion.makeAlert(for: [file, cue], libraryFolders: [])
            #expect(mixed.informativeText.contains(kept))
            #expect(mixed.buttons[1].isEnabled)

            let virtual = TrackDeletion.makeAlert(for: [cue], libraryFolders: [])
            #expect(virtual.informativeText.contains(unavailable))
            #expect(!virtual.buttons[1].isEnabled)

            let plain = TrackDeletion.makeAlert(for: [file], libraryFolders: [])
            #expect(!plain.informativeText.contains(unavailable))
            #expect(plain.buttons[1].isEnabled)
        }

        @Test("Export is greyed out only when no selected track can be exported")
        @MainActor
        func exportMenuItem() {
            let cue = cueTrack(in: URL(fileURLWithPath: "/m"))
            let file = Track(url: URL(fileURLWithPath: "/m/a.mp3"))

            let virtual = TrackContextMenu.createExportItem(for: [cue], playlistManager: PlaylistManager())
            let mixed = TrackContextMenu.createExportItem(for: [cue, file], playlistManager: PlaylistManager())

            if case .unavailable = virtual {} else { Issue.record("should be greyed out") }
            if case .button = mixed {} else { Issue.record("should be available") }
        }

        @Test("a playlist's Export Tracks is greyed out once its tracks are known to be unexportable")
        @MainActor
        func playlistExportMenuItem() throws {
            let manager = try TestLibrary().libraryManager()
            let cue = cueTrack(in: URL(fileURLWithPath: "/m"))
            let file = Track(url: URL(fileURLWithPath: "/m/a.mp3"))
            func exportItem(_ tracks: [Track]) throws -> ContextMenuItem {
                let items = PlaylistMenuBuilder.items(
                    for: Playlist(name: "P", tracks: tracks),
                    libraryManager: manager, playlistManager: PlaylistManager(), onDelete: {}
                )
                return try #require(items.first { $0.title == String(localized: "Export Tracks…") })
            }

            if case .unavailable = try exportItem([cue]) {} else { Issue.record("should be greyed out") }
            if case .button = try exportItem([cue, file]) {} else { Issue.record("should be available") }
            // Not loaded yet, so there is no telling.
            if case .button = try exportItem([]) {} else { Issue.record("should be available") }
        }

        @Test("moving to the Bin removes what it can and reports the CUE tracks it kept")
        @MainActor
        func delete() async throws {
            let library = try TestLibrary()
            let cue = try library.addTrack("cue")
            let file = try library.addTrack("file")
            try library.libExec(
                "UPDATE tracks SET source_type = 'cue', source_ref = '/m/disc.flac', segment_start_ms = 0 WHERE id = ?",
                [cue]
            )
            let manager = library.libraryManager()
            let tracks = library.manager.getTracks(byIds: [cue, file])
            try #require(tracks.count == 2)
            let before = NotificationManager.shared.messages.count

            await manager.deleteTracks(tracks, mode: .moveToBin)

            #expect(library.manager.getTracks(byIds: [cue, file]).compactMap(\.trackId) == [cue])
            #expect(await notified(String(localized: "Deleted 1 track"), after: before))
            let kept = String(localized: "Kept \(1) CUE or server tracks: Move to Bin doesn't apply to them")
            #expect(await notified(kept, after: before))
            // Keeping them is expected, so nothing is reported as an error.
            let added = NotificationManager.shared.messages.dropFirst(before)
            #expect(!added.contains { $0.type == .error })
        }
    }
}
