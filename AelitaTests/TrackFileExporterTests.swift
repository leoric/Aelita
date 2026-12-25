import Foundation
import Testing
@testable import Aelita

@Suite("TrackFileExporter")
struct TrackFileExporterTests {
    private func plan(_ paths: [String], library: [String] = ["/Music"]) -> [String] {
        TrackFileExporter.plan(
            trackURLs: paths.map { URL(fileURLWithPath: $0) },
            libraryFolderURLs: library.map { URL(fileURLWithPath: $0) }
        ).map(\.relativePath)
    }

    @Test("files keep their path below the library folder")
    func relativeToLibraryFolder() {
        #expect(plan(["/Music/A/Album/1.mp3", "/Music/B/2.mp3"]) == ["A/Album/1.mp3", "B/2.mp3"])
    }

    @Test("without folder structure every file goes directly into the destination")
    func flat() {
        let urls = ["/Music/A/Album/1.mp3", "/Music/B/1.mp3", "/Music/B/2.mp3"].map { URL(fileURLWithPath: $0) }
        let result = TrackFileExporter.plan(
            trackURLs: urls,
            libraryFolderURLs: [URL(fileURLWithPath: "/Music")],
            preserveFolderStructure: false
        ).map(\.relativePath)
        #expect(result == ["1.mp3", "1 (2).mp3", "2.mp3"])
    }

    @Test("a file listed twice is exported once")
    func duplicates() {
        #expect(plan(["/Music/A/1.mp3", "/Music/A/1.mp3"]) == ["A/1.mp3"])
    }

    @Test("tracks from several library folders are grouped by library folder")
    func severalLibraryFolders() {
        let result = plan(["/Music/A/1.mp3", "/Volumes/Disk/Rips/B/2.mp3"], library: ["/Music", "/Volumes/Disk/Rips"])
        #expect(result == ["Music/A/1.mp3", "Rips/B/2.mp3"])
    }

    @Test("the deepest library folder wins when library folders are nested")
    func nestedLibraryFolders() {
        #expect(plan(["/Music/Rips/A/1.mp3"], library: ["/Music", "/Music/Rips"]) == ["A/1.mp3"])
    }

    @Test("a file outside every library folder keeps its containing folder")
    func outsideLibrary() {
        #expect(plan(["/Elsewhere/Album/1.mp3"]) == ["Album/1.mp3"])
    }

    @Test("different files that would land on the same path are numbered")
    func collisions() {
        let result = plan(["/Elsewhere/Album/1.mp3", "/Other/Album/1.mp3", "/Third/Album/1.mp3"])
        #expect(result == ["Album/1.mp3", "Album/1 (2).mp3", "Album/1 (3).mp3"])
    }

    @Test("copy recreates the folder structure and replaces files already there")
    func copiesFiles() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fileManager.removeItem(at: root) }

        let library = root.appendingPathComponent("Library")
        let source = library.appendingPathComponent("Artist/Album/1.mp3")
        try fileManager.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("new".utf8).write(to: source)

        let destination = root.appendingPathComponent("Export")
        let existing = destination.appendingPathComponent("Artist/Album/1.mp3")
        try fileManager.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: existing)

        let missing = library.appendingPathComponent("Artist/Album/gone.mp3")
        let files = TrackFileExporter.plan(trackURLs: [source, missing], libraryFolderURLs: [library])
        let summary = await TrackFileExporter.copy(files, to: destination)

        #expect(summary.copied == 1)
        #expect(summary.failures.count == 1)
        #expect(try String(contentsOf: existing, encoding: .utf8) == "new")
    }

    @Test("exporting into the library itself leaves the files alone")
    func skipsSameFile() async throws {
        let fileManager = FileManager.default
        let library = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fileManager.removeItem(at: library) }

        let source = library.appendingPathComponent("A/1.mp3")
        try fileManager.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: source)

        let files = TrackFileExporter.plan(trackURLs: [source], libraryFolderURLs: [library])
        let summary = await TrackFileExporter.copy(files, to: library)

        #expect(summary.skipped == 1)
        #expect(summary.copied == 0)
        #expect(try String(contentsOf: source, encoding: .utf8) == "x")
    }
}
