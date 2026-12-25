import Foundation
import Testing
@testable import Aelita

@Suite("TOML parser")
struct TOMLParserTests {
    @Test("scalars, comments and tables")
    func basics() throws {
        let root = try TOMLParser.parse("""
            # leading comment
            title = "Hello \\"world\\"\\n" # trailing comment
            count = 1_000
            ratio = 0.5
            on = true
            day = 2024-01-31
            literal = 'C:\\path'

            [section]
            key = "value"
            """)
        #expect(root["title"] == .string("Hello \"world\"\n"))
        #expect(root["count"] == .integer(1000))
        #expect(root["ratio"] == .double(0.5))
        #expect(root["on"] == .bool(true))
        #expect(root["day"] == .string("2024-01-31"))
        #expect(root["literal"] == .string("C:\\path"))
        #expect(root["section"] == .table(["key": .string("value")]))
    }

    @Test("unicode escapes and non-ASCII text")
    func unicode() throws {
        let root = try TOMLParser.parse("a = \"caf\\u00E9 \u{1F3B5}\"")
        #expect(root["a"] == .string("caf\u{E9} \u{1F3B5}"))
    }

    @Test("dotted array-of-tables headers attach to the latest element")
    func nestedArrays() throws {
        let root = try TOMLParser.parse("""
            [[groups]]
            match = "any"
            [[groups.rules]]
            field = "a"
            [[groups.rules]]
            field = "b"
            [[groups.groups]]
            match = "all"
            [[groups.groups.rules]]
            field = "c"
            [[groups]]
            match = "all"
            """)
        guard case .array(let groups)? = root["groups"], groups.count == 2,
              case .table(let first) = groups[0], case .table(let second) = groups[1] else {
            Issue.record("expected two groups")
            return
        }
        #expect(first["match"] == .string("any"))
        guard case .array(let rules)? = first["rules"] else {
            Issue.record("expected rules")
            return
        }
        #expect(rules.count == 2)
        guard case .array(let inner)? = first["groups"], case .table(let innerGroup) = inner[0] else {
            Issue.record("expected nested group")
            return
        }
        #expect(innerGroup["rules"] != nil)
        #expect(second["rules"] == nil)
    }

    @Test("errors carry the line number")
    func errorLines() {
        #expect(throws: TOMLParseError(line: 2, message: "invalid value 'oops'")) {
            try TOMLParser.parse("a = 1\nb = oops")
        }
        #expect(throws: TOMLParseError.self) { try TOMLParser.parse("a = \"open") }
        #expect(throws: TOMLParseError.self) { try TOMLParser.parse("a = 1\na = 2") }
        #expect(throws: TOMLParseError.self) { try TOMLParser.parse("[t]\n[t]") }
        #expect(throws: TOMLParseError.self) { try TOMLParser.parse("a = [1, 2]") }
        #expect(throws: TOMLParseError.self) { try TOMLParser.parse("a = 1 b = 2") }
        #expect(throws: TOMLParseError.self) { try TOMLParser.parse("a = \"bad \\q\"") }
    }
}

@Suite("Smart playlist TOML")
struct SmartPlaylistTOMLTests {
    private func rule(_ field: String, _ condition: SmartPlaylistCriteria.Condition, _ value: String) -> SmartPlaylistCriteria.Rule {
        .init(field: field, condition: condition, value: value)
    }

    private var complexCriteria: SmartPlaylistCriteria {
        SmartPlaylistCriteria(
            matchType: .any,
            rules: [
                rule("genre", .contains, "Rock \"n\" Roll\\Blues"),
                rule("year", .greaterThan, "1989"),
                rule("duration", .lessThan, "210"),
                rule("lastPlayedDate", .inLast, "4weeks"),
                rule("dateAdded", .greaterThan, "2024-01-31"),
                rule("isFavorite", .equals, "true"),
                rule("title", .regex, "^(Live|Demo)\\b")
            ],
            groups: [
                .init(
                    matchType: .all,
                    rules: [rule("artist", .equals, "Björk"), rule("rating", .greaterThanOrEqual, "4")],
                    groups: [
                        .init(matchType: .any, rules: [rule("album", .startsWith, "Vol")], groups: [])
                    ]
                ),
                .init(matchType: .all, rules: [rule("composer", .notContains, "x")], groups: [])
            ],
            limit: 25,
            sortBy: "playCount",
            sortAscending: false,
            autoUpdate: false
        )
    }

    @Test("a playlist survives export and import unchanged")
    func roundTrip() throws {
        let text = SmartPlaylistTOML.encode(name: "Road \"Trip\" \u{1F3B5}", criteria: complexCriteria)
        let document = try SmartPlaylistTOML.decode(text, fallbackName: "fallback")
        #expect(document.name == "Road \"Trip\" \u{1F3B5}")
        #expect(document.criteria == complexCriteria)
    }

    @Test("the built-in playlists round-trip, including the legacy relative date")
    func builtIns() throws {
        for playlist in Playlist.createDefaultSmartPlaylists() {
            let criteria = try #require(playlist.smartCriteria)
            let text = SmartPlaylistTOML.encode(name: playlist.name, criteria: criteria)
            let document = try SmartPlaylistTOML.decode(text, fallbackName: "x")
            #expect(document.criteria == criteria)
        }
    }

    @Test("an exported file starts with comments explaining what it is")
    func header() {
        let text = SmartPlaylistTOML.encode(name: "A", criteria: complexCriteria)
        #expect(text.hasPrefix("# Aelita smart playlist\n"))
        let firstKey = text.components(separatedBy: "\n").first { !$0.hasPrefix("#") && !$0.isEmpty }
        #expect(firstKey == "version = 1")
        // Everything before the first key is a comment.
        #expect(text.contains("a saved search"))
        #expect(text.contains("playCount"))
        #expect(text.contains("[[groups.rules]]"))
    }

    @Test("numbers and booleans are written as native TOML values, durations as H:MM:SS")
    func nativeValues() {
        let text = SmartPlaylistTOML.encode(name: "A", criteria: complexCriteria)
        #expect(text.contains("value = 1989\n"))
        #expect(text.contains("value = true\n"))
        #expect(text.contains("value = \"0:03:30\"\n"))
    }

    @Test("defaults apply and the file name stands in for a missing name")
    func defaults() throws {
        let document = try SmartPlaylistTOML.decode("""
            [[rules]]
            field = "artist"
            condition = "equals"
            value = "Beck"
            """, fallbackName: "From File")
        #expect(document.name == "From File")
        #expect(document.criteria.matchType == .all)
        #expect(document.criteria.limit == nil)
        #expect(document.criteria.sortAscending)
        #expect(document.criteria.autoUpdate)
    }

    @Test("values may be given as strings or native numbers")
    func flexibleValues() throws {
        let document = try SmartPlaylistTOML.decode("""
            [[rules]]
            field = "year"
            condition = "equals"
            value = "1999"
            [[rules]]
            field = "duration"
            condition = "greaterThan"
            value = 90
            [[rules]]
            field = "isFavorite"
            condition = "equals"
            value = "false"
            """, fallbackName: "x")
        #expect(document.criteria.rules.map(\.value) == ["1999", "90", "false"])
    }

    private func decodeError(_ text: String) -> String? {
        do {
            _ = try SmartPlaylistTOML.decode(text, fallbackName: "x")
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func oneRule(_ field: String, _ condition: String, _ value: String) -> String {
        "[[rules]]\nfield = \"\(field)\"\ncondition = \"\(condition)\"\nvalue = \(value)\n"
    }

    @Test("invalid files are rejected with a useful message")
    func rejections() {
        #expect(decodeError("") != nil) // no rules
        #expect(decodeError("name = \"x\"\n") != nil)
        #expect(decodeError("not toml at all") != nil)
        #expect(decodeError(oneRule("nope", "equals", "\"x\""))?.contains("unknown field 'nope'") == true)
        // contains does not suit a number field
        #expect(decodeError(oneRule("year", "contains", "\"x\""))?.contains("cannot be used") == true)
        #expect(decodeError(oneRule("title", "regex", "\"(\""))?.contains("regular expression") == true)
        #expect(decodeError(oneRule("playCount", "equals", "\"many\""))?.contains("whole number") == true)
        #expect(decodeError(oneRule("duration", "equals", "\"abc\"")) != nil)
        #expect(decodeError(oneRule("dateAdded", "greaterThan", "\"yesterday\"")) != nil)
        #expect(decodeError(oneRule("dateAdded", "inLast", "\"2024-01-31\"")) != nil)
        #expect(decodeError(oneRule("isFavorite", "equals", "\"maybe\"")) != nil)
        #expect(decodeError(oneRule("title", "equals", "\"\"")) != nil)
        #expect(decodeError(oneRule("title", "equals", "true")) == nil) // booleans read as text for text fields
    }

    @Test("structure and settings are validated")
    func structureErrors() {
        let rule = oneRule("title", "equals", "\"x\"")
        #expect(decodeError("match = \"some\"\n" + rule) != nil)
        #expect(decodeError("limit = 0\n" + rule) != nil)
        #expect(decodeError("limit = \"ten\"\n" + rule) != nil)
        #expect(decodeError("sort_by = \"nonsense\"\n" + rule) != nil)
        #expect(decodeError("version = 99\n" + rule) != nil)
        #expect(decodeError("[rules]\nfield = \"title\"\n") != nil) // single brackets
        #expect(decodeError("sort_ascending = \"yes\"\n" + rule) != nil)
    }

    @Test("an error names the rule it is in")
    func errorContext() {
        let text = oneRule("title", "equals", "\"x\"") + "[[groups]]\n[[groups.rules]]\nfield = \"bogus\"\n"
        let message = decodeError(text)
        #expect(message?.contains("groups #1 > rules #1") == true)
    }

    @Test("a group with no rules of its own is fine when another rule exists")
    func emptyGroupAllowed() throws {
        let document = try SmartPlaylistTOML.decode(
            oneRule("title", "equals", "\"x\"") + "[[groups]]\nmatch = \"any\"\n",
            fallbackName: "x"
        )
        #expect(document.criteria.groups.count == 1)
    }
}

@MainActor
@Suite("Playlist export file names")
struct PlaylistExportFileTests {
    private func smart(_ name: String) -> Playlist {
        Playlist(
            name: name,
            criteria: SmartPlaylistCriteria(rules: [.init(field: "title", condition: .contains, value: "x")]),
            isUserEditable: true
        )
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("aelita-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("smart playlists get .toml, others .m3u, and clashing names are numbered")
    func names() {
        let manager = PlaylistManager()
        let playlists = [smart("Mix"), Playlist(name: "Mix"), smart("MIX"), Playlist(name: "Other")]
        #expect(manager.exportFileNames(for: playlists, smartFormat: .rules) == ["Mix.toml", "Mix.m3u", "MIX 2.toml", "Other.m3u"])
        #expect(manager.exportFileNames(for: playlists, smartFormat: .songs) == ["Mix.m3u", "Mix 2.m3u", "MIX 3.m3u", "Other.m3u"])
    }

    @Test("keeping both leaves the existing file and numbers the new one")
    func keepBoth() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let existing = directory.appendingPathComponent("Mix.toml")
        try "precious".write(to: existing, atomically: true, encoding: .utf8)

        let manager = PlaylistManager()
        let result = await manager.exportPlaylists([smart("Mix")], to: directory, conflictPolicy: .keepBoth)

        #expect(result.successful == 1)
        #expect(try String(contentsOf: existing, encoding: .utf8) == "precious")
        let written = try String(contentsOf: directory.appendingPathComponent("Mix 2.toml"), encoding: .utf8)
        #expect(written.hasPrefix("# Aelita smart playlist"))
    }

    @Test("replacing overwrites the existing file")
    func replace() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let existing = directory.appendingPathComponent("Mix.toml")
        try "old".write(to: existing, atomically: true, encoding: .utf8)

        let manager = PlaylistManager()
        let result = await manager.exportPlaylists([smart("Mix")], to: directory, conflictPolicy: .replace)

        #expect(result.successful == 1)
        #expect(try String(contentsOf: existing, encoding: .utf8).hasPrefix("# Aelita smart playlist"))
    }

    @Test("two playlists with the same name never overwrite each other, even when replacing")
    func sameNameInOneBatch() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let manager = PlaylistManager()
        _ = await manager.exportPlaylists([smart("Mix"), smart("Mix")], to: directory, conflictPolicy: .replace)

        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        #expect(files == ["Mix 2.toml", "Mix.toml"])
    }
}
