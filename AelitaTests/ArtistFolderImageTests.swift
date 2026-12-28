import Foundation
import GRDB
import Testing
@testable import Aelita

private struct Artists {
    let library: TestLibrary
    let root: URL

    init() throws {
        library = try TestLibrary()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AelitaArtists-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try library.libExec("UPDATE folders SET path = ?", [root.path])
    }

    func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    func file(_ path: String, _ data: Data = Data([1])) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: url)
        return url
    }

    func track(_ path: String, by artist: String) throws {
        let url = try file(path)
        let id = try library.addTrack(url.lastPathComponent, artist: artist)
        try library.libExec("UPDATE tracks SET path = ? WHERE id = ?", [url.path, id])
        try library.libLinkTrack(id, toArtist: try library.libArtist(artist))
    }

    func sources() throws -> Int {
        try library.libInt("SELECT COUNT(*) FROM artists WHERE image_source = 'folder'")
    }
}

extension SharedState {
    @Suite("Artist folder images")
    @MainActor
    struct ArtistFolderImageTests {
        @Test("the image in the artist's folder is used once, and removed with the file")
        func appliedAndRemoved() throws {
            let artists = try Artists()
            defer { artists.tearDown() }
            try artists.track("AC_DC/Album/01.flac", by: "AC/DC")
            let image = try artists.file("AC_DC/folder.png", try ViewFixture.sampleImage())

            let added = artists.library.manager.applyArtistFolderImages()
            #expect(added.map(\.name) == ["AC/DC"])
            #expect(added.first?.artworkData != nil)
            #expect(try artists.sources() == 1)
            #expect(artists.library.manager.applyArtistFolderImages().isEmpty)

            try FileManager.default.removeItem(at: image)
            let removed = artists.library.manager.applyArtistFolderImages()
            #expect(removed.count == 1)
            #expect(removed.first?.artworkData == nil)
            #expect(try artists.sources() == 0)
        }

        @Test("an album cover is not taken for the artist")
        func albumCoverIgnored() throws {
            let artists = try Artists()
            defer { artists.tearDown() }
            let image = try ViewFixture.sampleImage()
            // A self-titled album with no artist folder above it.
            try artists.track("Band/01.flac", by: "Band")
            try artists.file("Band/folder.png", image)
            // An artist folder's image for somebody else's track.
            try artists.track("Other/Album/01.flac", by: "Guest")
            try artists.file("Other/folder.png", image)

            #expect(artists.library.manager.applyArtistFolderImages().isEmpty)
        }

        @Test(
            "only automatic images are replaced",
            arguments: [("tmdb", true), ("musicbrainz", true), ("picked", false),
                        ("manual", false), ("url", false), ("deleted", false)]
        )
        func userChoicesKept(source: String, replaced: Bool) throws {
            let artists = try Artists()
            defer { artists.tearDown() }
            try artists.track("Band/Album/01.flac", by: "Band")
            try artists.file("Band/folder.png", try ViewFixture.sampleImage())
            try artists.library.libExec("UPDATE artists SET image_source = ?", [source])

            #expect(artists.library.manager.applyArtistFolderImages().isEmpty != replaced)
        }
    }
}
