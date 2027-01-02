import AppKit
import Foundation
import GRDB
import Testing
@testable import Aelita

// "Copy metadata from library to files": the pictures, and what each choice leaves alone.

// Values that can throw are read into constants first: `#expect` can't take `try` in every context.

/// The writers never decode the picture, so any bytes will do.
private func picture(_ mark: UInt8) -> CoverImage {
    CoverImage(data: Data([0xFF, 0xD8] + [UInt8](repeating: mark, count: 64)), width: 8, height: 8)
}

/// A library whose files live in a temporary folder.
private struct CopyFixture {
    let library: TestLibrary
    let root: URL

    init() throws {
        library = try TestLibrary()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AelitaCopy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    func url(_ path: String) -> URL {
        root.appendingPathComponent(path)
    }

    /// A one-track album whose file is at `path`.
    @discardableResult
    func addAlbum(_ title: String, at path: String, data: Data = Data([1])) throws -> (albumId: Int64, trackId: Int64) {
        let seeded = try library.libSeedAlbum(title, artist: "Artist of \(title)", trackCount: 1)
        let file = url(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: file)
        try library.libExec("UPDATE tracks SET path = ? WHERE id = ?", [file.path, seeded.trackIds[0]])
        return (seeded.albumId, seeded.trackIds[0])
    }

    func setCover(_ data: Data, albumId: Int64) throws {
        let stored = library.manager.storeMissingAlbumArtwork(data, albumId: albumId, url: nil)
        try #require(stored)
    }

    func run(_ options: MetadataCopyOptions) async throws -> MetadataSyncService.ForceWriteResult {
        let outcome = try await library.manager.fileSync.forceWriteStats(options: options)
        return try #require(outcome)
    }

    func files(in path: String) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: url(path).path))
    }
}

private func artworkOnly(
    overwrite: Bool = false,
    to destination: MetadataCopyOptions.ArtworkDestination = .albumFolder
) -> MetadataCopyOptions {
    MetadataCopyOptions(
        rating: false, playStats: false, artwork: true, overwriteArtwork: overwrite, destination: destination
    )
}

@Suite("Metadata copy")
@MainActor
struct ArtworkCopyTests {
    // MARK: - Tag writers

    @Test("a new cover takes the old one's place in the tag", arguments: Fixture.allCases)
    func writerReplaces(fixture: Fixture) throws {
        let sandbox = try CopyFixture()
        defer { sandbox.tearDown() }
        let url = sandbox.url("song.\(fixture.rawValue)")
        try fixture.data.write(to: url)

        let before = try TagWriter.hasArtwork(at: url)
        #expect(!before)
        try TagWriter.applyArtwork(picture(1), to: url)
        try TagWriter.applyArtwork(picture(2), to: url)
        let after = try TagWriter.hasArtwork(at: url)
        #expect(after)

        let bytes = try Data(contentsOf: url)
        // Opus stores the picture as Base64 text.
        func stored(_ cover: CoverImage) -> Data {
            fixture == .opus ? Data(cover.vorbisComment.data) : cover.data
        }
        #expect(bytes.range(of: stored(picture(1))) == nil)
        #expect(bytes.range(of: stored(picture(2))) != nil)
        // Opus splits its audio into pages, so only the others hold it in one piece.
        if fixture != .opus {
            #expect(bytes.range(of: Data(Fixture.audio)) != nil)
        }
    }

    @Test("an MP3 with only an ID3v1 tag is left as it is")
    func id3v1Only() throws {
        let sandbox = try CopyFixture()
        defer { sandbox.tearDown() }
        let url = sandbox.url("old.mp3")
        let original = Data(Fixture.audio + Array("TAG".utf8) + [UInt8](repeating: 0, count: 125))
        try original.write(to: url)

        #expect(throws: TagWriteError.self) { try TagWriter.applyArtwork(picture(1), to: url) }
        let bytes = try Data(contentsOf: url)
        #expect(bytes == original)
    }

    @Test("a back cover survives a new front cover")
    func backCoverKept() {
        var block = picture(1).pictureBlock
        block[3] = 4 // picture type: back cover
        let value = Data(block).base64EncodedString()
        let back = ID3v2Frame(
            id: CoverImage.vorbisKey, flags: 0, data: Array("\(CoverImage.vorbisKey)=\(value)".utf8)
        )
        var comments = [back, picture(2).vorbisComment]

        CoverImage.removeFrontCovers(from: &comments)

        #expect(comments.map(\.data) == [back.data])
    }

    // MARK: - JPEG

    @Test(
        "covers are shrunk to the limit and never enlarged",
        arguments: [(2000, 1000, 1200, 600), (300, 200, 300, 200)]
    )
    func size(width: Int, height: Int, expectedWidth: Int, expectedHeight: Int) throws {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(context.makeImage()) // fully transparent

        let cover = try #require(ImageUtils.coverImage(image, maxDimension: CoverImage.tagDimension))

        #expect(cover.width == expectedWidth)
        #expect(cover.height == expectedHeight)
        #expect(cover.data.starts(with: [0xFF, 0xD8]))
        let bitmap = try #require(NSBitmapImageRep(data: cover.data))
        let corner = try #require(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
        // Transparency turns white, not black.
        #expect(corner.brightnessComponent > 0.95)
    }

    // MARK: - Album folder

    @Test("without overwriting, a folder that has a cover is not touched")
    func folderKept() async throws {
        let sandbox = try CopyFixture()
        defer { sandbox.tearDown() }
        let album = try sandbox.addAlbum("Record", at: "Record/01.flac")
        try sandbox.setCover(try ViewFixture.sampleImage(), albumId: album.albumId)
        try Data([7]).write(to: sandbox.url("Record/folder.png"))

        let result = try await sandbox.run(artworkOnly())

        #expect(result.artworkKept == 1)
        #expect(result.artworkWritten == 0)
        let files = try sandbox.files(in: "Record")
        #expect(files == ["01.flac", "folder.png"])
        let cover = try Data(contentsOf: sandbox.url("Record/folder.png"))
        #expect(cover == Data([7]))
    }

    @Test(
        "overwriting leaves exactly one cover",
        arguments: [[], ["cover.jpg"], ["Cover.jpg"], ["folder.png", "front.jpg"], ["cover.jpg", "folder.png"]]
    )
    func folderOverwritten(existing: [String]) async throws {
        let sandbox = try CopyFixture()
        defer { sandbox.tearDown() }
        let album = try sandbox.addAlbum("Record", at: "Record/01.flac")
        try sandbox.setCover(try ViewFixture.sampleImage(), albumId: album.albumId)
        for name in existing {
            try Data([7]).write(to: sandbox.url("Record/\(name)"))
        }

        let result = try await sandbox.run(artworkOnly(overwrite: true))

        #expect(result.artworkWritten == 1)
        let covers = try sandbox.files(in: "Record").subtracting(["01.flac"])
        #expect(covers.map { $0.lowercased() } == ["cover.jpg"])
        let name = try #require(covers.first)
        let bytes = try Data(contentsOf: sandbox.url("Record/\(name)"))
        #expect(bytes.starts(with: [0xFF, 0xD8]))
    }

    @Test("disc folders share one cover in the album folder")
    func discFolders() async throws {
        let sandbox = try CopyFixture()
        defer { sandbox.tearDown() }
        let album = try sandbox.addAlbum("Record", at: "Record/CD1/01.flac")
        let second = try sandbox.addAlbum("Other", at: "Record/CD2/01.flac")
        try sandbox.library.libExec("UPDATE tracks SET album_id = ? WHERE id = ?", [album.albumId, second.trackId])
        try sandbox.setCover(try ViewFixture.sampleImage(), albumId: album.albumId)
        try Data([7]).write(to: sandbox.url("Record/CD2/folder.jpg"))

        let result = try await sandbox.run(artworkOnly(overwrite: true))

        #expect(result.artworkWritten == 1)
        let top = try sandbox.files(in: "Record")
        #expect(top == ["CD1", "CD2", "cover.jpg"])
        let disc = try sandbox.files(in: "Record/CD2")
        #expect(disc == ["01.flac"])
    }

    @Test("a folder holding different covers gets no cover file")
    func mixedFolder() async throws {
        let sandbox = try CopyFixture()
        defer { sandbox.tearDown() }
        let first = try sandbox.addAlbum("One", at: "Loose/01.flac")
        let second = try sandbox.addAlbum("Two", at: "Loose/02.flac")
        try sandbox.setCover(Data([1, 1]), albumId: first.albumId)
        try sandbox.setCover(Data([2, 2]), albumId: second.albumId)

        let result = try await sandbox.run(artworkOnly(overwrite: true))

        #expect(result.mixedFolders == 1)
        #expect(result.artworkWritten == 0)
        let files = try sandbox.files(in: "Loose")
        #expect(files == ["01.flac", "02.flac"])
    }

    // MARK: - Track tags

    @Test("embedded art is replaced only when overwriting", arguments: [false, true])
    func tags(overwrite: Bool) async throws {
        let sandbox = try CopyFixture()
        defer { sandbox.tearDown() }
        let album = try sandbox.addAlbum("Record", at: "01.flac", data: Fixture.flac.data)
        try sandbox.setCover(try ViewFixture.sampleImage(), albumId: album.albumId)
        let file = sandbox.url("01.flac")
        try TagWriter.applyArtwork(picture(1), to: file)

        let result = try await sandbox.run(artworkOnly(overwrite: overwrite, to: .trackTags))

        #expect(result.artworkWritten == (overwrite ? 1 : 0))
        #expect(result.artworkKept == (overwrite ? 0 : 1))
        let bytes = try Data(contentsOf: file)
        #expect((bytes.range(of: picture(1).data) == nil) == overwrite)
        let names = try sandbox.files(in: "")
        #expect(names == ["01.flac"])
    }

    @Test(
        "only a file the library was up to date with is marked as scanned",
        arguments: [true, false]
    )
    func scanDate(wasInSync: Bool) async throws {
        let sandbox = try CopyFixture()
        defer { sandbox.tearDown() }
        let album = try sandbox.addAlbum("Record", at: "01.flac", data: Fixture.flac.data)
        try sandbox.setCover(try ViewFixture.sampleImage(), albumId: album.albumId)
        let file = sandbox.url("01.flac")
        // An hour back, so that the write visibly changes the date.
        let modified = Date().addingTimeInterval(-3600)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        let scanned = wasInSync ? modified : Date(timeIntervalSince1970: 0)
        try sandbox.library.libExec("UPDATE tracks SET date_modified = ?", [scanned])

        _ = try await sandbox.run(artworkOnly(to: .trackTags))

        let stored = try await sandbox.library.queue.read { db in
            try Date.fetchOne(db, sql: "SELECT date_modified FROM tracks")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let written = try #require(attributes[.modificationDate] as? Date)
        let expected = wasInSync ? written : scanned
        let difference = try #require(stored).timeIntervalSince(expected)
        #expect(abs(difference) < 1)
    }

    // MARK: - Rating and play stats

    @Test("each statistics toggle writes only its own values", arguments: [true, false])
    func statistics(copiesRating: Bool) async throws {
        let sandbox = try CopyFixture()
        defer { sandbox.tearDown() }
        try sandbox.addAlbum("Record", at: "01.flac", data: Fixture.flac.data)
        try sandbox.library.libExec("UPDATE tracks SET rating = 4, play_count = 9")
        let file = sandbox.url("01.flac")
        // The file disagrees about whatever is not being copied.
        let other = copiesRating ? TrackStats(playCount: 20) : TrackStats(rating: 1)
        try TagWriter.applyStats(other, to: file)

        _ = try await sandbox.run(MetadataCopyOptions(rating: copiesRating, playStats: !copiesRating))

        let written = try TagWriter.loadStats(from: file)
        #expect(written.rating == (copiesRating ? 4 : 1))
        #expect(written.playCount == (copiesRating ? 20 : 9))
        let rating = try sandbox.library.libInt("SELECT rating FROM tracks")
        let plays = try sandbox.library.libInt("SELECT play_count FROM tracks")
        #expect(rating == 4)
        #expect(plays == 9)
    }
}

// MARK: - The window and its results

extension SharedState {
    @Suite("Metadata copy window and messages")
    @MainActor
    struct MetadataCopyUITests {
        @Test("the window lays out with artwork off and on")
        func window() async throws {
            let view = try await ViewFixture()
            try await view.render(CopyMetadataSheet(libraryManager: view.libraryManager))
            try await view.render(CopyMetadataSheet(
                libraryManager: view.libraryManager,
                options: MetadataCopyOptions(artwork: true, overwriteArtwork: true, destination: .trackTags)
            ))
        }

        @Test("overwrite counts only while artwork is copied")
        func effectiveOptions() {
            var options = MetadataCopyOptions(overwriteArtwork: true)
            #expect(!options.effective.overwriteArtwork)
            options.artwork = true
            #expect(options.effective.overwriteArtwork)
        }

        @Test("there is nothing to copy with every toggle off")
        func nothingSelected() {
            var options = MetadataCopyOptions(rating: false, playStats: false)
            #expect(options.isEmpty)
            options.artwork = true
            #expect(!options.isEmpty)
        }

        /// Runs the copy as the window does and checks that each message arrives.
        private func expect(
            _ titles: [String],
            from fixture: CopyFixture,
            options: MetadataCopyOptions
        ) async {
            let notifications = NotificationManager.shared
            let savedMessages = notifications.messages
            let savedDefaults = SavedDefaults(["NotificationTrayMessages"])
            notifications.messages = []
            defer {
                notifications.messages = savedMessages
                savedDefaults.restore()
            }
            let manager = fixture.library.libraryManager()

            manager.forceWriteStatistics(options: options)
            let finished = await waitUntil {
                Set(titles).isSubset(of: Set(notifications.messages.map(\.title)))
            }

            #expect(finished, "\(notifications.messages.map(\.title))")
            #expect(manager.lastStatisticsWriteOutcome?.hadErrors == true)
        }

        @Test("saving cover files reports what was written, kept, skipped and failed")
        func folderMessages() async throws {
            let sandbox = try CopyFixture()
            defer { sandbox.tearDown() }
            let cover = try ViewFixture.sampleImage()

            let written = try sandbox.addAlbum("Written", at: "Written/01.flac")
            let kept = try sandbox.addAlbum("Kept", at: "Kept/01.flac")
            try Data([7]).write(to: sandbox.url("Kept/folder.png"))
            let first = try sandbox.addAlbum("One", at: "Mixed/01.flac")
            let second = try sandbox.addAlbum("Two", at: "Mixed/02.flac")
            let gone = try sandbox.addAlbum("Gone", at: "Gone/01.flac")
            try FileManager.default.removeItem(at: sandbox.url("Gone"))
            for album in [written, kept, first, gone] {
                try sandbox.setCover(cover, albumId: album.albumId)
            }
            try sandbox.setCover(Data([2, 2]), albumId: second.albumId)

            await expect(
                [
                    String(localized: "Saved cover.jpg in \(1) folders"),
                    String(localized: "Left existing artwork in place: \(1)"),
                    String(localized: "Skipped \(1) folders whose tracks have different covers"),
                    String(localized: "Could not copy artwork: \(1) failures")
                ],
                from: sandbox,
                options: artworkOnly()
            )
        }

        @Test("embedding covers reports unsupported and missing files")
        func tagMessages() async throws {
            let sandbox = try CopyFixture()
            defer { sandbox.tearDown() }
            let cover = try ViewFixture.sampleImage()

            let written = try sandbox.addAlbum("Written", at: "01.flac", data: Fixture.flac.data)
            let unsupported = try sandbox.addAlbum("Wave", at: "02.wav")
            let missing = try sandbox.addAlbum("Gone", at: "03.flac")
            try FileManager.default.removeItem(at: sandbox.url("03.flac"))
            for album in [written, unsupported, missing] {
                try sandbox.setCover(cover, albumId: album.albumId)
            }

            await expect(
                [
                    String(localized: "Added artwork to \(1) files"),
                    String(localized: "Skipped artwork of \(1) tracks: their format can't be edited"),
                    String(localized: "Could not copy artwork: \(1) failures")
                ],
                from: sandbox,
                options: artworkOnly(to: .trackTags)
            )
        }
    }
}
