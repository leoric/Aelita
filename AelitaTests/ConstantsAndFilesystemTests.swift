import Foundation
import Testing
@testable import Aelita

// MARK: - Equalizer

@Suite("Equalizer presets")
struct EqualizerPresetTests {
    @Test("every preset sets all ten bands within the usual range")
    func gainShape() {
        #expect(EqualizerPreset.allCases.count == 23)
        for preset in EqualizerPreset.allCases {
            #expect(preset.gains.count == EqualizerFrequency.allCases.count, "\(preset)")
            #expect(preset.gains.allSatisfy { (-12...12).contains($0) }, "\(preset)")
            #expect(!preset.displayName.isEmpty, "\(preset)")
            #expect(!preset.description.isEmpty, "\(preset)")
        }
    }

    @Test("flat changes nothing")
    func flat() {
        #expect(EqualizerPreset.flat.gains == Array(repeating: 0, count: 10))
    }

    @Test("presets are identified by a unique stored name")
    func rawValues() {
        let rawValues = EqualizerPreset.allCases.map(\.rawValue)
        #expect(Set(rawValues).count == rawValues.count)
        #expect(EqualizerPreset(rawValue: "hiphop") == .hipHop)
        #expect(EqualizerPreset(rawValue: "increasebass") == .increaseBass)
        #expect(EqualizerPreset(rawValue: "nonsense") == nil)
    }

    @Test("bass and treble presets move the bands they name")
    func tonalPresets() {
        let low = 0..<3
        let high = 7..<10
        #expect(EqualizerPreset.increaseBass.gains[low].allSatisfy { $0 > 0 })
        #expect(EqualizerPreset.reduceBass.gains[low].allSatisfy { $0 < 0 })
        #expect(EqualizerPreset.increaseTreble.gains[high].allSatisfy { $0 > 0 })
        #expect(EqualizerPreset.reduceTreble.gains[high].allSatisfy { $0 < 0 })
        #expect(EqualizerPreset.rock.gains == [4, 3, -1, -1, 1, 2, 3, 3, 3, 3])
    }

    @Test("the ten bands run from 32 Hz to 16 kHz")
    func frequencies() {
        #expect(EqualizerFrequency.allFrequencies == [32, 64, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000])
        #expect(EqualizerFrequency.allFrequencies == EqualizerFrequency.allFrequencies.sorted())
    }

    @Test("band labels switch to kilohertz from 1000")
    func frequencyLabels() {
        #expect(EqualizerFrequency.hz32.label == "32")
        #expect(EqualizerFrequency.hz500.label == "500")
        #expect(EqualizerFrequency.hz1000.label == "1K")
        #expect(EqualizerFrequency.hz16000.label == "16K")
    }
}

// MARK: - Constants

@Suite("Constants")
struct ConstantsTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aelita-constants-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("the audio formats the app imports exclude the ones it declines")
    func audioFormats() {
        #expect(!AudioFormat.supportedExtensions.isEmpty)
        #expect(AudioFormat.supportedExtensions == AudioFormat.supportedExtensions.sorted())
        #expect(AudioFormat.supportedFormats.map(\.fileExtension) == AudioFormat.supportedExtensions)
        #expect(AudioFormat.supportedFormatGroups.count <= AudioFormat.supportedFormats.count)

        let excluded = Set(AudioFormat.unsupportedExtensions).union(AudioFormat.withheldExtensions)
        #expect(Set(AudioFormat.supportedExtensions).isDisjoint(with: excluded))
    }

    @Test("support checks ignore case")
    func audioFormatChecks() throws {
        let supported = try #require(AudioFormat.supportedExtensions.first)
        #expect(AudioFormat.isSupported(supported))
        #expect(AudioFormat.isSupported(supported.uppercased()))
        #expect(!AudioFormat.isSupported("definitely-not-audio"))
        #expect(!AudioFormat.isSupported(""))

        for declined in AudioFormat.unsupportedExtensions + AudioFormat.withheldExtensions {
            #expect(!AudioFormat.isSupported(declined), "\(declined)")
            #expect(AudioFormat.isNotSupported(declined), "\(declined)")
            #expect(AudioFormat.isNotSupported(declined.uppercased()), "\(declined)")
        }
        #expect(!AudioFormat.isNotSupported(supported))
        #expect(!AudioFormat.isNotSupported("definitely-not-audio"))
    }

    @Test("artwork extensions are matched without regard to case")
    func albumArtExtensions() {
        #expect(AlbumArtFormat.isSupported("png"))
        #expect(AlbumArtFormat.isSupported("JPEG"))
        #expect(AlbumArtFormat.isSupported("WebP"))
        #expect(!AlbumArtFormat.isSupported("gif"))
        #expect(!AlbumArtFormat.isSupported(""))
    }

    @Test("cover files are known names with supported extensions, sorted, regular files only")
    func coverFiles() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["cover.jpg", "Folder.PNG", "ALBUM.jpeg", "front.gif", "random.jpg", "cover.txt", ".hidden.png"] {
            try Data([1]).write(to: directory.appendingPathComponent(name))
        }
        // A directory with a cover-like name is not a cover.
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("artwork.png", isDirectory: true), withIntermediateDirectories: false
        )

        let covers = AlbumArtFormat.coverFiles(in: directory).map(\.lastPathComponent)

        #expect(covers == ["ALBUM.jpeg", "cover.jpg", "Folder.PNG"])
    }

    @Test("a folder that does not exist has no covers")
    func coverFilesMissingDirectory() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("aelita-missing-\(UUID().uuidString)")
        #expect(AlbumArtFormat.coverFiles(in: missing).isEmpty)
    }

    @Test("built-in playlists show a translated name, and other playlists keep theirs")
    func defaultPlaylistNames() {
        let criteria = SmartPlaylistCriteria()
        for stored in [DefaultPlaylists.favorites, DefaultPlaylists.mostPlayed, DefaultPlaylists.recentlyPlayed] {
            #expect(!DefaultPlaylists.displayName(forStoredName: stored).isEmpty)
            let builtIn = Playlist(name: stored, criteria: criteria)
            #expect(DefaultPlaylists.displayName(for: builtIn) == DefaultPlaylists.displayName(forStoredName: stored))
        }
        #expect(DefaultPlaylists.displayName(forStoredName: "My Mix") == "My Mix")

        // The user's own playlist may reuse a built-in name without being renamed on screen.
        let userSmart = Playlist(name: DefaultPlaylists.favorites, criteria: criteria, isUserEditable: true)
        #expect(DefaultPlaylists.displayName(for: userSmart) == DefaultPlaylists.favorites)
        let regular = Playlist(name: DefaultPlaylists.favorites, tracks: [])
        #expect(DefaultPlaylists.displayName(for: regular) == DefaultPlaylists.favorites)
        let otherBuiltIn = Playlist(name: "Something Else", criteria: criteria)
        #expect(DefaultPlaylists.displayName(for: otherBuiltIn) == "Something Else")
    }

    @Test("empty playlists explain themselves according to what they are")
    func defaultPlaylistEmptyText() {
        let criteria = SmartPlaylistCriteria()
        let favorites = Playlist(name: DefaultPlaylists.favorites, criteria: criteria)
        let mostPlayed = Playlist(name: DefaultPlaylists.mostPlayed, criteria: criteria)
        let recent = Playlist(name: DefaultPlaylists.recentlyPlayed, criteria: criteria)
        let custom = Playlist(name: "Custom", criteria: criteria)
        let regular = Playlist(name: "Regular", tracks: [])

        let titles = [favorites, mostPlayed, recent, custom, regular].map { DefaultPlaylists.noSongsText(for: $0) }
        #expect(titles.allSatisfy { !$0.isEmpty })
        #expect(Set(titles).count == 5)

        let hints = [favorites, mostPlayed, recent, custom, regular].map { DefaultPlaylists.emptyStateText(for: $0) }
        #expect(hints.allSatisfy { !$0.isEmpty })
        #expect(Set(hints).count == 5)
    }

    @Test("durations format with and without hours")
    func stringFormats() {
        #expect(String(format: StringFormat.hhmmss, 1, 2, 3) == "1:02:03")
        #expect(String(format: StringFormat.mmss, 5, 7) == "5:07")
    }

    @Test("the displayed version starts with the app version")
    func displayVersion() {
        #expect(About.displayVersion.hasPrefix(About.appVersion))
        #expect(About.bundleIdentifier.isEmpty == false)
    }
}

// MARK: - Filesystem utilities

@Suite("Filesystem utilities")
struct FilesystemUtilsTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aelita-fs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ text: String, to name: String, in directory: URL) throws {
        let url = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: Folder hash

    @Test("a folder hash is a stable SHA-256 of its audio files")
    func hashIsStable() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try write("audio", to: "Album/a.mp3", in: directory)

        let computed = await FilesystemUtils.computeFolderHash(for: directory)
        let first = try #require(computed)
        let second = await FilesystemUtils.computeFolderHash(for: directory)

        #expect(first.count == 64)
        #expect(first.allSatisfy { $0.isHexDigit })
        #expect(second == first)
    }

    @Test("the hash changes when audio files are added, resized or renamed")
    func hashTracksAudio() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try write("audio", to: "a.mp3", in: directory)
        let original = await FilesystemUtils.computeFolderHash(for: directory)

        try write("audio and then some", to: "a.mp3", in: directory)
        let resized = await FilesystemUtils.computeFolderHash(for: directory)
        #expect(resized != original)

        try write("more", to: "b.mp3", in: directory)
        let added = await FilesystemUtils.computeFolderHash(for: directory)
        #expect(added != resized)

        try FileManager.default.moveItem(at: directory.appendingPathComponent("b.mp3"), to: directory.appendingPathComponent("c.mp3"))
        let renamed = await FilesystemUtils.computeFolderHash(for: directory)
        #expect(renamed != added)
    }

    @Test("files that are neither audio nor cover art do not affect the hash")
    func hashIgnoresOtherFiles() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try write("audio", to: "a.mp3", in: directory)
        let original = await FilesystemUtils.computeFolderHash(for: directory)

        try write("notes", to: "notes.txt", in: directory)
        try write("image", to: "holiday.jpg", in: directory)
        try write("hidden", to: ".hidden.mp3", in: directory)
        #expect(await FilesystemUtils.computeFolderHash(for: directory) == original)

        try write("image", to: "cover.jpg", in: directory)
        #expect(await FilesystemUtils.computeFolderHash(for: directory) != original)
    }

    @Test("there is no hash for a folder without audio or for something that is not a folder")
    func hashUnavailable() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(await FilesystemUtils.computeFolderHash(for: directory) == nil)

        try write("notes", to: "notes.txt", in: directory)
        #expect(await FilesystemUtils.computeFolderHash(for: directory) == nil)
        #expect(await FilesystemUtils.computeFolderHash(for: directory.appendingPathComponent("notes.txt")) == nil)
        #expect(await FilesystemUtils.computeFolderHash(for: directory.appendingPathComponent("missing")) == nil)
        #expect(await FilesystemUtils.computeFolderHash(for: URL(string: "https://example.com/music")!) == nil)
    }

    // MARK: Modification time

    @Test("a folder counts as changed once its time moves beyond the tolerance")
    func modificationTimestamp() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: directory.path)

        #expect(!FilesystemUtils.modificationTimestampChanged(for: directory, comparedTo: stamp))
        #expect(!FilesystemUtils.modificationTimestampChanged(for: directory, comparedTo: stamp.addingTimeInterval(-0.5)))
        #expect(FilesystemUtils.modificationTimestampChanged(for: directory, comparedTo: stamp.addingTimeInterval(-10)))
        #expect(FilesystemUtils.modificationTimestampChanged(for: directory, comparedTo: stamp.addingTimeInterval(10)))
        #expect(!FilesystemUtils.modificationTimestampChanged(for: directory, comparedTo: stamp.addingTimeInterval(-10), tolerance: 30))
    }

    @Test("a folder whose time cannot be read is assumed to have changed")
    func modificationTimestampMissing() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("aelita-gone-\(UUID().uuidString)")
        #expect(FilesystemUtils.modificationTimestampChanged(for: missing, comparedTo: Date()))
    }

    // MARK: Names and files

    @Test("characters a filename cannot hold become underscores")
    func sanitizeFilename() {
        #expect(FilesystemUtils.sanitizeFilename("Road Trip") == "Road Trip")
        #expect(FilesystemUtils.sanitizeFilename("AC/DC: Live?") == "AC_DC_ Live_")
        #expect(FilesystemUtils.sanitizeFilename("a\\b*c|d\"e<f>g%h") == "a_b_c_d_e_f_g_h")
        #expect(FilesystemUtils.sanitizeFilename("  padded \n") == "padded")
        #expect(FilesystemUtils.sanitizeFilename("日本語のプレイリスト") == "日本語のプレイリスト")
    }

    @Test("a name with nothing left becomes Untitled and long names are cut")
    func sanitizeFilenameLimits() {
        #expect(FilesystemUtils.sanitizeFilename("") == "Untitled")
        #expect(FilesystemUtils.sanitizeFilename("   \n") == "Untitled")
        #expect(FilesystemUtils.sanitizeFilename(String(repeating: "a", count: 300)).count == 255)
        #expect(FilesystemUtils.sanitizeFilename("///") == "___")
    }

    @Test("an M3U file is written as UTF-8 and overwrites what was there")
    func writeM3U() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("list.m3u8")

        try FilesystemUtils.writeM3UFile(content: "#EXTM3U\nSong – ü.mp3\n", to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == "#EXTM3U\nSong – ü.mp3\n")

        try FilesystemUtils.writeM3UFile(content: "#EXTM3U\n", to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == "#EXTM3U\n")
    }

    @Test("writing into a folder that does not exist fails")
    func writeM3UFailure() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aelita-nope-\(UUID().uuidString)")
            .appendingPathComponent("list.m3u8")
        #expect(throws: Error.self) { try FilesystemUtils.writeM3UFile(content: "x", to: url) }
    }

    @Test("a local folder is not a slow filesystem, and neither is a path that cannot be read")
    func slowFilesystem() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(!FilesystemUtils.isSlowFilesystem(url: directory))
        #expect(!FilesystemUtils.isSlowFilesystem(url: directory.appendingPathComponent("missing")))
    }
}
