import AppKit
import Foundation
import GRDB
import Testing
@testable import Aelita

// Missing album covers: from the album's folder first, otherwise from online sources answered locally.

private let enabledKey = AlbumArtworkFetcher.enabledKey
private let periodicKey = "artistInfoPeriodicRefreshEnabled"

/// An album without a cover, its track in a real folder.
private struct CoverlessAlbum {
    let library: TestLibrary
    let root: URL
    let albumId: Int64

    init(folder: String = "Solo/Record") throws {
        library = try TestLibrary()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AelitaCovers-\(UUID().uuidString)", isDirectory: true)
        let seeded = try library.libSeedAlbum("Record", artist: "Solo", trackCount: 1)
        albumId = seeded.albumId

        let directory = root.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let track = directory.appendingPathComponent("01.flac")
        try Data([1]).write(to: track)
        try library.libExec("UPDATE tracks SET path = ? WHERE id = ?", [track.path, seeded.trackIds[0]])
    }

    func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    func write(_ data: Data, to path: String) throws {
        try data.write(to: root.appendingPathComponent(path))
    }

    func hasCover() throws -> Bool {
        try library.libInt("SELECT COUNT(*) FROM albums WHERE artwork_id IS NOT NULL") == 1
    }

    func isMarkedChecked() throws -> Bool {
        try library.libInt("SELECT COUNT(*) FROM albums WHERE cover_art_checked_at IS NOT NULL") == 1
    }

    @MainActor
    func fetch() async {
        AlbumArtworkFetcher.shared.fetchMissingArtwork(using: library.libraryManager())
        await AlbumArtworkFetcher.shared.fetchTask?.value
    }
}

/// MusicBrainz offering a namesake by someone else ahead of the right release.
private func archive(_ picture: Data) -> (StubNetwork.Sent) -> StubNetwork.Reply {
    { request in
        switch request.url.host {
        case "musicbrainz.org":
            return .json(["release-groups": [
                ["id": "wrong", "title": "Record", "artist-credit": [["name": "Somebody Else"]]],
                ["id": "right", "title": "Record", "artist-credit": [["name": "Solo"]]]
            ]])
        case "coverartarchive.org":
            return .init(body: picture)
        default:
            return .init(status: 404)
        }
    }
}

extension SharedState {
    @Suite("Album artwork fetch")
    @MainActor
    struct AlbumArtworkFetchTests {
        /// Runs `body` with the two preferences set and the network stubbed, then restores both.
        private func online(
            enabled: Bool = true,
            answering reply: @escaping (StubNetwork.Sent) -> StubNetwork.Reply,
            _ body: () async throws -> Void
        ) async rethrows {
            let saved = SavedDefaults([enabledKey, periodicKey])
            UserDefaults.standard.set(enabled, forKey: enabledKey)
            StubNetwork.install(reply)
            defer {
                StubNetwork.remove()
                saved.restore()
            }
            try await body()
        }

        @Test("a HEIC cover in the folder is used without going online, even with fetching off")
        func localHEIC() async throws {
            let album = try CoverlessAlbum()
            defer { album.tearDown() }
            let bitmap = try #require(NSBitmapImageRep(data: try ViewFixture.sampleImage()))
            let picture = try #require(bitmap.cgImage)
            let heic = try #require(ImageUtils.encodeHEIC(picture))
            try album.write(heic, to: "Solo/Record/cover.heic")

            try await online(enabled: false, answering: { _ in .init(status: 500) }) {
                await album.fetch()
                let covered1 = try album.hasCover()
                #expect(covered1)
                #expect(StubNetwork.sent.isEmpty)
            }
        }

        @Test("a disc folder takes the cover from the album folder above it")
        func discFolder() async throws {
            let album = try CoverlessAlbum(folder: "Solo/Record/CD 1")
            defer { album.tearDown() }
            try album.write(try ViewFixture.sampleImage(), to: "Solo/Record/folder.png")

            try await online(answering: { _ in .init(status: 500) }) {
                await album.fetch()
                let covered2 = try album.hasCover()
                #expect(covered2)
                #expect(StubNetwork.sent.isEmpty)
            }
        }

        @Test("the matching release's cover is downloaded, but only once fetching is on")
        func download() async throws {
            let album = try CoverlessAlbum()
            defer { album.tearDown() }
            let reply = archive(try ViewFixture.sampleImage())

            try await online(enabled: false, answering: reply) {
                await album.fetch()
                #expect(StubNetwork.sent.isEmpty)
                let covered3 = try album.hasCover()
                #expect(!covered3)

                UserDefaults.standard.set(true, forKey: enabledKey)
                await album.fetch()
                let covered4 = try album.hasCover()
                #expect(covered4)
                let recorded = try album.library.libInt(
                    "SELECT COUNT(*) FROM albums WHERE cover_art_url LIKE '%/right/front-1200'"
                )
                #expect(recorded == 1)
                #expect(!StubNetwork.sent.contains { $0.url.path.contains("wrong") })
            }
        }

        @Test("an album with nothing online is asked about again only after 30 days")
        func retryAfterMiss() async throws {
            let album = try CoverlessAlbum()
            defer { album.tearDown() }

            try await online(answering: { _ in .json(["release-groups": [[String: Any]]()]) }) {
                await album.fetch()
                let checked1 = try album.isMarkedChecked()
                #expect(checked1)
                await album.fetch()
                #expect(StubNetwork.sent.count == 1)

                try album.library.libExec(
                    "UPDATE albums SET cover_art_checked_at = ?",
                    [Date().addingTimeInterval(-31 * 24 * 60 * 60)]
                )
                await album.fetch()
                #expect(StubNetwork.sent.count == 2)
            }
        }

        @Test("a server error is not recorded as a miss")
        func serverError() async throws {
            let album = try CoverlessAlbum()
            defer { album.tearDown() }

            try await online(answering: { _ in .init(status: 503) }) {
                await album.fetch()
                let checked2 = try album.isMarkedChecked()
                #expect(!checked2)
                let covered5 = try album.hasCover()
                #expect(!covered5)
            }
        }

        @Test("an unreadable folder is neither looked up nor marked")
        func missingFolder() async throws {
            let album = try CoverlessAlbum()
            album.tearDown()

            try await online(answering: { _ in .init(status: 404) }) {
                await album.fetch()
                #expect(StubNetwork.sent.isEmpty)
                let checked3 = try album.isMarkedChecked()
                #expect(!checked3)
            }
        }

        @Test("periodic artist image refresh never refreshes an album's cover")
        func neverRefreshed() async throws {
            let album = try CoverlessAlbum()
            defer { album.tearDown() }

            try await online(answering: archive(try ViewFixture.sampleImage())) {
                UserDefaults.standard.set(true, forKey: periodicKey)
                await album.fetch()
                let requests = StubNetwork.sent.count
                try album.library.libExec(
                    "UPDATE albums SET updated_at = ?", [Date(timeIntervalSince1970: 0)]
                )

                await album.fetch()
                #expect(StubNetwork.sent.count == requests)
            }
        }

        @Test("a cover that appeared in the meantime is not overwritten")
        func existingCoverKept() throws {
            let album = try CoverlessAlbum()
            defer { album.tearDown() }
            let manager = album.library.manager

            #expect(manager.storeMissingAlbumArtwork(Data([1]), albumId: album.albumId, url: nil))
            #expect(!manager.storeMissingAlbumArtwork(Data([2]), albumId: album.albumId, url: nil))
            let stored = try album.library.libInt("SELECT COUNT(*) FROM artwork")
            #expect(stored == 1)
        }

        @Test(
            "store suffixes are left out of the search",
            arguments: [("Record - Single", "Record"), ("Record (EP)", "Record"),
                        ("Record [Single]", "Record"), ("Deep", "Deep"), ("The Singles", "The Singles")]
        )
        func searchTitle(title: String, expected: String) {
            #expect(AlbumArtworkFetcher.searchTitle(title) == expected)
        }

        @Test(
            "disc folders are recognised by name",
            arguments: [("CD1", true), ("Disc 2", true), ("disk_03", true), ("Discovery", false), ("CD", false)]
        )
        func discNames(name: String, isDisc: Bool) {
            #expect(AlbumArtworkFetcher.isDiscFolder(name) == isDisc)
        }
    }
}
