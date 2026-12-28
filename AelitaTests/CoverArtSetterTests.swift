import Foundation
import GRDB
import Testing
@testable import Aelita

// Adding a cover from a track's folder, and showing it in the player. Every folder used with
// `chooseTargets` holds exactly one cover file: none or several would open a file picker.

@MainActor
private final class Rig {
    let library: TestLibrary
    let libraryManager: LibraryManager
    let playlists: PlaylistManager
    let playback: PlaybackManager
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AelitaCover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        library = try TestLibrary()
        libraryManager = library.libraryManager()
        playlists = PlaylistManager()
        playlists.libraryManager = libraryManager

        let previous = PlaybackEngine.makeBackend
        let engine = FakePlaybackBackend()
        PlaybackEngine.makeBackend = { engine }
        defer { PlaybackEngine.makeBackend = previous }
        playback = PlaybackManager(libraryManager: libraryManager, playlistManager: playlists)
        playlists.audioPlayer = playback
    }

    func tearDown() {
        playback.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    /// A folder below the temporary one, holding `cover.png` when `image` is given.
    func folder(_ name: String, cover image: Data? = nil) throws -> URL {
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try image?.write(to: folder.appendingPathComponent("cover.png"))
        return folder
    }

    /// A library track backed by a file, since a queue only starts on a file that exists.
    func addTrack(_ title: String, in folder: URL, albumId: Int64? = nil) throws -> Int64 {
        let url = folder.appendingPathComponent("\(title).mp3")
        try Data(title.utf8).write(to: url)
        let id = try library.addTrack(title, albumId: albumId)
        try library.libExec("UPDATE tracks SET path = ? WHERE id = ?", [url.path, id])
        return id
    }

    /// In the order of `ids`.
    func tracks(_ ids: [Int64]) -> [Track] {
        let found = library.manager.getTracks(byIds: ids)
        return ids.compactMap { id in found.first { $0.trackId == id } }
    }
}

extension SharedState {
    @Suite("Cover art setter")
    @MainActor
    struct CoverArtSetterTests {
        @Test("each folder gets one target with its own tracks, and outside files are skipped")
        func targetsAreGroupedByFolder() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let image = try ViewFixture.sampleImage()
            let first = try rig.folder("first", cover: image)
            let second = try rig.folder("second", cover: image)
            let ids = [
                try rig.addTrack("a", in: first),
                try rig.addTrack("b", in: second),
                try rig.addTrack("c", in: first)
            ]
            var tracks = try await rig.libraryManager.databaseManager.getFullTracks(trackIds: ids)
            tracks.sort { ($0.trackId ?? 0) < ($1.trackId ?? 0) }
            let outside = FullTrack(url: try rig.folder("outside", cover: image).appendingPathComponent("x.mp3"))

            let targets = CoverArtSetter.chooseTargets(for: tracks + [outside])

            #expect(targets.map { $0.file.deletingLastPathComponent().lastPathComponent } == ["first", "second"])
            #expect(targets.map { $0.tracks.compactMap(\.trackId) } == [[ids[0], ids[2]], [ids[1]]])
        }

        @Test("saving stores the cover for the whole album")
        func saveCoversAlbum() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let folder = try rig.folder("album", cover: try ViewFixture.sampleImage())
            let albumId = try rig.library.addAlbum("Album", totalTracks: 2)
            let ids = [
                try rig.addTrack("a", in: folder, albumId: albumId),
                try rig.addTrack("b", in: folder, albumId: albumId)
            ]
            let tracks = try await rig.libraryManager.databaseManager.getFullTracks(trackIds: ids)

            let covers = await CoverArtSetter.save(
                CoverArtSetter.chooseTargets(for: tracks),
                libraryManager: rig.libraryManager
            )

            #expect(Set(covers.keys) == Set(ids))
            #expect(try rig.library.libInt("SELECT COUNT(*) FROM albums WHERE artwork_id IS NOT NULL") == 1)
        }

        @Test("a cover file that cannot be read saves nothing")
        func unreadableFile() async throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let folder = try rig.folder("gone")
            let id = try rig.addTrack("a", in: folder)
            let tracks = try await rig.libraryManager.databaseManager.getFullTracks(trackIds: [id])

            let covers = await CoverArtSetter.save(
                [CoverArtSetter.Target(file: folder.appendingPathComponent("missing.png"), tracks: tracks)],
                libraryManager: rig.libraryManager
            )

            #expect(covers.isEmpty)
            #expect(try rig.library.libInt("SELECT COUNT(*) FROM tracks WHERE track_artwork_id IS NOT NULL") == 0)
        }

        @Test("a new cover reaches the playing track and its album, and replaces nothing")
        func installCover() throws {
            let rig = try Rig()
            defer { rig.tearDown() }
            let folder = try rig.folder("queue")
            let albumId = try rig.library.addAlbum("Album", totalTracks: 3)
            var tracks = rig.tracks([
                try rig.addTrack("playing", in: folder, albumId: albumId),
                try rig.addTrack("same album", in: folder, albumId: albumId),
                try rig.addTrack("has art", in: folder, albumId: albumId),
                try rig.addTrack("unrelated", in: folder)
            ])
            let existing = Data([1, 2, 3])
            let added = try ViewFixture.sampleImage()
            tracks[2].setArtworkData(existing)
            rig.playlists.playTrack(tracks[0], fromTracks: tracks)
            let playingId = try #require(tracks[0].trackId)

            rig.playback.installCover(added, trackId: playingId, albumId: albumId)

            #expect(rig.playback.currentTrack?.artworkData == added)
            #expect(rig.playlists.currentQueue.map(\.artworkData) == [added, added, existing, nil])
        }
    }
}
