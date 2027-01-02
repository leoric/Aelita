import Foundation
import GRDB
import Testing
@testable import Aelita

// Consolidation moves the person's files, so these run it on real files in a scratch folder and
// check where every byte ended up, that the rows followed, and that a failure puts things back.

private let testTemplate = "%album artist%/%album%/[%tracknumber% ]%title%"

/// A library whose folders are real directories, with a template and a log folder of its own.
private final class ConsolidationSandbox {
    let library: TestLibrary
    let manager: LibraryManager
    let base: URL
    let root: URL
    let logs: URL
    private(set) var rootId: Int64 = 0
    private let previousTemplate: String?
    private let files = FileManager.default

    init(template: String = testTemplate) throws {
        library = try TestLibrary()
        manager = library.libraryManager()
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("AelitaConsolidate-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        root = base.appendingPathComponent("Library", isDirectory: true)
        logs = base.appendingPathComponent("Logs", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        try files.createDirectory(at: logs, withIntermediateDirectories: true)
        previousTemplate = UserDefaults.standard.string(forKey: LibraryManager.filenameTemplateKey)
        UserDefaults.standard.set(template, forKey: LibraryManager.filenameTemplateKey)
        ConsolidationJournal.directoryOverride = logs
        rootId = try addRoot(root)
    }

    deinit {
        ConsolidationJournal.directoryOverride = nil
        if let previousTemplate {
            UserDefaults.standard.set(previousTemplate, forKey: LibraryManager.filenameTemplateKey)
        } else {
            UserDefaults.standard.removeObject(forKey: LibraryManager.filenameTemplateKey)
        }
        try? files.removeItem(at: base)
    }

    @discardableResult
    func addRoot(_ url: URL) throws -> Int64 {
        try files.createDirectory(at: url, withIntermediateDirectories: true)
        let id = try library.queue.write { db -> Int64 in
            try db.execute(
                sql: "INSERT INTO folders (name, path, track_count, date_added, date_updated) VALUES (?, ?, 0, ?, ?)",
                arguments: [url.lastPathComponent, url.path, Date(), Date()]
            )
            return db.lastInsertedRowID
        }
        manager.folders.append(Folder(url: url, id: id))
        return id
    }

    func url(_ relative: String) -> URL { root.appendingPathComponent(relative) }

    @discardableResult
    func write(_ relative: String, _ content: String) throws -> URL {
        let target = url(relative)
        try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: target)
        return target
    }

    func content(_ relative: String) -> String? {
        try? String(contentsOf: url(relative), encoding: .utf8)
    }

    func exists(_ relative: String) -> Bool { files.fileExists(atPath: url(relative).path) }

    func names(in relative: String) -> [String] {
        ((try? files.contentsOfDirectory(atPath: url(relative).path)) ?? []).sorted()
    }

    /// A row for a file, written to disk unless `onDisk` is false.
    @discardableResult
    func addTrack(
        _ relative: String,
        title: String,
        album: String = "Album",
        artist: String = "Band",
        number: Int? = 1,
        year: String = "Unknown Year",
        compilation: Bool = false,
        onDisk: Bool = true
    ) throws -> Int64 {
        if onDisk { try write(relative, "audio of \(relative)") }
        let path = url(relative).path
        let folder = rootId
        return try library.queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO tracks (
                        folder_id, path, filename, title, artist, album, album_artist, composer, genre, year,
                        track_number, compilation, duration, format, date_added, is_duplicate, play_count
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, 'Composer', 'Rock', ?, ?, ?, 180, 'mp3', ?, 0, 5)
                    """,
                arguments: [
                    folder, path, URL(fileURLWithPath: path).lastPathComponent, title, artist, album, artist,
                    year, number, compilation, Date()
                ]
            )
            return db.lastInsertedRowID
        }
    }

    func path(of id: Int64) throws -> String? {
        try library.queue.read { db in
            try String.fetchOne(db, sql: "SELECT path FROM tracks WHERE id = ?", arguments: [id])
        }
    }

    func logTexts() -> [String] {
        let urls = (try? files.contentsOfDirectory(at: logs, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
    }
}

extension SharedState {
    @Suite("Consolidation")
    struct ConsolidationTests {
        // MARK: - Artist images

        @Test("artist images follow the artist's folder, and the old one goes")
        @MainActor
        func artistImagesFollow() async throws {
            let box = try ConsolidationSandbox()
            let id = try box.addTrack("old/Band/Disc/a.mp3", title: "One")
            try box.library.libLinkTrack(id, toArtist: try box.library.libArtist("Band"))
            try box.write("old/Band/artist.jpg", "photo")
            try box.write("old/Band/Folder.png", "portrait")

            await box.manager.consolidateLibrary()

            #expect(box.content("Band/artist.jpg") == "photo")
            #expect(box.content("Band/Folder.png") == "portrait")
            #expect(!box.exists("Band/Album/artist.jpg"))
            #expect(!box.exists("old"))
        }

        @Test("artist images are copied while the artist's old folder still holds audio")
        @MainActor
        func artistImagesShared() async throws {
            let box = try ConsolidationSandbox()
            let id = try box.addTrack("old/Band/Disc/a.mp3", title: "One")
            try box.library.libLinkTrack(id, toArtist: try box.library.libArtist("Band"))
            try box.write("old/Band/Other/not-in-library.mp3", "other")
            try box.write("old/Band/artist.jpg", "photo")

            await box.manager.consolidateLibrary()

            #expect(box.content("old/Band/artist.jpg") == "photo")
            #expect(box.content("Band/artist.jpg") == "photo")
        }

        @Test("of two different artist images the newer keeps the name", arguments: [true, false])
        @MainActor
        func artistImageCollision(incomingIsNewer: Bool) async throws {
            let box = try ConsolidationSandbox()
            let id = try box.addTrack("old/Band/Disc/a.mp3", title: "One")
            try box.library.libLinkTrack(id, toArtist: try box.library.libArtist("Band"))
            let older = Date(timeIntervalSince1970: 1_000_000)
            let newer = Date(timeIntervalSince1970: 2_000_000)
            for (path, content, date) in [
                ("old/Band/artist.jpg", "incoming", incomingIsNewer ? newer : older),
                ("Band/artist.jpg", "present", incomingIsNewer ? older : newer)
            ] {
                let image = try box.write(path, content)
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: image.path)
            }

            await box.manager.consolidateLibrary()

            #expect(box.content("Band/artist.jpg") == (incomingIsNewer ? "incoming" : "present"))
            #expect(box.content("Band/artist_1.jpg") == (incomingIsNewer ? "present" : "incoming"))
            #expect(!box.exists("old"))
        }

        // MARK: - Moving

        @Test("files, their cover and their rows move together, and the emptied folder goes")
        @MainActor
        func movesAlbum() async throws {
            let box = try ConsolidationSandbox()
            let first = try box.addTrack("messy/a.mp3", title: "One", number: 1)
            let second = try box.addTrack("messy/b.mp3", title: "Two", number: 2)
            try box.write("messy/cover.jpg", "cover")

            await box.manager.consolidateLibrary()

            #expect(box.content("Band/Album/01 One.mp3") == "audio of messy/a.mp3")
            #expect(box.content("Band/Album/02 Two.mp3") == "audio of messy/b.mp3")
            #expect(box.content("Band/Album/cover.jpg") == "cover")
            #expect(!box.exists("messy"))
            #expect(box.exists(""))
            #expect(try box.path(of: first) == box.url("Band/Album/01 One.mp3").path)
            #expect(try box.path(of: second) == box.url("Band/Album/02 Two.mp3").path)
            #expect(try box.library.libInt("SELECT SUM(play_count) FROM tracks") == 10)
            #expect(box.manager.lastConsolidationOutcome?.hadErrors == false)
            #expect(!box.manager.isConsolidating)
            #expect(box.manager.consolidationStatus.isEmpty)

            let log = try #require(box.logTexts().first)
            #expect(log.contains("\nMOVE\t\(first)\t"))
            #expect(log.contains("\nMOVEART\t"))
            #expect(log.contains("\nRMDIR\t"))
            #expect(log.hasSuffix("\nEND\n"))
        }

        @Test("a second run has nothing to do")
        @MainActor
        func secondRunDoesNothing() async throws {
            let box = try ConsolidationSandbox()
            let id = try box.addTrack("x/a.mp3", title: "One")
            await box.manager.consolidateLibrary()
            let moved = try box.path(of: id)

            let preview = await box.manager.consolidationPreview(into: nil)

            #expect(preview.moveCount == 0)
            #expect(preview.alreadyInPlace == 1)
            await box.manager.consolidateLibrary()
            #expect(try box.path(of: id) == moved)
        }

        @Test("a folder that still holds other audio keeps its cover and shares a copy")
        @MainActor
        func coverStaysWhileAudioRemains() async throws {
            let box = try ConsolidationSandbox()
            try box.addTrack("mixed/a.mp3", title: "One")
            try box.write("mixed/not-in-library.mp3", "other")
            try box.write("mixed/cover.jpg", "cover")

            await box.manager.consolidateLibrary()

            #expect(box.exists("mixed/cover.jpg"))
            #expect(box.exists("mixed/not-in-library.mp3"))
            #expect(box.content("Band/Album/cover.jpg") == "cover")
        }

        @Test("a folder split over several albums gives each its cover and goes")
        @MainActor
        func coverFollowsSplit() async throws {
            let box = try ConsolidationSandbox()
            try box.addTrack("messy/a.mp3", title: "One", album: "First")
            try box.addTrack("messy/b.mp3", title: "Two", album: "Second")
            try box.addTrack("messy/c.mp3", title: "Three", album: "Third")
            try box.write("messy/cover.jpg", "cover")

            await box.manager.consolidateLibrary()

            for album in ["First", "Second", "Third"] {
                #expect(box.content("Band/\(album)/cover.jpg") == "cover")
            }
            #expect(!box.exists("messy"))
        }

        @Test("of two different covers the newer keeps the name", arguments: [true, false])
        @MainActor
        func coverCollision(newerArrivesFirst: Bool) async throws {
            let box = try ConsolidationSandbox()
            try box.addTrack("x/a.mp3", title: "One", number: 1)
            try box.addTrack("y/b.mp3", title: "Two", number: 2)
            let old = Date(timeIntervalSince1970: 1_000_000)
            let new = Date(timeIntervalSince1970: 2_000_000)
            for (folder, date) in [("x", newerArrivesFirst ? new : old), ("y", newerArrivesFirst ? old : new)] {
                let cover = try box.write("\(folder)/cover.jpg", date == new ? "new" : "old")
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: cover.path)
            }

            await box.manager.consolidateLibrary()

            #expect(box.content("Band/Album/cover.jpg") == "new")
            #expect(box.content("Band/Album/cover_1.jpg") == "old")
            #expect(!box.exists("x"))
            #expect(!box.exists("y"))
        }

        @Test("identical covers are not kept twice")
        @MainActor
        func identicalCovers() async throws {
            let box = try ConsolidationSandbox()
            try box.addTrack("x/a.mp3", title: "One", number: 1)
            try box.addTrack("y/b.mp3", title: "Two", number: 2)
            try box.write("x/cover.jpg", "cover")
            try box.write("y/cover.jpg", "cover")

            await box.manager.consolidateLibrary()

            #expect(box.names(in: "Band/Album") == ["01 One.mp3", "02 Two.mp3", "cover.jpg"])
            #expect(!box.exists("x"))
            #expect(!box.exists("y"))
        }

        @Test("a change of capitalization alone is carried out")
        @MainActor
        func caseOnlyRename() async throws {
            let box = try ConsolidationSandbox()
            let id = try box.addTrack("Band/Album/01 one.mp3", title: "One")

            await box.manager.consolidateLibrary()

            #expect(box.names(in: "Band/Album") == ["01 One.mp3"])
            #expect(try box.path(of: id) == box.url("Band/Album/01 One.mp3").path)
        }

        // MARK: - Never overwriting

        @Test("an existing file at the destination is never overwritten")
        @MainActor
        func keepsExistingFile() async throws {
            let box = try ConsolidationSandbox()
            let id = try box.addTrack("x/a.mp3", title: "One")
            try box.write("Band/Album/01 One.mp3", "someone else's file")

            await box.manager.consolidateLibrary()

            #expect(box.content("Band/Album/01 One.mp3") == "someone else's file")
            #expect(box.content("x/a.mp3") == "audio of x/a.mp3")
            #expect(try box.path(of: id) == box.url("x/a.mp3").path)
        }

        @Test("of two tracks that would get the same name, one stays where it is")
        @MainActor
        func sameNameTwice() async throws {
            let box = try ConsolidationSandbox()
            try box.addTrack("x/a.mp3", title: "One")
            let second = try box.addTrack("y/b.mp3", title: "One")

            await box.manager.consolidateLibrary()

            #expect(box.content("Band/Album/01 One.mp3") == "audio of x/a.mp3")
            #expect(box.content("y/b.mp3") == "audio of y/b.mp3")
            #expect(try box.path(of: second) == box.url("y/b.mp3").path)
        }

        @Test("a missing file is left alone and the others are still moved")
        @MainActor
        func missingFile() async throws {
            let box = try ConsolidationSandbox()
            let gone = try box.addTrack("x/gone.mp3", title: "Gone", number: 1, onDisk: false)
            try box.addTrack("x/a.mp3", title: "One", number: 2)

            await box.manager.consolidateLibrary()

            #expect(try box.path(of: gone) == box.url("x/gone.mp3").path)
            #expect(box.exists("Band/Album/02 One.mp3"))
        }

        // MARK: - Failure

        @Test("when the database can't be updated, the files are moved back")
        @MainActor
        func revertsOnDatabaseFailure() async throws {
            let box = try ConsolidationSandbox()
            let id = try box.addTrack("messy/a.mp3", title: "One")
            try box.write("messy/cover.jpg", "cover")
            try box.library.libExec(
                "CREATE TRIGGER refuse_move BEFORE UPDATE OF path ON tracks BEGIN SELECT RAISE(ABORT, 'no'); END"
            )

            await box.manager.consolidateLibrary()

            #expect(box.content("messy/a.mp3") == "audio of messy/a.mp3")
            #expect(box.content("messy/cover.jpg") == "cover")
            #expect(!box.exists("Band/Album/01 One.mp3"))
            #expect(try box.path(of: id) == box.url("messy/a.mp3").path)
            #expect(box.manager.lastConsolidationOutcome?.hadErrors == true)
            #expect(box.logTexts().first?.contains("\nREVERT\t1\n") == true)
        }

        @Test("an invalid template moves nothing and writes no log")
        @MainActor
        func invalidTemplate() async throws {
            let box = try ConsolidationSandbox(template: "[%title%")
            try box.addTrack("x/a.mp3", title: "One")

            let preview = await box.manager.consolidationPreview(into: nil)
            await box.manager.consolidateLibrary()

            #expect(preview.templateError != nil)
            #expect(box.exists("x/a.mp3"))
            #expect(box.logTexts().isEmpty)
        }

        @Test("nothing happens while a scan is running")
        @MainActor
        func notDuringScan() async throws {
            let box = try ConsolidationSandbox()
            try box.addTrack("x/a.mp3", title: "One")
            box.manager.isScanning = true

            await box.manager.consolidateLibrary()

            #expect(box.exists("x/a.mp3"))
            #expect(box.logTexts().isEmpty)
        }

        // MARK: - Targets, compilations, preview

        @Test("with a target folder, tracks move there and change library folder")
        @MainActor
        func intoTarget() async throws {
            let box = try ConsolidationSandbox()
            let id = try box.addTrack("x/a.mp3", title: "One")
            let other = box.base.appendingPathComponent("Other", isDirectory: true)
            let otherId = try box.addRoot(other)

            await box.manager.consolidateLibrary(into: Folder(url: other, id: otherId))

            #expect(try box.path(of: id) == other.appendingPathComponent("Band/Album/01 One.mp3").path)
            #expect(try box.library.libInt("SELECT folder_id FROM tracks") == Int(otherId))
            #expect(try box.library.libInt("SELECT track_count FROM folders WHERE id = \(otherId)") == 1)
            #expect(try box.library.libInt("SELECT track_count FROM folders WHERE id = \(box.rootId)") == 0)
        }

        @Test("the default template files compilations together, whatever their artists")
        @MainActor
        func compilation() async throws {
            let box = try ConsolidationSandbox(template: FilenameTemplate.defaultSource)
            try box.addTrack("x/a.mp3", title: "One", album: "Hits", artist: "A", number: 1, year: "2000", compilation: true)
            try box.addTrack("y/b.mp3", title: "Two", album: "Hits", artist: "B", number: 2, year: "2000", compilation: true)

            await box.manager.consolidateLibrary()

            #expect(box.names(in: "Compilations/2000 Hits") == ["01 One.mp3", "02 Two.mp3"])
        }

        @Test("the preview lists relative paths and touches nothing")
        @MainActor
        func preview() async throws {
            let box = try ConsolidationSandbox()
            try box.addTrack("x/a.mp3", title: "One", number: 1)
            try box.addTrack("x/gone.mp3", title: "Gone", number: 2, onDisk: false)

            let preview = await box.manager.consolidationPreview(into: nil)

            #expect(preview.moveCount == 1)
            #expect(preview.unavailable == 1)
            #expect(preview.hiddenMoveCount == 0)
            #expect(preview.rows.map(\.source) == ["x/a.mp3"])
            #expect(preview.rows.map(\.destination) == ["Band/Album/01 One.mp3"])
            #expect(preview.allMoves.first?.source == box.url("x/a.mp3").path)
            #expect(box.exists("x/a.mp3"))
            #expect(!box.exists("Band"))
            #expect(box.logTexts().isEmpty)
        }

        // MARK: - Recovery after a crash

        private func unfinishedLog(_ box: ConsolidationSandbox, trackId: Int64, from: String, to: String) throws -> URL {
            let lines = [
                "ROOT\t\(box.rootId)\t\(box.root.path)",
                "BEGIN\t1\tAlbum",
                "MOVE\t\(trackId)\t\(box.rootId)\t\(box.url(from).path)\t\(box.url(to).path)"
            ]
            let log = box.logs.appendingPathComponent("consolidation-2000-01-01.log")
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: log)
            return log
        }

        @Test("a file that arrived before the app stopped gets its row updated")
        func recovers() throws {
            let box = try ConsolidationSandbox()
            let id = try box.addTrack("x/a.mp3", title: "One", onDisk: false)
            try box.write("Band/a.mp3", "moved")
            let log = try unfinishedLog(box, trackId: id, from: "x/a.mp3", to: "Band/a.mp3")

            box.manager.recoverInterruptedConsolidation()

            #expect(try box.path(of: id) == box.url("Band/a.mp3").path)
            #expect(try String(contentsOf: log, encoding: .utf8).hasSuffix("\nEND\n"))
            #expect(ConsolidationJournal.unfinishedLogs().isEmpty)
        }

        @Test("a file that never moved keeps its row")
        func recoveryLeavesUnmovedFiles() throws {
            let box = try ConsolidationSandbox()
            let id = try box.addTrack("x/a.mp3", title: "One")
            _ = try unfinishedLog(box, trackId: id, from: "x/a.mp3", to: "Band/a.mp3")

            box.manager.recoverInterruptedConsolidation()

            #expect(try box.path(of: id) == box.url("x/a.mp3").path)
        }

        @Test("a recovery the database refuses is tried again next time")
        func recoveryFailureStaysOpen() throws {
            let box = try ConsolidationSandbox()
            try box.write("Band/a.mp3", "moved")
            let log = try unfinishedLog(box, trackId: 999, from: "x/a.mp3", to: "Band/a.mp3")

            box.manager.recoverInterruptedConsolidation()

            #expect(try !String(contentsOf: log, encoding: .utf8).contains("\nEND\n"))
        }

        @Test("only the newest twenty logs are kept, and other logs are not touched")
        func pruning() throws {
            let box = try ConsolidationSandbox()
            for index in 0..<25 {
                let name = String(format: "consolidation-2000-01-%02d.log", index + 1)
                try Data("END\n".utf8).write(to: box.logs.appendingPathComponent(name))
            }
            let unrelated = box.logs.appendingPathComponent("app.log")
            try Data().write(to: unrelated)

            let journal = try #require(ConsolidationJournal.create(template: "%title%"))
            journal.finish()

            let names = try FileManager.default.contentsOfDirectory(atPath: box.logs.path)
            #expect(names.filter { $0.hasPrefix("consolidation-") }.count == 20)
            #expect(names.contains(journal.url.lastPathComponent))
            #expect(names.contains("app.log"))
        }
    }
}

// MARK: - CUE and server tracks

private extension ConsolidationSandbox {
    func setSource(_ type: String, of id: Int64) throws {
        try library.libExec("UPDATE tracks SET source_type = ?, source_ref = 'x' WHERE id = ?", [type, id])
    }
}

extension SharedState {
    @Suite("Consolidation with CUE and server tracks")
    struct VirtualConsolidationTests {
        @Test("a server's folder is never the destination")
        @MainActor
        func serverFolder() async throws {
            let cache = RemoteTrackCache.root.appendingPathComponent("test-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: cache) }
            let box = try ConsolidationSandbox()
            try box.addTrack("old/a.mp3", title: "One")
            let serverId = try box.addRoot(cache)
            var server = Folder(url: cache, id: serverId)
            server.trackCount = 1000
            let local = Folder(url: box.root, id: box.rootId)

            #expect(LibraryManager.consolidationTarget(among: [local, server]) == nil)
            let other = Folder(url: box.base.appendingPathComponent("Other"), id: 99)
            #expect(LibraryManager.consolidationTarget(among: [local, server, other])?.id == box.rootId)

            let preview = await box.manager.consolidationPreview(into: server)
            await box.manager.consolidateLibrary(into: server)

            #expect(preview.templateError != nil)
            #expect(preview.moveCount == 0)
            #expect(box.exists("old/a.mp3"))
        }

        @Test("CUE and server tracks are counted and left alone")
        @MainActor
        func leftAlone() async throws {
            let box = try ConsolidationSandbox()
            let cue = try box.addTrack("sheets/disc.cue/01.flac", title: "Cue", onDisk: false)
            let server = try box.addTrack("server/1.flac", title: "Server")
            try box.setSource("cue", of: cue)
            try box.setSource("subsonic", of: server)

            let preview = await box.manager.consolidationPreview(into: nil)
            await box.manager.consolidateLibrary()

            #expect(preview.leftAlone == 2)
            #expect(preview.moveCount == 0)
            #expect(box.exists("server/1.flac"))
            #expect(try box.path(of: cue) == box.url("sheets/disc.cue/01.flac").path)
        }

        @Test("a disc-image format is not moved into a folder with a CUE sheet")
        @MainActor
        func cueFolder() async throws {
            let box = try ConsolidationSandbox()
            let cue = try box.addTrack("Band/Album/disc.cue/01.flac", title: "Cue", onDisk: false)
            try box.setSource("cue", of: cue)
            try box.addTrack("old/bonus.flac", title: "Bonus", number: 2)
            try box.addTrack("old/other.mp3", title: "Other", number: 3)

            let preview = await box.manager.consolidationPreview(into: nil)
            await box.manager.consolidateLibrary()

            #expect(preview.cueFolder == 1)
            #expect(preview.moveCount == 1)
            #expect(box.exists("old/bonus.flac"))
            #expect(!box.exists("old/other.mp3"))
        }
    }
}
