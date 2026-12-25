import Foundation
import Testing
@testable import Aelita

@Suite("FilenameTemplate")
struct FilenameTemplateTests {
    private let file = URL(fileURLWithPath: "/Music/old name.flac")

    private func path(_ template: String, _ tags: [String: String]) throws -> String {
        try FilenameTemplate(template).relativePath(tags: tags, originalURL: file)
    }

    // MARK: - Conditional sections

    private let numbering = "[[%discnumber%-]%tracknumber% ]%title%"

    @Test("disc number without track number leaves only the title")
    func discWithoutTrack() throws {
        #expect(try path(numbering, ["title": "Song", "discnumber": "1"]) == "Song.flac")
    }

    @Test("track number without disc number drops the disc part")
    func trackWithoutDisc() throws {
        #expect(try path(numbering, ["title": "Song", "tracknumber": "03"]) == "03 Song.flac")
    }

    @Test("track number and disc number are both used")
    func trackAndDisc() throws {
        let tags = ["title": "Song", "tracknumber": "03", "discnumber": "2"]
        #expect(try path(numbering, tags) == "2-03 Song.flac")
    }

    // MARK: - Default template

    private let defaultTemplate = FilenameTemplate.defaultSource

    @Test("a regular album track goes under its album artist, year and album")
    func regularTrack() throws {
        let tags = ["title": "Song", "album": "Album", "album artist": "Artist", "year": "1997", "tracknumber": "03"]
        #expect(try path(defaultTemplate, tags) == "Artist/1997 Album/03 Song.flac")
    }

    @Test("Various Artists and Compilations album artists go to the Compilations folder, ignoring case")
    func compilationByAlbumArtist() throws {
        for albumArtist in ["Various Artists", "various artists", "Compilations"] {
            let tags = ["title": "Song", "album": "Album", "album artist": albumArtist, "discnumber": "2", "tracknumber": "05"]
            #expect(try path(defaultTemplate, tags) == "Compilations/Album/2.05 Song.flac")
        }
    }

    @Test("the compilation flag goes to the Compilations folder")
    func compilationByFlag() throws {
        let tags = ["title": "Song", "album": "Album", "album artist": "Artist", "compilation": "1"]
        #expect(try path(defaultTemplate, tags) == "Compilations/Album/Song.flac")
    }

    @Test("the default template parses")
    func defaultParses() throws {
        _ = try FilenameTemplate(FilenameTemplate.defaultSource)
    }

    // MARK: - Functions

    @Test("$if without else is empty when the condition fails")
    func ifWithoutElse() throws {
        #expect(try path("$if(%genre%,%genre%)/%title%", ["title": "Song"]) == "Unknown/Song.flac")
        #expect(try path("$if(%genre%,%genre%)/%title%", ["title": "Song", "genre": "Rock"]) == "Rock/Song.flac")
    }

    @Test("$if2 falls back, $upper, $lower, $left and $num transform")
    func otherFunctions() throws {
        #expect(try path("$if2(%album artist%,%artist%)", ["artist": "Solo"]) == "Solo.flac")
        #expect(try path("$upper(%title%)", ["title": "abc"]) == "ABC.flac")
        #expect(try path("$lower(%title%)", ["title": "ABC"]) == "abc.flac")
        #expect(try path("$left(%title%,2)", ["title": "abcdef"]) == "ab.flac")
        #expect(try path("$num(%tracknumber%,3) %title%", ["tracknumber": "7", "title": "S"]) == "007 S.flac")
    }

    // MARK: - Safe names

    @Test("a slash in a tag doesn't create a folder")
    func slashInTag() throws {
        #expect(try path("%artist%/%title%", ["artist": "AC/DC", "title": "T.N.T."]) == "AC_DC/T.N.T.flac")
    }

    @Test("leading dots are removed so a name can't be hidden or climb out of the folder")
    func leadingDots() throws {
        #expect(try path("%album%/%title%", ["album": "..", "title": ".hidden"]) == "Unknown/hidden.flac")
    }

    @Test("an empty file name falls back to the current one")
    func emptyFileName() throws {
        #expect(try path("%artist%/%title%", ["artist": "Artist"]) == "Artist/old name.flac")
    }

    @Test("names are cut to the filesystem limit and keep their extension")
    func longNames() throws {
        let result = try path("%title%", ["title": String(repeating: "a", count: 400)])
        #expect(result.utf8.count == 255)
        #expect(result.hasSuffix(".flac"))
    }

    // MARK: - Parsing

    @Test("malformed templates are rejected", arguments: [
        "[%title%", "%title%]", "%title", "$nope(%title%)", "$if(%title%)", "$upper(%title%", "$upper"
    ])
    func rejectsMalformed(_ template: String) {
        #expect(throws: FilenameTemplate.ParseError.self) { try FilenameTemplate(template) }
    }

    // MARK: - Tag values

    @Test("placeholders for missing tags count as missing")
    func placeholders() {
        var values = FilenameTagValues()
        values.artist = "Unknown Artist"
        values.album = "Unknown Album"
        values.year = "Unknown Year"
        values.title = "Song"
        let tags = values.lookup(fileStem: "stem")
        #expect(tags["artist"] == nil)
        #expect(tags["album"] == nil)
        #expect(tags["year"] == nil)
        #expect(tags["title"] == "Song")
    }

    @Test("the album artist falls back to the artist")
    func albumArtistFallback() {
        var values = FilenameTagValues()
        values.artist = "Artist"
        #expect(values.lookup(fileStem: "x")["album artist"] == "Artist")
        values.albumArtist = "Band"
        #expect(values.lookup(fileStem: "x")["album artist"] == "Band")
    }

    @Test("track numbers have two digits and zero means not set")
    func numbers() {
        var values = FilenameTagValues()
        values.trackNumber = 3
        values.discNumber = 0
        let tags = values.lookup(fileStem: "x")
        #expect(tags["tracknumber"] == "03")
        #expect(tags["discnumber"] == nil)
    }

    // MARK: - Albums

    private func track(album: String?, artist: String = "Era", year: String?) -> FilenameTagValues {
        var values = FilenameTagValues()
        values.artist = artist
        values.album = album
        values.year = year
        return values
    }

    @Test("an album gets the year most of its tracks carry, so it isn't split across folders")
    func commonYear() {
        let tracks = [
            track(album: "ERA VIII", year: "2026"), track(album: "era viii", year: nil),
            track(album: "ERA VIII", year: "2026"), track(album: "ERA VIII", year: "2025"),
            track(album: "Other", year: "1999")
        ]
        let consensus = FilenameTagValues.albumConsensus(of: tracks)
        #expect(consensus[tracks[0].albumKey ?? ""]?.year == "2026")
        #expect(consensus[tracks[4].albumKey ?? ""]?.year == "1999")
    }

    @Test("an album takes the spelling most of its tracks use")
    func commonSpelling() {
        var tracks = (0..<11).map { _ in track(album: "Heart of Steel", artist: "At Vance", year: nil) }
        tracks.append(track(album: "Heart Of Steel", artist: "At Vance", year: "2000"))
        let consensus = FilenameTagValues.albumConsensus(of: tracks)
        let result = consensus[tracks[0].albumKey ?? ""]
        #expect(tracks[0].albumKey == tracks[11].albumKey)
        #expect(result?.album == "Heart of Steel")
        #expect(result?.year == "2000")

        var tags = tracks[11].lookup(fileStem: "x")
        result?.apply(to: &tags)
        #expect(tags["album"] == "Heart of Steel")
        #expect(tags["year"] == "2000")
    }

    @Test("on a tie the earlier year wins, and tracks without an album are left alone")
    func commonYearTie() {
        let tracks = [track(album: "A", year: "2001"), track(album: "A", year: "1999"), track(album: nil, year: "2020")]
        let consensus = FilenameTagValues.albumConsensus(of: tracks)
        #expect(consensus[tracks[0].albumKey ?? ""]?.year == "1999")
        #expect(tracks[2].albumKey == nil)
    }

    // MARK: - Folder spelling

    @Test("folders keep the spelling they already have, so the recorded path is the real one")
    func existingSpelling() {
        let resolver = DestinationFolderResolver { directory in
            directory == "/lib" ? ["Era", "At Vance"] : []
        }
        let root = URL(fileURLWithPath: "/lib")
        #expect(resolver.resolve("ERA/ERA VIII/01 Song.mp3", below: root) == "Era/ERA VIII/01 Song.mp3")
        #expect(resolver.resolve("era/Other/02 Song.mp3", below: root) == "Era/Other/02 Song.mp3")
    }

    @Test("a folder planned with one spelling is used with that spelling afterwards")
    func plannedSpelling() {
        let resolver = DestinationFolderResolver { _ in [] }
        let root = URL(fileURLWithPath: "/lib")
        #expect(resolver.resolve("New/A/x.mp3", below: root) == "New/A/x.mp3")
        #expect(resolver.resolve("NEW/B/y.mp3", below: root) == "New/B/y.mp3")
    }

    @Test("an exact match wins over a case variant")
    func exactSpelling() {
        let resolver = DestinationFolderResolver { _ in ["era", "ERA"] }
        #expect(resolver.resolve("ERA/x.mp3", below: URL(fileURLWithPath: "/lib")) == "ERA/x.mp3")
    }

    @Test("the real spelling of a file's path is found even when the recorded one differs in case")
    func onDiskSpelling() {
        let resolver = DestinationFolderResolver { directory in
            switch directory {
            case "/lib": return ["Era"]
            case "/lib/Era": return ["ERA VIII"]
            case "/lib/Era/ERA VIII": return ["01 The Fallen King.mp3"]
            default: return []
            }
        }
        #expect(
            resolver.onDiskPath("/lib/ERA/ERA VIII/01 the fallen king.mp3", below: "/lib")
                == "/lib/Era/ERA VIII/01 The Fallen King.mp3"
        )
    }
}
