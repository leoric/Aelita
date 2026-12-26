//
// TTMLParser
//
// Parses TTML lyrics (Apple Music / AMLL flavor): line or word timing, translations,
// romanization and background vocals. Format: https://amll.dev/en/guides/lyric/ttml
//
// Not rendered: duet singers (`ttm:agent`), song sections and ruby text. Ruby base
// text is kept, timed by its ruby text.
//

import Foundation

enum TTMLParser {
    /// Whether a lyrics string (embedded or downloaded) is a TTML document.
    static func isTTML(_ text: String) -> Bool {
        let start = cleaned(text).prefix(500)
        return (start.hasPrefix("<?xml") || start.hasPrefix("<tt")) && start.contains("<tt")
    }

    /// The lyric lines sorted by start time, or an empty array for an invalid document.
    static func parse(_ text: String) -> [LyricLine] {
        var document = cleaned(text)
        // The string is already decoded, so a declared encoding no longer applies.
        if document.hasPrefix("<?xml"), let end = document.range(of: "?>") {
            document.removeSubrange(document.startIndex..<end.upperBound)
        }
        let parser = XMLParser(data: Data(document.utf8))
        let delegate = TTMLDocument()
        parser.delegate = delegate
        guard parser.parse() else { return [] }
        return delegate.lines
    }

    /// `HH:MM:SS.fff`, `MM:SS.fff`, `12.3s`, `250ms` or bare seconds.
    static func seconds(from string: String?) -> TimeInterval? {
        guard let value = string?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if value.hasSuffix("ms") { return Double(value.dropLast(2)).map { $0 / 1000 } }
        if value.hasSuffix("s") { return Double(value.dropLast()) }

        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 3 else { return nil }
        var total = 0.0
        for part in parts {
            guard let number = Double(part) else { return nil }
            total = total * 60 + number
        }
        return total
    }

    private static func cleaned(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
    }
}

// MARK: - XML Delegate

private final class TTMLDocument: NSObject, XMLParserDelegate {
    private enum Kind {
        case paragraph, word, translation, romanization, background
        case rubyContainer, rubyTextContainer, rubyText, other
    }

    private struct Frame {
        let kind: Kind
        var begin: TimeInterval?
        var end: TimeInterval?
        var text = ""
    }

    /// Main or background vocal of the paragraph being read.
    private struct Voice {
        var words: [LyricWord] = []
        /// Untimed text seen before the first word; all of the text for line timing.
        var prefix = ""

        mutating func addLooseText(_ text: String) {
            if let last = words.indices.last {
                words[last].text += text
            } else {
                prefix += text
            }
        }

        mutating func addWord(_ text: String, begin: TimeInterval, end: TimeInterval) {
            words.append(LyricWord(text: prefix + text, startTime: begin, endTime: end))
            prefix = ""
        }

        /// Words with the outer whitespace removed, so that joined they equal `text`.
        var trimmedWords: [LyricWord] {
            var result = words
            if let first = result.indices.first {
                result[first].text = String(result[first].text.drop { $0.isWhitespace })
            }
            if let last = result.indices.last {
                while result[last].text.last?.isWhitespace == true { result[last].text.removeLast() }
            }
            return result
        }

        var text: String {
            words.isEmpty
                ? prefix.trimmingCharacters(in: .whitespacesAndNewlines)
                : trimmedWords.map(\.text).joined()
        }
    }

    private var frames: [Frame] = []
    private var buffer = ""
    private var main = Voice()
    private var background = Voice()
    private var translation = ""
    private var romanization = ""
    private var key: String?

    private var parsed: [(line: LyricLine, key: String?)] = []

    // Translations and transliterations listed apart, in <iTunesMetadata>.
    private var sidecarKind: Kind?
    private var sidecarKey: String?
    private var sidecarText = ""
    private var sidecarTranslations: [String: String] = [:]
    private var sidecarRomanizations: [String: String] = [:]

    var lines: [LyricLine] {
        let resolved = parsed.map { entry -> LyricLine in
            var line = entry.line
            if let key = entry.key {
                line.translation = line.translation ?? sidecarTranslations[key]
                line.romanization = line.romanization ?? sidecarRomanizations[key]
            }
            return line
        }
        // Stable: lines that start together keep their written order.
        return resolved.enumerated()
            .sorted { ($0.element.startTime, $0.offset) < ($1.element.startTime, $1.offset) }
            .map(\.element)
    }

    // MARK: Elements

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes: [String: String] = [:]
    ) {
        flush()
        let name = localName(elementName)
        let begin = TTMLParser.seconds(from: attributes["begin"])
        var end = TTMLParser.seconds(from: attributes["end"])
        if end == nil, let begin, let duration = TTMLParser.seconds(from: attributes["dur"]) {
            end = begin + duration
        }

        if name == "p" {
            frames = [Frame(kind: .paragraph, begin: begin, end: end)]
            main = Voice()
            background = Voice()
            translation = ""
            romanization = ""
            key = attributes["itunes:key"]
        } else if !frames.isEmpty {
            if name == "br" { buffer = " " }
            let kind = name == "span" ? spanKind(attributes, isTimed: begin != nil) : .other
            frames.append(Frame(kind: kind, begin: begin, end: end))
        } else if name == "translation" {
            sidecarKind = .translation
        } else if name == "transliteration" {
            sidecarKind = .romanization
        } else if name == "text", sidecarKind != nil {
            sidecarKey = attributes["for"]
            sidecarText = ""
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        flush()
        let name = localName(elementName)

        if !frames.isEmpty {
            let frame = frames.removeLast()
            close(frame)
        } else if name == "translation" || name == "transliteration" {
            sidecarKind = nil
        } else if name == "text", let key = sidecarKey {
            let text = sidecarText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                // With several languages, the first one listed wins.
                if sidecarKind == .translation, sidecarTranslations[key] == nil {
                    sidecarTranslations[key] = text
                } else if sidecarKind == .romanization, sidecarRomanizations[key] == nil {
                    sidecarRomanizations[key] = text
                }
            }
            sidecarKey = nil
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    // MARK: Helpers

    private func localName(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }

    private func spanKind(_ attributes: [String: String], isTimed: Bool) -> Kind {
        switch attributes["ttm:role"] {
        case "x-translation": return .translation
        case "x-roman": return .romanization
        case "x-bg": return .background
        default: break
        }
        switch attributes["tts:ruby"] {
        case "container": return .rubyContainer
        case "textContainer": return .rubyTextContainer
        case "text": return .rubyText
        case "base": return .other
        default: return isTimed ? .word : .other
        }
    }

    private var isInBackground: Bool {
        frames.contains { $0.kind == .background }
    }

    private func addLooseText(_ text: String) {
        if isInBackground {
            background.addLooseText(text)
        } else {
            main.addLooseText(text)
        }
    }

    /// Routes the characters collected since the last tag.
    private func flush() {
        guard !buffer.isEmpty else { return }
        var text = buffer
        buffer = ""

        if sidecarKey != nil {
            sidecarText += text
            return
        }
        guard !frames.isEmpty else { return }

        // TTML keeps spaces between words, but line breaks are only file formatting.
        if text.contains(where: \.isNewline) {
            if text.allSatisfy(\.isWhitespace) { return }
            text = text.replacingOccurrences(of: "\\s*\\n\\s*", with: " ", options: .regularExpression)
        }

        if frames.contains(where: { $0.kind == .translation }) {
            if !isInBackground { translation += text }
        } else if frames.contains(where: { $0.kind == .romanization }) {
            if !isInBackground { romanization += text }
        } else if frames.contains(where: { $0.kind == .rubyTextContainer || $0.kind == .rubyText }) {
            return
        } else if let index = frames.lastIndex(where: { $0.kind == .word || $0.kind == .rubyContainer }) {
            frames[index].text += text
        } else {
            addLooseText(text)
        }
    }

    private func close(_ frame: Frame) {
        switch frame.kind {
        case .word, .rubyContainer:
            guard let begin = frame.begin else {
                addLooseText(frame.text)
                return
            }
            if isInBackground {
                background.addWord(frame.text, begin: begin, end: frame.end ?? begin)
            } else {
                main.addWord(frame.text, begin: begin, end: frame.end ?? begin)
            }
        case .rubyText:
            // Ruby text carries the timing of its base text.
            guard let begin = frame.begin,
                  let index = frames.lastIndex(where: { $0.kind == .rubyContainer }) else { return }
            frames[index].begin = min(frames[index].begin ?? begin, begin)
            frames[index].end = max(frames[index].end ?? begin, frame.end ?? begin)
        case .background:
            if background.words.isEmpty, let begin = frame.begin, !background.prefix.isEmpty {
                background.addWord("", begin: begin, end: frame.end ?? begin)
            }
        case .paragraph:
            finishParagraph(frame)
        case .translation, .romanization, .rubyTextContainer, .other:
            break
        }
    }

    private func finishParagraph(_ frame: Frame) {
        var voice = main
        var backing = background
        // A paragraph with only background vocals shows them as its text.
        if voice.text.isEmpty {
            voice = backing
            backing = Voice()
        }
        guard !voice.text.isEmpty else { return }

        var backingWords = backing.trimmedWords
        if backingWords.isEmpty, !backing.text.isEmpty {
            let start = frame.begin ?? 0
            backingWords = [LyricWord(text: backing.text, startTime: start, endTime: frame.end ?? start)]
        }
        // The smaller second row already marks these as background; drop the parentheses.
        if let first = backingWords.indices.first, let last = backingWords.indices.last {
            if let character = backingWords[first].text.first, "(（".contains(character) {
                backingWords[first].text.removeFirst()
            }
            if let character = backingWords[last].text.last, ")）".contains(character) {
                backingWords[last].text.removeLast()
            }
        }

        let words = voice.trimmedWords
        var line = LyricLine(
            text: voice.text,
            startTime: frame.begin ?? words.first?.startTime ?? 0,
            endTime: frame.end ?? words.last?.endTime
        )
        line.words = words.isEmpty ? nil : words
        line.background = backingWords.isEmpty ? nil : backingWords
        let translated = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        line.translation = translated.isEmpty ? nil : translated
        let romanized = romanization.trimmingCharacters(in: .whitespacesAndNewlines)
        line.romanization = romanized.isEmpty ? nil : romanized
        parsed.append((line, key))
    }
}
