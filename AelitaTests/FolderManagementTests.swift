import Foundation
import GRDB
import Testing
@testable import Aelita

/// Watched-folder bookkeeping: listing, counting, relocating after a rename, removal, and the
/// progress state shared by scans. Scanning itself needs real audio files and is not covered here.
@Suite("Folder management")
struct FolderManagementTests {
    // MARK: - Fixtures

    private struct MissingFolder: Error {}

    /// Inserts a watched folder at `path` and returns it as the database stored it.
    @discardableResult
    private func addFolder(_ library: TestLibrary, path: String) throws -> Folder {
        try library.queue.write { db in
            var folder = Folder(url: URL(fileURLWithPath: path, isDirectory: true))
            try folder.insert(db)
        }
        guard let stored = library.manager.getAllFolders().first(where: { $0.url.path == path }) else {
            throw MissingFolder()
        }
        return stored
    }

    private func addTrack(_ library: TestLibrary, folderId: Int64, path: String, isDuplicate: Bool = false) throws {
        try library.queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO tracks (
                        folder_id, path, filename, title, artist, album, composer, genre, year,
                        duration, format, date_added, is_duplicate
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    folderId, path, URL(fileURLWithPath: path).lastPathComponent, "Title", "Artist", "Album",
                    "Composer", "Genre", "2000", 180.0, "mp3", Date(), isDuplicate
                ]
            )
        }
    }

    private func trackPaths(_ library: TestLibrary) throws -> [String] {
        try library.queue.read { db in
            try String.fetchAll(db, sql: "SELECT path FROM tracks")
        }
        .sorted()
    }

    private func storedFolder(_ library: TestLibrary, id: Int64) -> Folder? {
        library.manager.getAllFolders().first { $0.id == id }
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aelita-folders-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The message of the error `body` throws, or nil when it does not throw.
    private func failure(of body: () throws -> Void) -> String? {
        do {
            try body()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: - Listing and counting

    @Test("folders are listed by name")
    func listedByName() throws {
        let library = try TestLibrary()
        try addFolder(library, path: "/Beta")
        try addFolder(library, path: "/Alpha")

        #expect(library.manager.getAllFolders().map(\.name) == ["Alpha", "Beta", "Music"])
    }

    @Test("a folder's track count includes only its own tracks")
    func trackCountInFolder() throws {
        let library = try TestLibrary()
        let other = try addFolder(library, path: "/Other")
        let otherId = try #require(other.id)
        try library.addTrack("One")
        try library.addTrack("Two")
        try addTrack(library, folderId: otherId, path: "/Other/three.mp3")

        #expect(library.manager.trackCountInFolder(library.folderId) == 2)
        #expect(library.manager.trackCountInFolder(otherId) == 1)
        #expect(library.manager.trackCountInFolder(9_999) == 0)
    }

    @Test("updating the stored track count counts every track, duplicates included")
    func updateFolderTrackCount() async throws {
        let library = try TestLibrary()
        try library.addTrack("One")
        try library.addTrack("Two", isDuplicate: true)
        let folder = try #require(storedFolder(library, id: library.folderId))
        #expect(folder.trackCount == 0)

        try await library.manager.updateFolderTrackCount(folder)

        #expect(storedFolder(library, id: library.folderId)?.trackCount == 2)
    }

    @Test("a bookmark is only replaced when the folder is still at the expected path")
    func updateFolderBookmark() async throws {
        let library = try TestLibrary()

        try await library.manager.updateFolderBookmark(library.folderId, expectedPath: "/Moved", bookmarkData: Data([9]))
        #expect(storedFolder(library, id: library.folderId)?.bookmarkData == nil)

        try await library.manager.updateFolderBookmark(library.folderId, expectedPath: "/Music", bookmarkData: Data([1, 2, 3]))
        #expect(storedFolder(library, id: library.folderId)?.bookmarkData == Data([1, 2, 3]))
    }

    // MARK: - Metadata

    @Test("refreshing metadata stores the non-duplicate track count and no hash for a missing folder")
    func metadataForMissingFolder() async throws {
        let library = try TestLibrary()
        try library.addTrack("One")
        try library.addTrack("Two")
        try library.addTrack("Copy", isDuplicate: true)

        try await library.manager.updateFolderMetadata(library.folderId)

        let folder = try #require(storedFolder(library, id: library.folderId))
        #expect(folder.trackCount == 2)
        #expect(folder.shasumHash == nil)
    }

    @Test("refreshing metadata hashes a folder that holds audio files")
    func metadataHashesExistingFolder() async throws {
        let library = try TestLibrary()
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try "audio".write(to: directory.appendingPathComponent("a.mp3"), atomically: true, encoding: .utf8)
        let folder = try addFolder(library, path: directory.path)
        let folderId = try #require(folder.id)

        try await library.manager.updateFolderMetadata(folderId)

        let hash = try #require(storedFolder(library, id: folderId)?.shasumHash)
        #expect(hash.count == 64)
    }

    @Test("refreshing metadata for an unknown folder does nothing")
    func metadataForUnknownFolder() async throws {
        let library = try TestLibrary()
        try await library.manager.updateFolderMetadata(9_999)
        #expect(library.manager.getAllFolders().count == 1)
    }

    // MARK: - Counting files on disk

    @Test("only supported, visible, regular files are counted, in subfolders too")
    func countFilesInFolder() async throws {
        let library = try TestLibrary()
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sub = directory.appendingPathComponent("Sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        for name in ["a.mp3", "B.MP3", "notes.txt", "noextension", ".hidden.mp3", "Sub/d.flac", "Sub/e.ogg"] {
            try "x".write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let folder = try addFolder(library, path: directory.path)

        #expect(await library.manager.countFilesInFolder(folder, supportedExtensions: ["mp3", "flac"]) == 3)
        #expect(await library.manager.countFilesInFolder(folder, supportedExtensions: ["ogg"]) == 1)
        #expect(await library.manager.countFilesInFolder(folder, supportedExtensions: []) == 0)
    }

    @Test("a folder that is not on disk has no files")
    func countFilesInMissingFolder() async throws {
        let library = try TestLibrary()
        let folder = try #require(storedFolder(library, id: library.folderId))
        #expect(await library.manager.countFilesInFolder(folder, supportedExtensions: ["mp3"]) == 0)
    }

    // MARK: - Removal

    @Test("removing a folder deletes its tracks and keeps other folders' tracks")
    func removeFolder() async throws {
        let library = try TestLibrary()
        let other = try addFolder(library, path: "/Other")
        let otherId = try #require(other.id)
        try library.addTrack("One")
        try library.addTrack("Two")
        try addTrack(library, folderId: otherId, path: "/Other/keep.mp3")
        let music = try #require(storedFolder(library, id: library.folderId))

        let result: Result<Void, Error> = await withCheckedContinuation { continuation in
            library.manager.removeFolder(music) { continuation.resume(returning: $0) }
        }

        #expect(throws: Never.self) { try result.get() }
        #expect(library.manager.getAllFolders().map(\.name) == ["Other"])
        #expect(try trackPaths(library) == ["/Other/keep.mp3"])
    }

    // MARK: - Relocation

    @Test("relocating moves the folder, its track paths and its pins, and keeps its identity")
    func relocate() throws {
        let library = try TestLibrary()
        try addTrack(library, folderId: library.folderId, path: "/Music/a.mp3")
        try addTrack(library, folderId: library.folderId, path: "/Music/Sub/b.mp3")
        let folder = try #require(storedFolder(library, id: library.folderId))

        try library.queue.write { db in
            var root = PinnedItem(folderPath: "/Music", name: "Music")
            try root.insert(db)
            var sub = PinnedItem(folderPath: "/Music/Sub", name: "Sub")
            try sub.insert(db)
            var unrelated = PinnedItem(folderPath: "/Elsewhere/Thing", name: "Thing")
            try unrelated.insert(db)
        }

        let moved = try library.manager.relocateFolder(
            folder,
            to: URL(fileURLWithPath: "/Volumes/Moved", isDirectory: true),
            bookmarkData: Data([1, 2, 3])
        )

        #expect(moved.id == folder.id)
        #expect(moved.url.path == "/Volumes/Moved")
        #expect(moved.name == "Moved")
        #expect(moved.bookmarkData == Data([1, 2, 3]))
        #expect(moved.dateAdded == folder.dateAdded)
        #expect(moved.trackCount == folder.trackCount)

        let stored = try #require(storedFolder(library, id: library.folderId))
        #expect(stored.url.path == "/Volumes/Moved")
        #expect(try trackPaths(library) == ["/Volumes/Moved/Sub/b.mp3", "/Volumes/Moved/a.mp3"])

        let pins = Dictionary(
            uniqueKeysWithValues: library.manager.getPinnedItemsSync().compactMap { item in
                item.filterValue.map { (item.displayName, $0) }
            }
        )
        // The pin on the folder itself is renamed after its new last component.
        #expect(pins["Moved"] == "/Volumes/Moved")
        #expect(pins["Sub"] == "/Volumes/Moved/Sub")
        #expect(pins["Thing"] == "/Elsewhere/Thing")
        #expect(pins["Music"] == nil)
    }

    @Test("relocating to the path the folder already has changes nothing")
    func relocateToSamePath() throws {
        let library = try TestLibrary()
        try addTrack(library, folderId: library.folderId, path: "/Music/a.mp3")
        let folder = try #require(storedFolder(library, id: library.folderId))

        let result = try library.manager.relocateFolder(
            folder, to: URL(fileURLWithPath: "/Music", isDirectory: true), bookmarkData: Data([7])
        )

        #expect(result.bookmarkData == folder.bookmarkData)
        #expect(try trackPaths(library) == ["/Music/a.mp3"])
    }

    @Test("a folder that was never saved cannot be relocated")
    func relocateWithoutId() throws {
        let library = try TestLibrary()
        let unsaved = Folder(url: URL(fileURLWithPath: "/Nowhere", isDirectory: true))

        let message = failure {
            _ = try library.manager.relocateFolder(
                unsaved, to: URL(fileURLWithPath: "/Elsewhere", isDirectory: true), bookmarkData: Data()
            )
        }

        #expect(message == "Cannot relocate a folder without a database ID")
    }

    @Test("relocating onto another watched folder is refused")
    func relocateOntoWatchedFolder() throws {
        let library = try TestLibrary()
        try addFolder(library, path: "/Other")
        let folder = try #require(storedFolder(library, id: library.folderId))

        let message = failure {
            _ = try library.manager.relocateFolder(
                folder, to: URL(fileURLWithPath: "/Other", isDirectory: true), bookmarkData: Data()
            )
        }

        #expect(message == "A watched folder already exists at /Other")
        #expect(storedFolder(library, id: library.folderId)?.url.path == "/Music")
    }

    @Test("a track outside its folder stops the relocation and nothing is moved")
    func relocateWithTrackOutsideFolder() throws {
        let library = try TestLibrary()
        try addTrack(library, folderId: library.folderId, path: "/Music/a.mp3")
        try addTrack(library, folderId: library.folderId, path: "/Elsewhere/stray.mp3")
        let folder = try #require(storedFolder(library, id: library.folderId))

        let message = failure {
            _ = try library.manager.relocateFolder(
                folder, to: URL(fileURLWithPath: "/Volumes/Moved", isDirectory: true), bookmarkData: Data()
            )
        }

        #expect(message == "Track path is outside its watched folder: /Elsewhere/stray.mp3")
        #expect(try trackPaths(library) == ["/Elsewhere/stray.mp3", "/Music/a.mp3"])
        #expect(storedFolder(library, id: library.folderId)?.url.path == "/Music")
    }

    @Test("a track already at a relocated path stops the relocation")
    func relocateWithPathConflict() throws {
        let library = try TestLibrary()
        let other = try addFolder(library, path: "/Other")
        try addTrack(library, folderId: library.folderId, path: "/Music/a.mp3")
        let otherId = try #require(other.id)
        try addTrack(library, folderId: otherId, path: "/New/a.mp3")
        let folder = try #require(storedFolder(library, id: library.folderId))

        let message = failure {
            _ = try library.manager.relocateFolder(
                folder, to: URL(fileURLWithPath: "/New", isDirectory: true), bookmarkData: Data()
            )
        }

        #expect(message == "A track already exists at the relocated path: /New/a.mp3")
        #expect(try trackPaths(library) == ["/Music/a.mp3", "/New/a.mp3"])
    }

    // MARK: - Scan progress

    @Test("the scan state accumulates what the workers report")
    func scanState() async {
        struct Failure: Error {}
        let state = ScanState()
        let url = URL(fileURLWithPath: "/Music/a.mp3")

        await state.incrementProcessed(by: 3)
        await state.incrementProcessed(by: 2)
        await state.addFailedFiles([(url: url, error: Failure())])
        await state.addSkippedFiles([(url: url, extension: "xyz"), (url: url, extension: "abc")])

        #expect(await state.getProcessedCount() == 5)
        #expect(await state.getFailedFiles().map { $0.url } == [url])
        #expect(await state.getSkippedFiles().count == 2)
    }

    @Test("the global scan state reports its totals as progress")
    func globalScanState() async {
        let state = GlobalScanState(totalFiles: 40, isInitialScan: true)
        await state.incrementProcessed(by: 10)
        await state.incrementProcessed(by: 5)
        await state.incrementTracksAdded(by: 7)
        await state.incrementTracksRemoved(by: 2)

        let progress = await state.getProgress()

        #expect(progress.processed == 15)
        #expect(progress.total == 40)
        #expect(progress.added == 7)
        #expect(progress.removed == 2)
        #expect(progress.isInitial)
    }

    @Test("a scan is not initial unless it says so")
    func globalScanStateDefaults() async {
        let progress = await GlobalScanState(totalFiles: 0).getProgress()
        #expect(!progress.isInitial)
        #expect(progress.total == 0)
    }

    @Test("progress text lists additions and removals after the file count")
    func progressDetail() throws {
        let library = try TestLibrary()
        let separator = " • "

        func detail(total: Int, added: Int, removed: Int, initial: Bool = false) -> String {
            library.manager.scanProgressDetail(
                GlobalScanProgress(processed: 4, total: total, added: added, removed: removed, isInitial: initial)
            )
        }

        let plain = detail(total: 10, added: 0, removed: 0)
        #expect(!plain.contains(separator))
        #expect(plain.contains("10"))

        // Without a known total the text no longer mentions one.
        let unknownTotal = detail(total: 0, added: 0, removed: 0)
        #expect(unknownTotal != plain)
        #expect(!unknownTotal.contains("10"))

        let added = detail(total: 10, added: 3, removed: 0)
        #expect(added.hasPrefix(plain + separator))
        #expect(added.components(separatedBy: separator).count == 2)

        // An initial scan words the added count differently from a rescan.
        #expect(detail(total: 10, added: 3, removed: 0, initial: true) != added)

        let both = detail(total: 10, added: 3, removed: 2)
        #expect(both.components(separatedBy: separator).count == 3)
        #expect(both.hasPrefix(added))
    }
}
