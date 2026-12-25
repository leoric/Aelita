import Foundation
import GRDB
import Testing
@testable import Aelita

// Matching the lines of an M3U to library tracks, and writing files without overwriting.

extension SharedState {
    @Suite("Playlist files against the library")
    struct PlaylistFileMatchingTests {
        @Test("absolute, relative, URL-encoded and moved paths are all found")
        @MainActor
        func matching() async throws {
            let library = try TestLibrary()
            let playlists = PlaylistManager()
            let manager = library.libraryManager()
            playlists.libraryManager = manager
            let directory = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("AelitaM3U-\(UUID().uuidString)", isDirectory: true)
                .standardizedFileURL
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }

            let paths = [
                "/Music/abs.mp3",
                directory.appendingPathComponent("sub/rel.mp3").path,
                "/Music/with space.mp3",
                "/Music/elsewhere/moved.mp3"
            ]
            for (index, path) in paths.enumerated() {
                let id = try library.addTrack("T\(index)")
                try library.libExec(
                    "UPDATE tracks SET path = ?, filename = ? WHERE id = ?",
                    [path, URL(fileURLWithPath: path).lastPathComponent, id]
                )
            }
            let file = directory.appendingPathComponent("Mix.m3u")
            try Data("""
                #EXTM3U
                /Music/abs.mp3
                ./sub/rel.mp3
                file:///Music/with%20space.mp3
                D:\\old\\moved.mp3
                /nowhere/lost.mp3
                """.utf8).write(to: file)

            let result = try #require(await playlists.importPlaylists(from: [file]).results.first)

            #expect(result.tracksAdded == 4)
            #expect(result.tracksMissing == ["/nowhere/lost.mp3"])
            #expect(result.hasWarnings)
            let created = await waitUntil {
                playlists.playlists.first { $0.name == "Mix" }?.trackCount == 4
            }
            #expect(created)
        }

        @Test("export keeps an existing file unless asked to replace it")
        @MainActor
        func conflicts() async throws {
            let directory = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("AelitaExport-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let existing = directory.appendingPathComponent("Mix.m3u")
            try Data("mine".utf8).write(to: existing)
            var track = Track(url: URL(fileURLWithPath: "/Music/a.mp3"))
            track.title = "A"
            let playlist = Playlist(name: "Mix", tracks: [track])
            let playlists = PlaylistManager()

            let kept = await playlists.exportPlaylists([playlist], to: directory)

            #expect(kept.successful == 1)
            #expect(try String(contentsOf: existing, encoding: .utf8) == "mine")
            #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("Mix 2.m3u").path))

            _ = await playlists.exportPlaylists([playlist], to: directory, conflictPolicy: .replace)

            #expect(try String(contentsOf: existing, encoding: .utf8).contains("/Music/a.mp3"))
        }
    }
}
