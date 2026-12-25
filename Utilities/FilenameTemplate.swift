import Foundation

/// A foobar2000-style template that turns a track's tags into a library-relative path.
///
/// Syntax:
/// - `%tag%` is replaced by the tag's value (empty when the track has none).
/// - `[ ... ]` is a conditional section. It is dropped when a `%tag%` that sits directly
///   inside it (not inside a nested section) is missing. Nested sections decide on their own,
///   so `[[%discnumber%-]%tracknumber% ]%title%` gives `%title%` without a track number,
///   `%tracknumber% %title%` without a disc number and `%discnumber%-%tracknumber% %title%`
///   with both.
/// - `$function(arg,...)` calls one of `Function` (`$if`, `$or`, `$stricmp`, ...).
/// - `/` separates folders.
struct FilenameTemplate: Equatable {
    /// The template the consolidation uses until the user changes it.
    static let defaultSource = """
        $if($or(%compilation%,$stricmp(%album artist%,Various Artists),$stricmp(%album artist%,Compilations)),\
        Compilations,%album artist%)/[%year% ]%album%/[[%discnumber%.]%tracknumber% ]%title%
        """

    /// Tags a template can reference, for the legend in the editor.
    static let legend: [(tag: String, meaning: String)] = [
        ("%title%", String(localized: "Track title")),
        ("%artist%", String(localized: "Track artist")),
        ("%album artist%", String(localized: "Album artist (the track artist when not set)")),
        ("%album%", String(localized: "Album")),
        ("%year%", String(localized: "Year")),
        ("%date%", String(localized: "Release date (the year when not set)")),
        ("%genre%", String(localized: "Genre")),
        ("%composer%", String(localized: "Composer")),
        ("%tracknumber%", String(localized: "Track number, at least two digits")),
        ("%totaltracks%", String(localized: "Number of tracks on the album")),
        ("%discnumber%", String(localized: "Disc number")),
        ("%totaldiscs%", String(localized: "Number of discs")),
        ("%compilation%", String(localized: "Set for compilations")),
        ("%bpm%", String(localized: "Beats per minute")),
        ("%filename%", String(localized: "Current file name, without extension"))
    ]

    /// The syntax elements, for the legend in the editor.
    static let syntaxLegend: [(syntax: String, meaning: String)] = [
        ("[ ... ]", String(localized: "Only shown when every tag directly inside it is set")),
        ("/", String(localized: "Starts a subfolder")),
        ("$if(cond,then,else)", String(localized: "then when cond is set or true, otherwise else")),
        ("$if2(a,else)", String(localized: "a when it is set, otherwise else")),
        ("$or(a,b) $and(a,b) $not(a)", String(localized: "Combine conditions")),
        ("$stricmp(a,b) $strcmp(a,b)", String(localized: "Compare ignoring case / exactly")),
        ("$upper(a) $lower(a) $left(a,n)", String(localized: "Change case / keep the first n characters")),
        ("$num(a,n)", String(localized: "Pad the number a with zeros to n digits"))
    ]

    // MARK: - Syntax tree

    indirect enum Node: Equatable {
        case text(String)
        case field(String)
        case section([Node])
        case function(Function, [[Node]])
    }

    enum Function: String, CaseIterable {
        case `if`, if2, or, and, not, stricmp, strcmp, upper, lower, left, num

        /// How many arguments the function takes.
        var arity: ClosedRange<Int> {
            switch self {
            case .if: return 2...3
            case .if2, .stricmp, .strcmp, .left, .num: return 2...2
            case .or, .and: return 1...Int.max
            case .not, .upper, .lower: return 1...1
            }
        }
    }

    struct ParseError: Error, LocalizedError, Equatable {
        let message: String

        var errorDescription: String? { message }
    }

    let source: String
    private let nodes: [Node]

    init(_ source: String) throws {
        self.source = source
        var parser = Parser(characters: Array(source))
        nodes = try parser.parseDocument()
    }

    // MARK: - Rendering

    /// The path for a track relative to its library folder, including the extension of
    /// `originalURL`. Folders and the file name are made safe for the filesystem.
    func relativePath(tags: [String: String], originalURL: URL) -> String {
        // Values are cleaned before the template sees them, so a `/` in a title can't add a folder.
        let safeTags = tags.mapValues(Self.cleanedComponent)
        let rendered = Self.evaluate(nodes) { name in
            guard let value = safeTags[name], !value.isEmpty else { return nil }
            return value
        }.text

        let extensionName = originalURL.pathExtension
        let suffix = extensionName.isEmpty ? "" : "." + extensionName
        var parts = rendered.split(separator: "/", omittingEmptySubsequences: false)
            .map { Self.cleanedComponent(String($0)) }

        if parts.last?.isEmpty ?? true {
            parts[parts.count - 1] = originalURL.deletingPathExtension().lastPathComponent
        }
        let lastIndex = parts.count - 1
        for index in parts.indices {
            if parts[index].isEmpty { parts[index] = String(localized: "Unknown") }
            let reserved = index == lastIndex ? suffix.utf8.count : 0
            parts[index] = Self.truncated(parts[index], toBytes: 255 - reserved)
        }
        parts[lastIndex] += suffix
        return parts.joined(separator: "/")
    }

    /// Characters that are invalid on some common filesystems become `_`; names can't start
    /// with a dot (hidden files, `..`) or end with a dot or space.
    static func cleanedComponent(_ value: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        var cleaned = value.components(separatedBy: invalid).joined(separator: "_")
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        while let last = cleaned.last, last == "." || last == " " { cleaned.removeLast() }
        return cleaned
    }

    private static func truncated(_ value: String, toBytes limit: Int) -> String {
        var result = value
        while result.utf8.count > limit, !result.isEmpty { result.removeLast() }
        return result
    }

    // MARK: - Evaluation

    /// `ok` is false when a tag was missing or a condition was false. A section is dropped
    /// when its own `ok` is false.
    struct Value: Equatable {
        var text: String
        var ok: Bool

        static let missing = Value(text: "", ok: false)
    }

    static func evaluate(_ nodes: [Node], lookup: (String) -> String?) -> Value {
        var text = ""
        var ok = true
        for node in nodes {
            switch node {
            case .text(let literal):
                text += literal
            case .field(let name):
                if let value = lookup(name) {
                    text += value
                } else {
                    ok = false
                }
            case .section(let inner):
                let value = evaluate(inner, lookup: lookup)
                if value.ok { text += value.text }
            case .function(let function, let arguments):
                let value = call(function, arguments, lookup: lookup)
                text += value.text
                if !value.ok { ok = false }
            }
        }
        return Value(text: text, ok: ok)
    }

    private static func call(_ function: Function, _ arguments: [[Node]], lookup: (String) -> String?) -> Value {
        func value(_ index: Int) -> Value { evaluate(arguments[index], lookup: lookup) }
        func truth(_ isTrue: Bool) -> Value { Value(text: isTrue ? "1" : "", ok: isTrue) }

        switch function {
        case .if:
            if value(0).ok { return value(1) }
            return arguments.count > 2 ? value(2) : .missing
        case .if2:
            let first = value(0)
            return first.ok ? first : value(1)
        case .or:
            return truth(arguments.indices.contains { value($0).ok })
        case .and:
            return truth(arguments.indices.allSatisfy { value($0).ok })
        case .not:
            return truth(!value(0).ok)
        case .stricmp:
            return truth(value(0).text.caseInsensitiveCompare(value(1).text) == .orderedSame)
        case .strcmp:
            return truth(value(0).text == value(1).text)
        case .upper:
            let argument = value(0)
            return Value(text: argument.text.uppercased(), ok: argument.ok)
        case .lower:
            let argument = value(0)
            return Value(text: argument.text.lowercased(), ok: argument.ok)
        case .left:
            let argument = value(0)
            let count = Int(value(1).text.trimmingCharacters(in: .whitespaces)) ?? 0
            return Value(text: String(argument.text.prefix(max(0, count))), ok: argument.ok)
        case .num:
            let argument = value(0)
            let width = Int(value(1).text.trimmingCharacters(in: .whitespaces)) ?? 0
            guard let number = Int(argument.text) else { return argument }
            let digits = String(number)
            let padded = String(repeating: "0", count: max(0, width - digits.count)) + digits
            return Value(text: padded, ok: argument.ok)
        }
    }

    // MARK: - Parsing

    private struct Parser {
        let characters: [Character]
        var position = 0

        init(characters: [Character]) {
            self.characters = characters
        }

        mutating func parseDocument() throws -> [Node] {
            let nodes = try parseSequence(stopAt: [])
            if position < characters.count {
                // Only an unmatched `]` can stop a top-level sequence.
                throw ParseError(message: String(localized: "Unexpected ] without a matching ["))
            }
            return nodes
        }

        private mutating func parseSequence(stopAt terminators: Set<Character>) throws -> [Node] {
            var nodes: [Node] = []
            var literal = ""

            func flush() {
                if !literal.isEmpty {
                    nodes.append(.text(literal))
                    literal = ""
                }
            }

            while position < characters.count {
                let character = characters[position]
                if terminators.contains(character) || (character == "]" && terminators.isEmpty) {
                    break
                }
                switch character {
                case "[":
                    flush()
                    position += 1
                    let inner = try parseSequence(stopAt: ["]"])
                    guard position < characters.count, characters[position] == "]" else {
                        throw ParseError(message: String(localized: "Missing ] to close a ["))
                    }
                    position += 1
                    nodes.append(.section(inner))
                case "%":
                    flush()
                    position += 1
                    var name = ""
                    while position < characters.count, characters[position] != "%" {
                        name.append(characters[position])
                        position += 1
                    }
                    guard position < characters.count else {
                        throw ParseError(message: String(localized: "Missing % to close a tag name"))
                    }
                    position += 1
                    if name.isEmpty {
                        literal.append("%")
                    } else {
                        nodes.append(.field(name.trimmingCharacters(in: .whitespaces).lowercased()))
                    }
                case "$":
                    flush()
                    position += 1
                    nodes.append(try parseFunction())
                default:
                    literal.append(character)
                    position += 1
                }
            }
            flush()
            return nodes
        }

        private mutating func parseFunction() throws -> Node {
            var name = ""
            while position < characters.count, characters[position].isLetter || characters[position].isNumber {
                name.append(characters[position])
                position += 1
            }
            guard let function = Function(rawValue: name.lowercased()) else {
                throw ParseError(message: String(localized: "Unknown function $\(name)"))
            }
            guard position < characters.count, characters[position] == "(" else {
                throw ParseError(message: String(localized: "Expected ( after $\(name)"))
            }
            position += 1

            var arguments: [[Node]] = []
            while true {
                arguments.append(try parseSequence(stopAt: [",", ")"]))
                guard position < characters.count else {
                    throw ParseError(message: String(localized: "Missing ) to close $\(name)("))
                }
                let terminator = characters[position]
                position += 1
                if terminator == ")" { break }
            }

            guard function.arity.contains(arguments.count) else {
                throw ParseError(message: String(localized: "Wrong number of arguments for $\(name)"))
            }
            return .function(function, arguments)
        }
    }
}

// MARK: - Tags

/// The tag values of a track that a `FilenameTemplate` can reference.
struct FilenameTagValues: Equatable {
    var title: String?
    var artist: String?
    var album: String?
    var albumArtist: String?
    var composer: String?
    var genre: String?
    var year: String?
    var releaseDate: String?
    var trackNumber: Int?
    var totalTracks: Int?
    var discNumber: Int?
    var totalDiscs: Int?
    var bpm: Int?
    var compilation = false

    /// Values keyed by lowercase tag name. Tags the track doesn't have are left out. The
    /// library stores "Unknown Artist" and the like for missing tags; those count as missing.
    func lookup(fileStem: String) -> [String: String] {
        func text(_ value: String?, placeholder: LibraryFilterType? = nil) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
                  trimmed != placeholder?.unknownPlaceholder else { return nil }
            return trimmed
        }
        func number(_ value: Int?) -> String? {
            guard let value, value > 0 else { return nil }
            return String(value)
        }

        let artistText = text(artist, placeholder: .artists)
        let albumArtistText = text(albumArtist, placeholder: .albumArtists) ?? artistText
        let yearText = text(year, placeholder: .years)

        var values: [String: String?] = [
            "title": text(title),
            "artist": artistText,
            "album": text(album, placeholder: .albums),
            "album artist": albumArtistText,
            "albumartist": albumArtistText,
            "composer": text(composer, placeholder: .composers),
            "genre": text(genre, placeholder: .genres),
            "year": yearText,
            "date": text(releaseDate) ?? yearText,
            "totaltracks": number(totalTracks),
            "discnumber": number(discNumber),
            "totaldiscs": number(totalDiscs),
            "bpm": number(bpm),
            "compilation": compilation ? "1" : nil,
            "filename": text(fileStem)
        ]
        if let trackNumber, trackNumber > 0 {
            values["tracknumber"] = String(format: "%02d", trackNumber)
        }
        return values.compactMapValues { $0 }
    }
}

// MARK: - Albums

/// What all tracks of one album should agree on, so that a few odd tags can't split it.
struct AlbumConsensus: Equatable {
    var album: String
    var albumArtist: String?
    var year: String?

    func apply(to tags: inout [String: String]) {
        tags["album"] = album
        if let albumArtist {
            tags["album artist"] = albumArtist
            tags["albumartist"] = albumArtist
        }
        if let year { tags["year"] = year }
    }
}

extension FilenameTagValues {
    /// Identifies the album a track belongs to, ignoring letter case, or nil without an album tag.
    var albumKey: String? {
        let tags = lookup(fileStem: "")
        guard let album = tags["album"] else { return nil }
        return "\(tags["album artist"]?.lowercased() ?? "")|\(album.lowercased())"
    }

    /// For each album, the spelling of its title and album artist and the year most of its tracks
    /// carry (the first alphabetically, then the earliest year, on a tie). Tracks tagged
    /// "Heart of Steel" and "Heart Of Steel", or only some of them with a year, would otherwise be
    /// filed in different folders.
    static func albumConsensus(of tracks: [FilenameTagValues]) -> [String: AlbumConsensus] {
        struct Votes {
            var albums: [String: Int] = [:]
            var albumArtists: [String: Int] = [:]
            var years: [String: Int] = [:]
        }
        var votes: [String: Votes] = [:]
        for track in tracks {
            let tags = track.lookup(fileStem: "")
            guard let key = track.albumKey, let album = tags["album"] else { continue }
            votes[key, default: Votes()].albums[album, default: 0] += 1
            if let artist = tags["album artist"] { votes[key, default: Votes()].albumArtists[artist, default: 0] += 1 }
            if let year = tags["year"] { votes[key, default: Votes()].years[year, default: 0] += 1 }
        }

        func winner(_ counts: [String: Int]) -> String? {
            counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
        }
        return votes.compactMapValues { vote in
            guard let album = winner(vote.albums) else { return nil }
            return AlbumConsensus(album: album, albumArtist: winner(vote.albumArtists), year: winner(vote.years))
        }
    }
}
