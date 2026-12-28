import Foundation
import GRDB

enum LyricsLoader {
    /// Load structured lyrics for a track
    /// - Parameters:
    ///   - track: The track to load lyrics for
    ///   - dbQueue: Database queue for fetching embedded lyrics
    ///   - databaseManager: Database manager for online lyrics storage (optional)
    ///   - preferred: A source chosen by the user, used if it still yields lyrics
    /// - Returns: Tuple containing parsed lyrics lines and source type
    static func loadLyrics(
        for track: Track,
        using dbQueue: any DatabaseWriter,
        databaseManager: DatabaseManager? = nil,
        preferred: LyricsSource? = nil
    ) async throws -> (lyrics: [LyricLine], source: LyricsSource, fullTrack: FullTrack?) {
        var lines: [LyricLine]?
        var source: LyricsSource = .none
        
        let fullTrack = try? await track.fullTrack(using: dbQueue)

        // The chosen source first, then local files, then lyrics stored with the track.
        let order = (preferred.map { [$0] } ?? []) + LyricsSource.local
        for candidate in order {
            if let found = localLyrics(candidate, for: track, fullTrack: fullTrack) {
                lines = found
                source = candidate
                break
            }
        }

        // 3. Online lyrics
        if lines == nil,
           let fullTrack = fullTrack,
           let databaseManager = databaseManager,
           let onlineText = await LyricsManager.shared.fetchLyrics(for: fullTrack, using: databaseManager) {
            lines = parseAnyLyrics(onlineText)
            source = .online
        }

        try Task.checkCancellation()
        
        // Fallback to empty array
        return (lines ?? [], source, fullTrack)
    }
    
    // MARK: - Local sources

    /// The local sources that yield lyrics for a track, in order of preference.
    static func localSources(for track: Track, fullTrack: FullTrack?) -> [LyricsSource] {
        LyricsSource.local.filter { localLyrics($0, for: track, fullTrack: fullTrack) != nil }
    }

    /// The lines from one local source, or nil when it has none.
    private static func localLyrics(_ source: LyricsSource, for track: Track, fullTrack: FullTrack?) -> [LyricLine]? {
        let fileExtension: String
        let parse: (String) -> [LyricLine]

        switch source {
        case .ttml: (fileExtension, parse) = ("ttml", TTMLParser.parse)
        case .lrc: (fileExtension, parse) = ("lrc", { LyricLine.parseLRC(from: $0) })
        case .srt: (fileExtension, parse) = ("srt", { LyricLine.parseSRT(from: $0) })
        case .embedded:
            guard let text = fullTrack?.extendedMetadata?.lyrics, !text.isEmpty else { return nil }
            return parseAnyLyrics(text)
        case .online, .none:
            return nil
        }

        let url = track.url.deletingPathExtension().appendingPathExtension(fileExtension)
        guard FileManager.default.fileExists(atPath: url.path),
              let content = loadFileWithEncodingDetection(url),
              !content.isEmpty else {
            return nil
        }
        let parsed = parse(content)
        return parsed.isEmpty ? nil : parsed
    }

    // MARK: - Helpers

    /// Try to parse as LRC first, then fallback to plain text lines
    private static func parseAnyLyrics(_ raw: String) -> [LyricLine] {
        if TTMLParser.isTTML(raw) {
            return TTMLParser.parse(raw)
        }

        // Attempt LRC parsing (covers embedded/online that already have timestamps)
        let lrcResult = LyricLine.parseLRC(from: raw)
        if !lrcResult.isEmpty {
            return lrcResult
        }
        
        // Plain text: pair alternating original/translation scripts when the file
        // clearly follows a bilingual pattern, otherwise keep one line per row.
        return LyricLine.parsePlainText(from: raw)
    }
    
    private static func utf16Encoding(of data: Data) -> String.Encoding? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return .utf16
        }
        guard data.contains(0) else { return nil }
        let zeros = data.enumerated().filter { $0.element == 0 }
        let oddZeros = zeros.filter { !$0.offset.isMultiple(of: 2) }.count
        return oddZeros * 2 >= zeros.count ? .utf16LittleEndian : .utf16BigEndian
    }

    /// Load file content with automatic encoding detection, trying precise and
    /// multi-byte encodings first and Western single-byte catch-alls last.
    private static func loadFileWithEncodingDetection(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        
        // UTF-16 decodes almost any even number of bytes, so it is only used for data that
        // shows it: a byte order mark, or the zero bytes that its digits and brackets leave.
        if let encoding = utf16Encoding(of: data),
           let content = String(data: data, encoding: encoding) {
            return content
        }

        // 1. Try the self-validating and multi-byte encodings next. These reject byte
        // sequences that are invalid for them, so a wrong guess mostly fails through.
        let builtInEncodings: [String.Encoding] = [
            .utf8,                   // Most common and self-validating, so try first
            .shiftJIS,               // Japanese (multi-byte, rejects invalid sequences)
            .japaneseEUC,
        ]
        for enc in builtInEncodings {
            if let content = String(data: data, encoding: enc) {
                return content
            }
        }

        // 2. Try additional multi-byte encodings via IANA charset names (EUC-KR, GBK, etc.).
        // These must precede the Western single-byte catch-alls below, otherwise those
        // catch-alls (which accept any byte) would win and CJK files would mojibake.
        let ianaNames = [
            "EUC-KR",   // Korean
            "GBK",      // Simplified Chinese
            "BIG5",     // Traditional Chinese
            "ISO-2022-JP",
        ]
        for name in ianaNames {
            let cfEnc = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            guard cfEnc != kCFStringEncodingInvalidId else { continue }
            let nsEnc = CFStringConvertEncodingToNSStringEncoding(cfEnc)
            if let content = String(data: data, encoding: String.Encoding(rawValue: nsEnc)) {
                return content
            }
        }

        // 3. Western single-byte catch-alls LAST: they decode almost any byte sequence,
        // so they are the last resort once every precise encoding above has failed.
        let fallbackEncodings: [String.Encoding] = [.isoLatin1, .windowsCP1252]
        for enc in fallbackEncodings {
            if let content = String(data: data, encoding: enc) {
                return content
            }
        }

        return nil
    }
}

enum LyricsSource {
    case ttml
    case lrc
    case srt
    case embedded
    case online
    case none

    /// Sources read from this Mac, best first: TTML carries the most detail.
    static let local: [LyricsSource] = [.ttml, .lrc, .srt, .embedded]
}
