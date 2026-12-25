import AppKit
import Foundation
import GRDB
import Testing
@testable import Aelita

// These migrations rewrite data the person already has, and can be cut off by quitting the app.

private let artistRebuild = "v9_background_rebuild_artist_associations"
private let artworkConversion = "v8_background_convert_artwork_to_heic"

private func pend(_ library: TestLibrary, _ identifier: String, progress: String? = nil) throws {
    try library.libExec("DELETE FROM background_migrations")
    try library.libExec(
        "INSERT INTO background_migrations (identifier, progress, resumable) VALUES (?, ?, 1)",
        [identifier, progress]
    )
}

private func isDone(_ library: TestLibrary) throws -> Bool {
    try library.libInt("SELECT COUNT(*) FROM background_migrations WHERE completed_at IS NULL") == 0
}

private func artistLinks(_ library: TestLibrary) throws -> [String] {
    try library.queue.read { db in
        try String.fetchAll(db, sql: """
            SELECT t.title || ':' || ar.name FROM track_artists ta
            JOIN tracks t ON t.id = ta.track_id
            JOIN artists ar ON ar.id = ta.artist_id
            WHERE ta.role = 'artist'
            ORDER BY t.title
            """)
    }
}

/// A PNG of random pixels.
private func noisePNG(side: Int) throws -> Data {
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

extension SharedState {
    @Suite("Background rebuild migrations")
    struct BackgroundMigrationRebuildTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        @Test("the artist rebuild links every track")
        func rebuild() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1", artist: "Solo")
            try library.addTrack("T2", artist: "Duo")
            try pend(library, artistRebuild)

            await library.manager.runPendingBackgroundMigrations()

            #expect(try artistLinks(library) == ["T1:Solo", "T2:Duo"])
            #expect(try isDone(library))
        }

        @Test("an interrupted artist rebuild does not leave earlier tracks without artists")
        func interruptedRebuild() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1", artist: "First")
            try library.addTrack("T2", artist: "Second")
            try library.addTrack("T3", artist: "Third")
            try pend(library, artistRebuild, progress: #"{"offset":2}"#)

            await library.manager.runPendingBackgroundMigrations()

            #expect(try artistLinks(library) == ["T1:First", "T2:Second", "T3:Third"])
            #expect(try isDone(library))
        }

        @Test("a pinned artist points at the right row after the rebuild")
        func pinsRelinked() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1", artist: "Solo")
            try pend(library, artistRebuild)
            await library.manager.runPendingBackgroundMigrations()
            try library.libExec("DELETE FROM pinned_items")
            try library.libExec(
                """
                INSERT INTO pinned_items (item_type, filter_type, filter_value, artist_id, display_name, date_added)
                VALUES ('library', 'Artists', 'Solo', 999, 'Solo', ?)
                """,
                [Date()]
            )
            try pend(library, artistRebuild)

            await library.manager.runPendingBackgroundMigrations()

            let expected = try library.libInt("SELECT id FROM artists WHERE name = 'Solo'")
            #expect(try library.libInt("SELECT artist_id FROM pinned_items") == expected)
        }

        @Test("artwork conversion keeps what it can't read and never makes an image bigger")
        func artworkConversionIsSafe() async throws {
            let library = try TestLibrary()
            let first = try library.addTrack("T1")
            let second = try library.addTrack("T2")
            let junk = Data("not an image".utf8)
            let png = try noisePNG(side: 200)
            let (junkId, pngId) = try await library.queue.write { db in
                (try ArtworkStore.intern(junk, in: db), try ArtworkStore.intern(png, in: db))
            }
            // The conversion ends by dropping images nothing uses, so give each one an owner.
            try library.libExec("UPDATE tracks SET track_artwork_id = ? WHERE id = ?", [junkId, first])
            try library.libExec("UPDATE tracks SET track_artwork_id = ? WHERE id = ?", [pngId, second])
            try pend(library, artworkConversion)

            await library.manager.runPendingBackgroundMigrations()

            let (junkAfter, pngAfter) = try await library.queue.read { db in
                (
                    try Data.fetchOne(db, sql: "SELECT data FROM artwork WHERE id = ?", arguments: [junkId]),
                    try Data.fetchOne(db, sql: "SELECT data FROM artwork WHERE id = ?", arguments: [pngId])
                )
            }
            #expect(junkAfter == junk)
            let converted = try #require(pngAfter)
            #expect(converted.count <= png.count)
            #expect(NSImage(data: converted) != nil)
            #expect(try isDone(library))
        }

        @Test("progress from before artwork was deduplicated starts the conversion over")
        func staleArtworkProgress() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1")
            try pend(library, artworkConversion, progress: #"{"table":"albums","offset":500}"#)

            await library.manager.runPendingBackgroundMigrations()

            #expect(try isDone(library))
        }
    }
}
