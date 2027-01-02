import AVFoundation
import Foundation
import GRDB
import Testing
@testable import Aelita

// Scanning decides which rows are deleted. A wrong deletion loses play counts, ratings and
// playlist entries, so the cases where a file only seems to be gone matter most.

private final class MusicFolder {
    let library: TestLibrary
    let root: URL

    init() throws {
        library = try TestLibrary()
        let temporary = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("AelitaScan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        // The enumerator reports resolved paths (/private/var/...), so start from one.
        let resolved = realpath(temporary.path, nil)
        defer { free(resolved) }
        root = URL(fileURLWithPath: resolved.map { String(cString: $0) } ?? temporary.path, isDirectory: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func write(_ relative: String, _ data: Data = Fixture.mp3.data) throws -> URL {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    func remove(_ relative: String) throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent(relative))
    }

    func add() async throws -> Folder {
        let folders = try await library.manager.addFoldersAsync([root], bookmarkDataMap: [:])
        return try #require(folders.first)
    }

    func scan(_ folder: Folder, hardRefresh: Bool = false) async throws {
        try await library.manager.scanSingleFolder(
            folder, supportedExtensions: AudioFormat.supportedExtensions, hardRefresh: hardRefresh
        )
    }

    func filenames() throws -> [String] {
        try library.queue.read { db in
            try String.fetchAll(db, sql: "SELECT filename FROM tracks ORDER BY filename")
        }
    }
}

extension SharedState {
    @Suite("Folder scanning")
    struct FolderScanTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        @Test("adding a folder ingests its audio, subfolders included, and nothing else")
        func addFolder() async throws {
            let music = try MusicFolder()
            try music.write("a.mp3")
            try music.write("sub/b.mp3")
            try music.write("sub/cover.jpg", Data("not an image".utf8))
            try music.write("notes.txt", Data("text".utf8))
            try music.write(".hidden.mp3")
            let locked = try #require(AudioFormat.unsupportedExtensions.first)
            try music.write("c.\(locked)")

            let folder = try await music.add()

            #expect(try music.filenames() == ["a.mp3", "b.mp3"])
            #expect(try music.library.libInt("SELECT COUNT(*) FROM tracks WHERE folder_id = \(folder.id ?? -1)") == 2)
        }

        @Test("adding the same folder again neither duplicates it nor its tracks")
        func addTwice() async throws {
            let music = try MusicFolder()
            try music.write("a.mp3")
            let first = try await music.add()

            let second = try await music.add()

            #expect(first.id == second.id)
            #expect(try music.filenames() == ["a.mp3"])
        }

        @Test("a rescan adds new files, drops deleted ones and keeps the rest as they were")
        func rescan() async throws {
            let music = try MusicFolder()
            try music.write("keep.mp3")
            try music.write("drop.mp3")
            let folder = try await music.add()
            try music.library.libExec("UPDATE tracks SET play_count = 9 WHERE filename = 'keep.mp3'")
            try music.remove("drop.mp3")
            try music.write("new.mp3")

            try await music.scan(folder)

            #expect(try music.filenames() == ["keep.mp3", "new.mp3"])
            #expect(try music.library.libInt("SELECT play_count FROM tracks WHERE filename = 'keep.mp3'") == 9)
        }

        @Test("a folder that has disappeared, as an unplugged drive does, loses no tracks")
        func missingRoot() async throws {
            let music = try MusicFolder()
            try music.write("a.mp3")
            let folder = try await music.add()
            try FileManager.default.removeItem(at: music.root)

            await #expect(throws: (any Error).self) { try await music.scan(folder) }

            #expect(try music.filenames() == ["a.mp3"])
        }

        @Test("a folder checked once is checked afresh after it disappears")
        func availabilityIsNotCached() throws {
            let music = try MusicFolder()
            let manager = music.library.libraryManager()
            let url = music.root
            try manager.validateFolderForScanning(url, name: "Music")
            try FileManager.default.removeItem(at: url)

            #expect(throws: (any Error).self) { try manager.validateFolderForScanning(url, name: "Music") }
        }

        @Test("tracks under a subfolder that can't be read are kept")
        func unreadableSubfolder() async throws {
            let music = try MusicFolder()
            try music.write("open.mp3")
            try music.write("locked/inside.mp3")
            let folder = try await music.add()
            let locked = music.root.appendingPathComponent("locked").path
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }

            try await music.scan(folder)

            #expect(try music.filenames() == ["inside.mp3", "open.mp3"])
        }

        @Test("emptying a folder removes its tracks")
        func emptied() async throws {
            let music = try MusicFolder()
            try music.write("a.mp3")
            let folder = try await music.add()
            try music.remove("a.mp3")

            try await music.scan(folder)

            #expect(try music.filenames().isEmpty)
            #expect(try music.library.libInt("SELECT track_count FROM folders WHERE id = \(folder.id ?? -1)") == 0)
        }

        @Test("a hard refresh rereads tags that a normal scan leaves alone")
        func hardRefresh() async throws {
            let music = try MusicFolder()
            try music.write("a.mp3")
            let folder = try await music.add()
            try music.library.libExec("UPDATE tracks SET title = 'Changed'")

            try await music.scan(folder)
            #expect(try music.library.libInt("SELECT COUNT(*) FROM tracks WHERE title = 'Changed'") == 1)

            try await music.scan(folder, hardRefresh: true)
            #expect(try music.library.libInt("SELECT COUNT(*) FROM tracks WHERE title = 'Old'") == 1)
        }

        @Test("a folder that was never saved can't be scanned")
        func unsavedFolder() async throws {
            let music = try MusicFolder()

            await #expect(throws: (any Error).self) { try await music.scan(Folder(url: music.root)) }
        }

        @Test("refreshing through the database reports success and ends the scanning state")
        func databaseRefresh() async throws {
            let music = try MusicFolder()
            try music.write("a.mp3")
            let folder = try await music.add()
            try music.write("b.mp3")

            let succeeded = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                music.library.manager.refreshFolder(folder) { result in
                    if case .success = result {
                        continuation.resume(returning: true)
                    } else {
                        continuation.resume(returning: false)
                    }
                }
            }

            #expect(succeeded)
            #expect(try music.filenames() == ["a.mp3", "b.mp3"])
            #expect(!music.library.manager.isScanning)
        }

        @Test("refreshing through the library picks up new files")
        @MainActor
        func libraryRefresh() async throws {
            let music = try MusicFolder()
            try music.write("a.mp3")
            let folder = try await music.add()
            let manager = music.library.libraryManager()
            manager.folders = [folder]
            try music.write("b.mp3")

            // Tracks are loaded lazily, so the sign of the reload is the folder list: it then
            // holds every stored folder, including the one TestLibrary starts with.
            manager.refreshFolder(folder)
            let reloaded = await waitUntil { manager.folders.count == 2 }

            #expect(reloaded)
            #expect(try music.filenames() == ["a.mp3", "b.mp3"])
        }

        @Test("removing a folder through the library drops it and its tracks, not the files")
        @MainActor
        func libraryRemove() async throws {
            let music = try MusicFolder()
            let file = try music.write("a.mp3")
            let folder = try await music.add()
            let manager = music.library.libraryManager()
            manager.folders = [folder]

            manager.removeFolder(folder)
            // The reload lists every stored folder, including the one TestLibrary starts with.
            let finished = await waitUntil { !manager.folders.contains { $0.id == folder.id } }

            #expect(finished)
            #expect(try music.filenames().isEmpty)
            #expect(FileManager.default.fileExists(atPath: file.path))
        }
    }
}

// MARK: - CUE sheets

private extension MusicFolder {
    static func sheet(secondTitle: String = "Two") -> Data {
        Data("""
        TITLE "Disc"
        PERFORMER "Band"
        FILE "disc.wav" WAVE
          TRACK 01 AUDIO
            TITLE "One"
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            TITLE "\(secondTitle)"
            INDEX 01 00:01:00
          TRACK 03 AUDIO
            TITLE "Three"
            INDEX 01 00:02:00
        """.utf8)
    }

    /// A three-second disc image and its sheet.
    func writeDisc() throws {
        try writeTone(to: root.appendingPathComponent("disc.wav"), format: kAudioFormatLinearPCM)
        try write("disc.cue", Self.sheet())
    }

    func strings(_ sql: String) throws -> [String] {
        try library.queue.read { db in try String.fetchAll(db, sql: sql) }
    }

    func titles() throws -> [String] {
        try strings("SELECT title FROM tracks ORDER BY track_number")
    }

    func ids() throws -> [String] {
        try strings("SELECT CAST(id AS TEXT) FROM tracks ORDER BY track_number")
    }
}

extension SharedState {
    @Suite("CUE folder scanning")
    struct CueScanTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        @Test("a sheet's tracks are imported in place of the disc image")
        func importSheet() async throws {
            let music = try MusicFolder()
            try music.writeDisc()

            _ = try await music.add()

            #expect(try music.titles() == ["One", "Two", "Three"])
            #expect(try music.strings("SELECT DISTINCT source_type FROM tracks") == ["cue"])
            #expect(try music.strings("SELECT DISTINCT album FROM tracks") == ["Disc"])
            #expect(try music.library.libInt(
                "SELECT COUNT(*) FROM tracks WHERE segment_start_ms = 1000 AND segment_end_ms = 2000"
            ) == 1)
            #expect(try music.library.libInt(
                "SELECT COUNT(*) FROM tracks WHERE duration BETWEEN 0.9 AND 1.1"
            ) == 3)
        }

        @Test("only an edited sheet is read again, and its tracks keep their identity")
        func rescanEditedSheet() async throws {
            let music = try MusicFolder()
            try music.writeDisc()
            let folder = try await music.add()
            let ids = try music.ids()
            try music.library.libExec("UPDATE tracks SET play_count = 4, title = 'Local' WHERE track_number = 1")

            try await music.scan(folder)
            #expect(try music.titles() == ["Local", "Two", "Three"])

            let cue = try music.write("disc.cue", MusicFolder.sheet(secondTitle: "Second"))
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: cue.path
            )
            try await music.scan(folder)

            #expect(try music.titles() == ["One", "Second", "Three"])
            #expect(try music.ids() == ids)
            #expect(try music.library.libInt("SELECT play_count FROM tracks WHERE track_number = 1") == 4)
        }

        @Test("without its sheet the disc image is an ordinary track again")
        func sheetRemoved() async throws {
            let music = try MusicFolder()
            try music.writeDisc()
            let folder = try await music.add()
            try music.remove("disc.cue")

            try await music.scan(folder)

            #expect(try music.filenames() == ["disc.wav"])
            #expect(try music.strings("SELECT source_type FROM tracks") == ["file"])
        }

        @Test("a sheet that can't be read keeps the tracks it defined")
        func unreadableSheet() async throws {
            let music = try MusicFolder()
            try music.writeDisc()
            let folder = try await music.add()
            let cue = music.root.appendingPathComponent("disc.cue").path
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: cue)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: cue) }

            try await music.scan(folder)

            #expect(try music.library.libInt("SELECT COUNT(*) FROM tracks WHERE source_type = 'cue'") == 3)
        }
    }
}
