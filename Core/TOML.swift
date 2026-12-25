//
// TOML
//
// A small TOML reader for Aelita's own files (currently smart playlist exports). It
// covers what those files need and rejects the rest with a clear error instead of
// guessing:
//   - comments, `key = value` pairs, dotted and quoted keys
//   - `[table]` and `[[array of tables]]` headers, including dotted paths such as
//     `[[groups.rules]]`, which attach to the most recent element of `groups`
//   - basic ("...") and literal ('...') strings, integers, floats, booleans, and bare
//     `yyyy-MM-dd` dates (read as strings)
// Not supported: multi-line strings, inline arrays, inline tables, hex/octal integers,
// date-times. Aelita is not a general TOML consumer, so none of them are needed.
//

import Foundation

enum TOMLValue: Equatable {
    case string(String)
    case integer(Int)
    case double(Double)
    case bool(Bool)
    case array([TOMLValue])
    case table([String: TOMLValue])
}

struct TOMLParseError: Error, LocalizedError, Equatable {
    let line: Int
    let message: String

    var errorDescription: String? { "line \(line): \(message)" }
}

enum TOMLParser {
    /// Parse `text` into its root table.
    static func parse(_ text: String) throws -> [String: TOMLValue] {
        var source = text
        if source.hasPrefix("\u{FEFF}") { source.removeFirst() }
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")

        var root: [String: TOMLValue] = [:]
        var currentPath: [String] = []
        // Paths of `[table]` headers seen so far, to reject redefinitions.
        var definedTables: Set<String> = []
        let separator = "\u{1F}"

        for (offset, rawLine) in lines.enumerated() {
            let lineNumber = offset + 1
            var scanner = LineScanner(Array(rawLine), line: lineNumber)
            scanner.skipSpaces()
            guard let first = scanner.current, first != "#" else { continue }

            if first == "[" {
                let isArray = scanner.character(at: 1) == "["
                scanner.advance(isArray ? 2 : 1)
                let path = try scanner.parseKeyPath()
                scanner.skipSpaces()
                try scanner.expect("]")
                if isArray { try scanner.expect("]") }
                try scanner.expectEndOfLine()

                if isArray {
                    guard let name = path.last else { continue }
                    try withTable(&root, path: path.dropLast(), line: lineNumber) { parent in
                        switch parent[name] {
                        case nil:
                            parent[name] = .array([.table([:])])
                        case .array(var items)?:
                            let onlyTables = items.allSatisfy {
                                if case .table = $0 { return true }
                                return false
                            }
                            guard onlyTables else {
                                throw TOMLParseError(line: lineNumber, message: "'\(name)' is not an array of tables")
                            }
                            items.append(.table([:]))
                            parent[name] = .array(items)
                        default:
                            throw TOMLParseError(line: lineNumber, message: "'\(name)' is already defined as something else")
                        }
                    }
                    // A new array element starts with no `[table]` headers of its own.
                    let prefix = path.joined(separator: separator) + separator
                    definedTables = definedTables.filter { !$0.hasPrefix(prefix) }
                } else {
                    let identifier = path.joined(separator: separator)
                    guard definedTables.insert(identifier).inserted else {
                        throw TOMLParseError(line: lineNumber, message: "table [\(path.joined(separator: "."))] is defined twice")
                    }
                    try withTable(&root, path: path[...], line: lineNumber) { _ in }
                }
                currentPath = path
            } else {
                let keyPath = try scanner.parseKeyPath()
                scanner.skipSpaces()
                try scanner.expect("=")
                scanner.skipSpaces()
                let value = try scanner.parseValue()
                try scanner.expectEndOfLine()

                guard let leaf = keyPath.last else { continue }
                let parentPath = currentPath + keyPath.dropLast()
                try withTable(&root, path: parentPath[...], line: lineNumber) { table in
                    guard table[leaf] == nil else {
                        throw TOMLParseError(line: lineNumber, message: "key '\(leaf)' is defined twice")
                    }
                    table[leaf] = value
                }
            }
        }

        return root
    }

    /// Run `body` on the table at `path`, creating missing tables on the way. A path that
    /// runs through an array of tables continues in the array's last element.
    private static func withTable(
        _ table: inout [String: TOMLValue],
        path: ArraySlice<String>,
        line: Int,
        body: (inout [String: TOMLValue]) throws -> Void
    ) throws {
        guard let key = path.first else {
            try body(&table)
            return
        }
        let rest = path.dropFirst()

        switch table[key] {
        case nil:
            var child: [String: TOMLValue] = [:]
            try withTable(&child, path: rest, line: line, body: body)
            table[key] = .table(child)
        case .table(var child)?:
            try withTable(&child, path: rest, line: line, body: body)
            table[key] = .table(child)
        case .array(var items)?:
            guard case .table(var last)? = items.last else {
                throw TOMLParseError(line: line, message: "'\(key)' is not a table")
            }
            try withTable(&last, path: rest, line: line, body: body)
            items[items.count - 1] = .table(last)
            table[key] = .array(items)
        default:
            throw TOMLParseError(line: line, message: "'\(key)' is not a table")
        }
    }
}

// MARK: - Line scanner

private struct LineScanner {
    private let characters: [Character]
    private var position = 0
    let line: Int

    init(_ characters: [Character], line: Int) {
        self.characters = characters
        self.line = line
    }

    var current: Character? { character(at: 0) }

    func character(at offset: Int) -> Character? {
        let index = position + offset
        return index < characters.count ? characters[index] : nil
    }

    mutating func advance(_ count: Int = 1) {
        position = min(position + count, characters.count)
    }

    mutating func skipSpaces() {
        while let char = current, char == " " || char == "\t" { advance() }
    }

    private func fail(_ message: String) -> TOMLParseError {
        TOMLParseError(line: line, message: message)
    }

    mutating func expect(_ char: Character) throws {
        guard current == char else { throw fail("expected '\(char)'") }
        advance()
    }

    /// After a value or header only whitespace and a comment may follow.
    mutating func expectEndOfLine() throws {
        skipSpaces()
        if let char = current, char != "#" {
            throw fail("unexpected '\(char)'")
        }
    }

    // MARK: Keys

    /// One or more keys joined by dots, e.g. `groups.rules` or `"my key".sub`.
    mutating func parseKeyPath() throws -> [String] {
        var keys: [String] = []
        while true {
            skipSpaces()
            keys.append(try parseKey())
            skipSpaces()
            if current == "." {
                advance()
            } else {
                return keys
            }
        }
    }

    private mutating func parseKey() throws -> String {
        switch current {
        case "\""?: return try parseBasicString()
        case "'"?: return try parseLiteralString()
        default:
            var key = ""
            while let char = current, char.isASCII, char.isLetter || char.isNumber || char == "_" || char == "-" {
                key.append(char)
                advance()
            }
            guard !key.isEmpty else { throw fail("expected a key") }
            return key
        }
    }

    // MARK: Values

    mutating func parseValue() throws -> TOMLValue {
        guard let char = current else { throw fail("missing value") }
        switch char {
        case "\"": return .string(try parseBasicString())
        case "'": return .string(try parseLiteralString())
        case "[", "{": throw fail("inline arrays and tables are not supported")
        default: return try parseBareValue()
        }
    }

    private mutating func parseBareValue() throws -> TOMLValue {
        var token = ""
        while let char = current, !char.isWhitespace, char != "#" {
            token.append(char)
            advance()
        }
        if token == "true" { return .bool(true) }
        if token == "false" { return .bool(false) }
        // A calendar date such as 2024-01-31, kept as text for the caller to interpret.
        if token.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
            return .string(token)
        }
        let digits = token.replacingOccurrences(of: "_", with: "")
        if digits.range(of: #"^[+-]?\d+$"#, options: .regularExpression) != nil, let number = Int(digits) {
            return .integer(number)
        }
        if digits.range(of: #"^[+-]?\d+(\.\d+)?([eE][+-]?\d+)?$"#, options: .regularExpression) != nil,
           let number = Double(digits) {
            return .double(number)
        }
        throw fail(token.isEmpty ? "missing value" : "invalid value '\(token)'")
    }

    private mutating func parseBasicString() throws -> String {
        advance() // opening quote
        if current == "\"", character(at: 1) == "\"" {
            throw fail("multi-line strings are not supported")
        }
        var result = ""
        while true {
            guard let char = current else { throw fail("unterminated string") }
            advance()
            switch char {
            case "\"":
                return result
            case "\\":
                result.append(try parseEscape())
            default:
                if char.asciiValue.map({ $0 < 0x20 && $0 != 0x09 }) == true {
                    throw fail("control character in string")
                }
                result.append(char)
            }
        }
    }

    private mutating func parseEscape() throws -> Character {
        guard let char = current else { throw fail("unterminated string") }
        advance()
        switch char {
        case "b": return "\u{08}"
        case "t": return "\t"
        case "n": return "\n"
        case "f": return "\u{0C}"
        case "r": return "\r"
        case "\"": return "\""
        case "\\": return "\\"
        case "u": return try parseUnicodeEscape(length: 4)
        case "U": return try parseUnicodeEscape(length: 8)
        default: throw fail("invalid escape '\\\(char)'")
        }
    }

    private mutating func parseUnicodeEscape(length: Int) throws -> Character {
        var hex = ""
        for _ in 0..<length {
            guard let char = current, char.isHexDigit else { throw fail("invalid unicode escape") }
            hex.append(char)
            advance()
        }
        guard let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) else {
            throw fail("invalid unicode escape")
        }
        return Character(scalar)
    }

    private mutating func parseLiteralString() throws -> String {
        advance() // opening quote
        if current == "'", character(at: 1) == "'" {
            throw fail("multi-line strings are not supported")
        }
        var result = ""
        while let char = current {
            advance()
            if char == "'" { return result }
            result.append(char)
        }
        throw fail("unterminated string")
    }
}
