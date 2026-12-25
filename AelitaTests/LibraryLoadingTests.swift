import Foundation
import GRDB
import Testing
@testable import Aelita

// Loading and refreshing the library: what gets rescanned, what is left alone, and what the
// person is told when a folder can't be reached.

private final class WatchedFolder {
    let library: TestLibrary
    let manager: LibraryManager
    let root: URL

    init() throws {
        library = try TestLibrary()
        manager = library.libraryManager()
        let temporary = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("AelitaRefresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let resolved = realpath(temporary.path, nil)
        defer { free(resolved) }
        root = URL(fileURLWithPath: resolved.map { String(cString: $0) } ?? temporary.path, isDirectory: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func write(_ relative: String) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Fixture.mp3.data.write(to: url)
    }

    func add() async throws -> Int64 {
        let folders = try await library.manager.addFoldersAsync([root], bookmarkDataMap: [:])
        return try #require(folders.first?.id)
    }

    /// A row with no file behind it. A scan removes it, so it shows whether one ran.
    func addGhost(_ folderId: Int64) throws {
        try library.libExec(
            """
            INSERT INTO tracks (
                folder_id, path, filename, title, artist, album, album_artist, composer, genre, year,
                duration, format, date_added, is_duplicate, play_count
            ) VALUES (?, ?, 'ghost.mp3', 'Ghost', 'A', 'B', 'A', 'C', 'G', '2000', 1, 'mp3', ?, 0, 0)
            """,
            [folderId, root.appendingPathComponent("ghost.mp3").path, Date()]
        )
    }

    func filenames() throws -> [String] {
        try library.queue.read { db in
            try String.fetchAll(db, sql: "SELECT filename FROM tracks ORDER BY filename")
        }
    }

    /// Refreshes just this folder, as stored now, and returns whether errors were reported.
    @MainActor
    func refresh(_ folderId: Int64, hard: Bool = false) async throws -> Bool {
        manager.folders = library.manager.getAllFolders().filter { $0.id == folderId }
        manager.lastRefreshOutcome = nil
        manager.refreshLibrary(hardRefresh: hard)
        let finished = await waitUntil { self.manager.lastRefreshOutcome != nil }
        try #require(finished)
        return try #require(manager.lastRefreshOutcome).hadErrors
    }
}

/// Inserted rows have no artist links; the artist rebuild migration creates them.
private func linkArtists(_ library: TestLibrary) async throws {
    try library.libExec("DELETE FROM background_migrations")
    try library.libExec("""
        INSERT INTO background_migrations (identifier, resumable)
        VALUES ('v9_background_rebuild_artist_associations', 1)
        """)
    await library.manager.runPendingBackgroundMigrations()
}

extension SharedState {
    @Suite("Library loading and refresh")
    struct LibraryLoadingTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        // MARK: Refresh

        @Test("a folder that hasn't changed is not scanned again")
        @MainActor
        func unchangedIsSkipped() async throws {
            let music = try WatchedFolder()
            try music.write("a.mp3")
            let id = try await music.add()
            try music.addGhost(id)

            let hadErrors = try await music.refresh(id)

            #expect(!hadErrors)
            #expect(try music.filenames() == ["a.mp3", "ghost.mp3"])
        }

        @Test("a file added in a subfolder is noticed, though the folder's own date is the same")
        @MainActor
        func subfolderChange() async throws {
            let music = try WatchedFolder()
            try music.write("sub/a.mp3")
            let id = try await music.add()
            try music.write("sub/b.mp3")

            let hadErrors = try await music.refresh(id)

            #expect(!hadErrors)
            #expect(try music.filenames() == ["a.mp3", "b.mp3"])
        }

        @Test("a hard refresh scans even an unchanged folder")
        @MainActor
        func hardRefresh() async throws {
            let music = try WatchedFolder()
            try music.write("a.mp3")
            let id = try await music.add()
            try music.addGhost(id)

            _ = try await music.refresh(id, hard: true)

            #expect(try music.filenames() == ["a.mp3"])
        }

        @Test("an unreachable folder is reported and keeps its tracks")
        @MainActor
        func unreachable() async throws {
            let music = try WatchedFolder()
            try music.write("a.mp3")
            let id = try await music.add()
            try FileManager.default.removeItem(at: music.root)

            let hadErrors = try await music.refresh(id)

            #expect(hadErrors)
            #expect(try music.filenames() == ["a.mp3"])
        }

        @Test("no refresh starts while files are being moved")
        @MainActor
        func notWhileConsolidating() async throws {
            let music = try WatchedFolder()
            music.manager.isConsolidating = true

            music.manager.refreshLibrary()

            #expect(music.manager.lastRefreshOutcome == nil)
            #expect(!music.manager.isScanning)
        }

        // MARK: Loading

        @Test("loading lists every stored folder, reachable or not, and drops cached tracks")
        @MainActor
        func load() throws {
            let library = try TestLibrary()
            try library.addTrack("T1")
            try library.libExec(
                "INSERT INTO folders (name, path, track_count, date_added, date_updated) VALUES ('Tmp', ?, 0, ?, ?)",
                [NSTemporaryDirectory(), Date(), Date()]
            )
            let manager = library.libraryManager()
            manager.tracks = [Track(url: URL(fileURLWithPath: "/stale.mp3"))]

            manager.loadMusicLibrary()

            #expect(Set(manager.folders.map(\.name)) == ["Music", "Tmp"])
            #expect(manager.tracks.isEmpty)
            #expect(manager.totalTrackCount == 1)
        }

        @Test("all tracks are read once and then served from memory")
        @MainActor
        func loadAllTracks() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1")
            let manager = library.libraryManager()

            await manager.loadAllTracks()
            try library.addTrack("T2")
            await manager.loadAllTracks()

            #expect(manager.tracks.map(\.title) == ["T1"])
        }

        @Test("artists are cached, refreshed on request, and take new artwork")
        @MainActor
        func entities() async throws {
            let library = try TestLibrary()
            try library.addTrack("T1", artist: "Solo")
            try await linkArtists(library)
            let manager = library.libraryManager()

            await manager.loadEntitiesAsync()
            #expect(manager.entitiesLoaded)
            #expect(manager.cachedArtistEntities.map(\.name) == ["Solo"])

            try library.addTrack("T2", artist: "Duo")
            try await linkArtists(library)
            await manager.loadEntitiesAsync()
            #expect(manager.cachedArtistEntities.count == 1)

            await manager.refreshEntitiesAsync()
            #expect(Set(manager.cachedArtistEntities.map(\.name)) == ["Solo", "Duo"])

            let artwork = Data([1, 2, 3])
            manager.updateArtistEntityArtwork(name: "Duo", artworkData: artwork)
            #expect(manager.cachedArtistEntities.first { $0.name == "Duo" }?.artworkData == artwork)
        }

        @Test("hiding duplicates changes the totals at once")
        @MainActor
        func duplicateVisibility() throws {
            let key = "hideDuplicateTracks"
            let previous = UserDefaults.standard.object(forKey: key)
            defer { UserDefaults.standard.set(previous, forKey: key) }
            let library = try TestLibrary()
            try library.addTrack("T1")
            try library.addTrack("T2")
            try library.libExec("UPDATE tracks SET is_duplicate = 1 WHERE title = 'T2'")
            let manager = library.libraryManager()

            UserDefaults.standard.set(false, forKey: key)
            manager.reloadForDuplicateVisibilityChange()
            #expect(manager.totalTrackCount == 2)

            UserDefaults.standard.set(true, forKey: key)
            manager.reloadForDuplicateVisibilityChange()
            #expect(manager.totalTrackCount == 1)
        }
    }
}
