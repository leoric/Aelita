import AppKit
import Foundation
import GRDB
import Testing
@testable import Aelita

// Artist pictures from online sources, answered locally.

private let infoKey = "artistInfoFetchEnabled"

/// A picture large enough not to be taken for a placeholder.
private func noise() throws -> Data {
    let side = 120
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: side * 4, bitsPerPixel: 32
    ))
    let pixels = try #require(bitmap.bitmapData)
    for index in 0..<(side * side * 4) {
        pixels[index] = index % 4 == 3 ? 255 : UInt8.random(in: 0...255)
    }
    return try #require(bitmap.representation(using: .png, properties: [:]))
}

private func catalogue(_ picture: Data) -> (StubNetwork.Sent) -> StubNetwork.Reply {
    { request in
        let address = request.url.absoluteString
        if address.contains("wikimedia.org") && address.contains("upload") {
            return .init(body: picture)
        }
        if address.contains("wikidata.org") {
            let claim: [String: Any] = ["mainsnak": ["datavalue": ["value": "Solo.jpg"]]]
            return .json(["claims": ["P18": [claim]]])
        }
        if address.contains("musicbrainz.org") {
            if request.url.lastPathComponent == "mbid" {
                return .json(["relations": [
                    ["type": "wikidata", "url": ["resource": "https://www.wikidata.org/wiki/Q1"]]
                ]])
            }
            return .json(["artists": [["id": "mbid", "name": "Solo", "score": 100]]])
        }
        return .init(status: 404)
    }
}

extension SharedState {
    @Suite("Artist info fetch")
    struct ArtistInfoFetchTests {
        private func library() async throws -> TestLibrary {
            let library = try TestLibrary()
            try library.addTrack("T1", artist: "Solo")
            try library.libExec("DELETE FROM background_migrations")
            try library.libExec("""
                INSERT INTO background_migrations (identifier, resumable)
                VALUES ('v9_background_rebuild_artist_associations', 1)
                """)
            await library.manager.runPendingBackgroundMigrations()
            return library
        }

        @Test("a picture search finds the artist through MusicBrainz and Wikidata")
        func search() async throws {
            let picture = try noise()
            StubNetwork.install(catalogue(picture))
            defer { StubNetwork.remove() }

            let results = await ArtistBioManager.shared.searchAllImages(for: "Solo")

            let found = try #require(results.first { $0.source.contains("musicbrainz") })
            #expect(found.imageData == picture)
            #expect(found.imageUrl.contains("Solo.jpg"))
        }

        @Test("with no sources answering, a search finds nothing")
        func nothingFound() async {
            StubNetwork.install { _ in .init(status: 500) }
            defer { StubNetwork.remove() }

            #expect(await ArtistBioManager.shared.searchAllImages(for: "Solo").isEmpty)
        }

        @Test("artists without a picture get one, once fetching is allowed")
        @MainActor
        func fetchMissing() async throws {
            let library = try await library()
            let manager = library.libraryManager()
            let saved = SavedDefaults([infoKey])
            StubNetwork.install(catalogue(try noise()))
            defer {
                StubNetwork.remove()
                saved.restore()
            }

            UserDefaults.standard.set(false, forKey: infoKey)
            ArtistBioManager.shared.fetchMissingArtistImages(using: manager)
            try await Task.sleep(for: .milliseconds(200))
            #expect(StubNetwork.sent.isEmpty)

            UserDefaults.standard.set(true, forKey: infoKey)
            ArtistBioManager.shared.fetchMissingArtistImages(using: manager)
            let stored = await waitUntil(timeout: 20) {
                (try? library.libInt("SELECT COUNT(*) FROM artists WHERE image_source IS NOT NULL")) == 1
            }

            #expect(stored)
        }
    }
}
