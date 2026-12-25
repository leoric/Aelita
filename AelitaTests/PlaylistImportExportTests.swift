import Foundation
import Testing
@testable import Aelita

/// Importing and exporting playlist files. There is no library behind these managers, so an
/// imported M3U never matches a track; what they pin down is parsing, naming, and the result
/// reporting the import sheet relies on.
@Suite("Playlist import and export")
struct PlaylistImportExportTests {
    private struct Failure: Error {}

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aelita-playlists-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func write(_ text: String, to name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func importResult(_ name: String, total: Int = 0, added: Int = 0, missing: [String] = [], error: Error? = nil, smart: Bool = false) -> PlaylistImportResult {
        PlaylistImportResult(
            playlistName: name, totalTracksInFile: total, tracksAdded: added, tracksMissing: missing, error: error, isSmartPlaylist: smart
        )
    }

    private func playlistNames(_ manager: PlaylistManager) async -> [String] {
        await MainActor.run { manager.playlists.map(\.name) }
    }

    // MARK: - Result types

    @Test("an import with every track found is a success without warnings")
    func resultSuccess() {
        let result = importResult("Full", total: 3, added: 3)
        #expect(result.isSuccess)
        #expect(!result.hasWarnings)
        #expect(!result.isCompleteFailure)
    }

    @Test("an import with some tracks missing is a success with a warning")
    func resultWarning() {
        let result = importResult("Partial", total: 3, added: 2, missing: ["/a.mp3"])
        #expect(result.isSuccess)
        #expect(result.hasWarnings)
        #expect(!result.isCompleteFailure)
    }

    @Test("an import that matched nothing is a failure, with or without an error")
    func resultFailure() {
        let unmatched = importResult("None", total: 2, added: 0, missing: ["/a.mp3", "/b.mp3"])
        #expect(!unmatched.isSuccess)
        #expect(!unmatched.hasWarnings)
        #expect(unmatched.isCompleteFailure)

        let errored = importResult("Broken", error: Failure())
        #expect(!errored.isSuccess)
        #expect(!errored.hasWarnings)
        #expect(errored.isCompleteFailure)
    }

    @Test("a smart playlist that matches nothing yet still imported")
    func resultSmart() {
        let result = importResult("Smart", added: 0, smart: true)
        #expect(result.isSuccess)
        #expect(!result.isCompleteFailure)
    }

    @Test("an empty file is not a success")
    func resultEmpty() {
        let result = importResult("Empty")
        #expect(!result.isSuccess)
        #expect(!result.isCompleteFailure)
    }

    @Test("bulk results add up the individual outcomes")
    func bulkResults() {
        let bulk = BulkImportResult(results: [
            importResult("Full", total: 2, added: 2),
            importResult("Partial", total: 3, added: 1, missing: ["/x.mp3", "/y.mp3"]),
            importResult("Nothing", total: 4, added: 0, missing: ["/1", "/2", "/3", "/4"]),
            importResult("Broken", error: Failure())
        ])

        #expect(bulk.totalFiles == 4)
        #expect(bulk.successful == 1)
        #expect(bulk.withWarnings == 1)
        #expect(bulk.failed == 2)
        #expect(bulk.totalTracksImported == 3)
        #expect(bulk.totalTracksMissing == 6)
    }

    @Test("bulk export results list the failures with their errors")
    func bulkExportResults() {
        let bulk = BulkExportResult(results: [
            PlaylistExportResult(playlistName: "Good", error: nil),
            PlaylistExportResult(playlistName: "Bad", error: Failure())
        ])

        #expect(bulk.totalPlaylists == 2)
        #expect(bulk.successful == 1)
        #expect(bulk.failed.count == 1)
        #expect(bulk.failed.first?.playlist == "Bad")
        #expect(bulk.failed.first?.error is Failure)
        #expect(PlaylistExportResult(playlistName: "Good", error: nil).isSuccess)
        #expect(!PlaylistExportResult(playlistName: "Bad", error: Failure()).isSuccess)
    }

    @Test("import errors name the file")
    func errorDescriptions() {
        #expect(M3UImportError.fileReadFailed(filename: "a.m3u").errorDescription == "Could not read file 'a.m3u'")
        #expect(M3UImportError.invalidFormat(filename: "b.m3u").errorDescription == "File 'b.m3u' has invalid M3U format")
        #expect(M3UImportError.emptyFile(filename: "c.m3u").errorDescription == "File 'c.m3u' contains no tracks")

        let smart = SmartPlaylistImportError.invalid(filename: "d.toml", reason: "no rules")
        #expect(smart.errorDescription?.contains("d.toml") == true)
        #expect(smart.errorDescription?.contains("no rules") == true)
    }

    @Test("export formats are identified by name")
    func exportFormats() {
        #expect(SmartPlaylistExportFormat.allCases == [.rules, .songs])
        #expect(SmartPlaylistExportFormat.rules.id == "rules")
        #expect(SmartPlaylistExportFormat.songs.id == "songs")
    }

    // MARK: - Importing M3U

    @Test("a file that cannot be read reports it")
    func importUnreadable() async throws {
        let manager = PlaylistManager()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("aelita-\(UUID().uuidString).m3u")

        let result = await manager.importPlaylists(from: [missing])

        let only = try #require(result.results.first)
        #expect(only.playlistName == missing.deletingPathExtension().lastPathComponent)
        #expect(only.isCompleteFailure)
        #expect((only.error as? M3UImportError)?.errorDescription?.contains(missing.lastPathComponent) == true)
    }

    @Test("an M3U with only comments and blank lines is empty")
    func importEmptyM3U() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try write("#EXTM3U\n# a comment\n\n   \n", to: "Nothing.m3u", in: directory)

        let result = await PlaylistManager().importPlaylists(from: [url])

        let only = try #require(result.results.first)
        #expect(only.playlistName == "Nothing")
        #expect(only.totalTracksInFile == 0)
        #expect((only.error as? M3UImportError)?.errorDescription == "File 'Nothing.m3u' contains no tracks")
    }

    @Test("every track line is looked up, and without a library every one is missing")
    func importWithoutLibrary() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try write("""
            #EXTM3U
            #EXTINF:200,Artist - Title
            /Users/me/Music/one.mp3
              /Users/me/Music/two.flac  

            ../relative/three.m4a
            """, to: "Road Trip.m3u", in: directory)

        let manager = PlaylistManager()
        let result = await manager.importPlaylists(from: [url])

        let only = try #require(result.results.first)
        #expect(only.playlistName == "Road Trip")
        #expect(only.totalTracksInFile == 3)
        #expect(only.tracksAdded == 0)
        #expect(only.tracksMissing == ["/Users/me/Music/one.mp3", "/Users/me/Music/two.flac", "../relative/three.m4a"])
        #expect(only.error == nil)
        #expect(only.isCompleteFailure)
        #expect(await playlistNames(manager).isEmpty)
    }

    @Test("a file that is not UTF-8 is read as Latin-1")
    func importLatin1() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var bytes = Data("#EXTM3U\n/tmp/caf".utf8)
        bytes.append(0xE9)
        bytes.append(Data(".mp3\n".utf8))
        let url = directory.appendingPathComponent("Latin.m3u")
        try bytes.write(to: url)

        let result = await PlaylistManager().importPlaylists(from: [url])

        #expect(result.results.first?.tracksMissing == ["/tmp/caf\u{E9}.mp3"])
    }

    @Test("a playlist written by the exporter reads back with the same track list")
    func roundTrip() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tracks = [
            makeTrack(title: "One", artist: "Band", duration: 201.7),
            makeTrack(title: "Two", artist: "Band", duration: 95)
        ]
        let manager = PlaylistManager()

        let exported = await manager.exportPlaylists([Playlist(name: "Mix", tracks: tracks)], to: directory)
        #expect(exported.successful == 1)
        let result = await manager.importPlaylists(from: [directory.appendingPathComponent("Mix.m3u")])

        let only = try #require(result.results.first)
        #expect(only.totalTracksInFile == 2)
        #expect(only.tracksMissing == tracks.map { $0.url.path })
    }

    // MARK: - Importing smart playlists

    private let rulesText = SmartPlaylistTOML.encode(
        name: "Rock Mix",
        criteria: SmartPlaylistCriteria(rules: [.init(field: "genre", condition: .equals, value: "Rock")])
    )

    @Test("a smart playlist file creates a smart playlist under its own name")
    func importSmartPlaylist() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try write(rulesText, to: "whatever.toml", in: directory)
        let manager = PlaylistManager()

        let result = await manager.importPlaylists(from: [url])

        let only = try #require(result.results.first)
        #expect(only.playlistName == "Rock Mix")
        #expect(only.isSmartPlaylist)
        #expect(only.isSuccess)
        #expect(only.error == nil)
        #expect(only.tracksAdded == 0)
        #expect(await playlistNames(manager) == ["Rock Mix"])
    }

    @Test("imported names never clash with existing playlists, whatever their case")
    func importUniqueNames() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try write(rulesText, to: "a.toml", in: directory)
        let second = try write(rulesText.replacingOccurrences(of: "Rock Mix", with: "ROCK MIX"), to: "b.toml", in: directory)
        let third = try write(rulesText, to: "c.toml", in: directory)
        let manager = PlaylistManager()

        let batch = await manager.importPlaylists(from: [first, second])
        let later = await manager.importPlaylists(from: [third])

        #expect(batch.results.map(\.playlistName) == ["Rock Mix", "ROCK MIX 2"])
        #expect(later.results.map(\.playlistName) == ["Rock Mix 3"])
        #expect(await playlistNames(manager).sorted() == ["ROCK MIX 2", "Rock Mix", "Rock Mix 3"])
    }

    @Test("a smart playlist file that cannot be understood is reported, not created")
    func importBrokenSmartPlaylist() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try write("this is = = not toml", to: "Broken.toml", in: directory)
        let manager = PlaylistManager()

        let result = await manager.importPlaylists(from: [url])

        let only = try #require(result.results.first)
        #expect(only.playlistName == "Broken")
        #expect(only.isSmartPlaylist)
        #expect(only.isCompleteFailure)
        #expect((only.error as? SmartPlaylistImportError)?.errorDescription?.contains("Broken.toml") == true)
        #expect(await playlistNames(manager).isEmpty)
    }

    @Test("a mixed batch reports each file on its own")
    func importMixedBatch() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let smart = try write(rulesText, to: "rules.toml", in: directory)
        let songs = try write("/Users/me/a.mp3\n", to: "songs.m3u", in: directory)
        let empty = try write("#EXTM3U\n", to: "empty.m3u", in: directory)

        let result = await PlaylistManager().importPlaylists(from: [smart, songs, empty])

        #expect(result.totalFiles == 3)
        #expect(result.successful == 1)
        #expect(result.failed == 2)
        #expect(await PlaylistManager().importPlaylists(from: []).totalFiles == 0)
    }

    // MARK: - Exporting

    @Test("an M3U lists each track with its duration, name and path")
    func exportM3UContent() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tracks = [
            makeTrack(title: "One", artist: "Band", duration: 200.9),
            makeTrack(title: "Two", artist: "Other", duration: 61)
        ]

        let result = await PlaylistManager().exportPlaylists([Playlist(name: "Road Trip", tracks: tracks)], to: directory)

        #expect(result.successful == 1)
        let content = try String(contentsOf: directory.appendingPathComponent("Road Trip.m3u"), encoding: .utf8)
        #expect(content == [
            "#EXTM3U",
            "#EXTINF:200,Band - One", tracks[0].url.path,
            "#EXTINF:61,Other - Two", tracks[1].url.path
        ].joined(separator: "\r\n"))
    }

    @Test("a smart playlist can be exported as the songs it holds")
    func exportSmartAsSongs() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let track = makeTrack(title: "Held", artist: "Band", duration: 120)
        var smart = Playlist(name: "Mix", criteria: SmartPlaylistCriteria())
        smart.tracks = [track]

        let result = await PlaylistManager().exportPlaylists([smart], to: directory, smartFormat: .songs)

        #expect(result.successful == 1)
        let content = try String(contentsOf: directory.appendingPathComponent("Mix.m3u"), encoding: .utf8)
        #expect(content.contains("#EXTINF:120,Band - Held"))
        #expect(content.contains(track.url.path))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("Mix.toml").path))
    }

    @Test("names that cannot be filenames are cleaned before export")
    func exportFileNamesSanitized() {
        let manager = PlaylistManager()
        let names = manager.exportFileNames(
            for: [Playlist(name: "A/B: C"), Playlist(name: "   "), Playlist(name: "???")],
            smartFormat: .rules
        )
        #expect(names == ["A_B_ C.m3u", "Untitled.m3u", "___.m3u"])
    }

    @Test("a folder that cannot be written to reports each playlist as failed")
    func exportFailure() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("aelita-nope-\(UUID().uuidString)")
        let tracks = [makeTrack(title: "One")]

        let result = await PlaylistManager().exportPlaylists(
            [Playlist(name: "Songs", tracks: tracks), Playlist(name: "Rules", criteria: SmartPlaylistCriteria())],
            to: missing
        )

        #expect(result.totalPlaylists == 2)
        #expect(result.successful == 0)
        #expect(result.failed.map { $0.playlist } == ["Songs", "Rules"])
    }
}
