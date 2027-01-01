//
// CueSheet
//
// Parser for CUE sheets, the track index that goes with a whole-disc rip.
//

import Foundation

struct CueSheet: Equatable {
    struct Track: Equatable {
        var number: Int
        /// The `FILE` that holds this track's `INDEX 01`.
        var fileName: String
        var startMs: Int
        var title: String?
        var performer: String?
        var songwriter: String?
        var isrc: String?
    }

    var title: String?
    var performer: String?
    var songwriter: String?
    var catalog: String?
    /// Disc-level `REM` values, keyed by upper-cased name (`DATE`, `GENRE`, `DISCNUMBER`, ...).
    var rem: [String: String] = [:]
    var tracks: [Track] = []

    static func parse(_ text: String) -> CueSheet {
        var sheet = CueSheet()
        var currentFile: String?
        var pending: PendingTrack?

        func finishTrack() {
            defer { pending = nil }
            guard let track = pending, track.isAudio else { return }
            // `INDEX 00` is the pregap; a track without `INDEX 01` is malformed but usable.
            guard let start = track.index01 ?? track.index00 else { return }
            sheet.tracks.append(Track(
                number: track.number, fileName: start.file, startMs: start.ms,
                title: track.title, performer: track.performer,
                songwriter: track.songwriter, isrc: track.isrc
            ))
        }

        for line in text.split(whereSeparator: \.isNewline) {
            let fields = tokens(in: String(line))
            guard let command = fields.first?.uppercased() else { continue }
            let value = fields.count > 1 ? fields[1] : ""

            switch command {
            case "FILE":
                // The last field is the type (WAVE, MP3, ...); unquoted names may hold spaces.
                currentFile = fields.count > 2 ? fields[1..<(fields.count - 1)].joined(separator: " ") : value
            case "TRACK":
                finishTrack()
                guard let number = Int(value) else { continue }
                pending = PendingTrack(number: number, isAudio: fields.count < 3 || fields[2].uppercased() == "AUDIO")
            case "INDEX":
                guard fields.count > 2, let index = Int(value), let file = currentFile,
                      let ms = milliseconds(fromTimestamp: fields[2]) else { continue }
                if index == 0 { pending?.index00 = (file, ms) }
                if index == 1 { pending?.index01 = (file, ms) }
            case "TITLE":
                let text = fields.dropFirst().joined(separator: " ").nonBlank
                if pending == nil { sheet.title = text } else { pending?.title = text }
            case "PERFORMER":
                let text = fields.dropFirst().joined(separator: " ").nonBlank
                if pending == nil { sheet.performer = text } else { pending?.performer = text }
            case "SONGWRITER":
                let text = fields.dropFirst().joined(separator: " ").nonBlank
                if pending == nil { sheet.songwriter = text } else { pending?.songwriter = text }
            case "ISRC":
                pending?.isrc = value.nonBlank
            case "CATALOG":
                sheet.catalog = value.nonBlank
            case "REM":
                guard pending == nil, fields.count > 2 else { continue }
                sheet.rem[value.uppercased()] = fields.dropFirst(2).joined(separator: " ")
            default:
                continue
            }
        }
        finishTrack()
        return sheet
    }

    /// `mm:ss:ff`, with 75 frames to a second. Minutes are not limited to two digits.
    static func milliseconds(fromTimestamp text: String) -> Int? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 3, let minutes = parts[0], let seconds = parts[1], let frames = parts[2],
              (0...100_000).contains(minutes), (0..<60).contains(seconds), (0..<75).contains(frames) else {
            return nil
        }
        return (minutes * 60 + seconds) * 1000 + (frames * 1000 + 37) / 75
    }

    // MARK: - Text encoding

    /// CUE files carry no encoding declaration and are often in a legacy code page.
    static func decode(_ data: Data) -> String? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(data: data.dropFirst(3), encoding: .utf8)
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        if let text = String(data: data, encoding: .utf8) { return text }

        // Japanese: only if it decodes cleanly and actually contains full-width kana.
        if let text = String(data: data, encoding: .shiftJIS),
           text.unicodeScalars.contains(where: { (0x3041...0x30FF).contains($0.value) }) {
            return text
        }
        // Cyrillic words are runs of high bytes; Western accents are mostly isolated ones.
        let bytes = [UInt8](data)
        var high = 0
        var adjacent = 0
        for (index, byte) in bytes.enumerated() where byte >= 0xC0 {
            high += 1
            if (index > 0 && bytes[index - 1] >= 0xC0) || (index + 1 < bytes.count && bytes[index + 1] >= 0xC0) {
                adjacent += 1
            }
        }
        let guess: String.Encoding = adjacent * 2 > high ? .windowsCP1251 : .windowsCP1252
        return String(data: data, encoding: guess) ?? String(data: data, encoding: .isoLatin1)
    }

    // MARK: - Private

    private struct PendingTrack {
        let number: Int
        let isAudio: Bool
        var index00: (file: String, ms: Int)?
        var index01: (file: String, ms: Int)?
        var title: String?
        var performer: String?
        var songwriter: String?
        var isrc: String?
    }

    /// Splits on whitespace, keeping quoted strings together.
    private static func tokens(in line: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quoted = false
        var started = false
        for character in line {
            if character == "\"" {
                quoted.toggle()
                started = true
            } else if character.isWhitespace && !quoted {
                if started { tokens.append(current) }
                current = ""
                started = false
            } else {
                current.append(character)
                started = true
            }
        }
        if started { tokens.append(current) }
        return tokens
    }
}

private extension String {
    var nonBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
