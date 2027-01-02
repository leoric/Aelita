//
// ID3v2TagWriter
//
// Minimal, dependency-free ID3v2.3 / ID3v2.4 tag writer for MP3 files.
//
// CrescendoKit (TagLib inside) is read-only from Aelita's point of view, so tag
// editing needs its own writer. This one deliberately does the least it can:
//   - only the frames named in a `TagEdit` are touched; every other frame (APIC, COMM,
//     TXXX, PRIV, POPM, USLT, ...) is carried over byte-for-byte
//   - the audio data, ID3v1 footer and APE tags are never read or modified
//   - the tag is rewritten in place when it still fits (existing padding is reused);
//     otherwise the file is rewritten through a temp file and swapped in atomically
//   - ID3v2.2 tags are rejected rather than converted
//   - every write returns a `TagSnapshot` of the frames it touched, so it can be undone
//

import Foundation

enum TagWriteError: LocalizedError {
    case unsupportedFormat(String)
    case unsupportedID3Version(UInt8)
    case corruptTag
    case io(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let ext):
            return String(localized: "Tag editing is not supported for .\(ext) files")
        case .unsupportedID3Version(let version):
            return String(localized: "ID3v2.\(Int(version)) tags are not supported")
        case .corruptTag:
            return String(localized: "The file's tag is damaged")
        case .io(let message):
            return message
        }
    }
}

/// A raw ID3v2 frame, kept exactly as stored (flags and payload).
struct ID3v2Frame {
    var id: String
    var flags: UInt16
    var data: [UInt8]
}

/// The original state of the frames a write touched; restoring it undoes that write.
struct TagSnapshot {
    var frames: [String: [ID3v2Frame]]
}

enum ID3v2TagWriter {
    /// Padding added when a tag has to grow and the file is rewritten.
    private static let growthPadding = 2048

    static func supports(url: URL) -> Bool {
        url.pathExtension.lowercased() == "mp3"
    }

    // MARK: - Public API

    /// Applies `edit` to the file at `url` and returns the original state of the frames it
    /// touched. Throws without modifying the file on failure.
    @discardableResult
    static func apply(_ edit: TagEdit, to url: URL) throws -> TagSnapshot {
        guard !edit.isEmpty else { return TagSnapshot(frames: [:]) }
        return try modify(url, touching: touchedFrameIDs(for: edit)) { frames, version in
            apply(edit, to: &frames, version: version)
        }
    }

    /// Writes rating (POPM), play count (PCNT and POPM), and the LAST_PLAYED and FAVORITE
    /// user text frames.
    static func applyStats(_ stats: TrackStats, to url: URL) throws {
        // A new ID3v2 tag holding only statistics would hide an ID3v1 tag from readers.
        if try hasOnlyID3v1(url) { return }

        try modify(url, touching: []) { frames, version in
            if let rating = stats.rating {
                setRating(rating, in: &frames)
            }
            if let count = stats.playCount {
                setPlayCount(count, in: &frames)
            }
            if let date = stats.lastPlayed {
                setUserText("LAST_PLAYED", TrackStats.string(from: date), in: &frames, version: version)
            }
            if let isFavorite = stats.isFavorite {
                setUserText("FAVORITE", isFavorite ? "1" : "0", in: &frames, version: version)
            }
        }
    }

    static func readStats(from url: URL) throws -> TrackStats {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let frames = try readExistingTag(from: handle).frames

        var stats = TrackStats()
        for frame in frames {
            if frame.id == "POPM", let terminator = frame.data.firstIndex(of: 0), terminator + 1 < frame.data.count {
                stats.rating = stats.rating ?? MetadataMapping.normalizedRating(fromRaw: Int(frame.data[terminator + 1]))
                let counter = counterValue(frame.data[(terminator + 2)...])
                if counter > 0 { stats.playCount = max(stats.playCount ?? 0, counter) }
            } else if frame.id == "PCNT" {
                stats.playCount = max(stats.playCount ?? 0, counterValue(frame.data[...]))
            } else if frame.id == "TXXX", let (name, value) = userText(frame.data) {
                if name == "LAST_PLAYED" { stats.lastPlayed = TrackStats.date(from: value) }
                if name == "FAVORITE" { stats.isFavorite = value == "1" }
            }
        }
        return stats
    }

    /// Writes the STARTTIME and STOPTIME user text frames, replacing any alias of them.
    static func applyTrim(_ trim: TrackTrim, to url: URL) throws {
        if try hasOnlyID3v1(url) { return }

        try modify(url, touching: []) { frames, version in
            frames.removeAll { isTrim($0) }
            setUserText("STARTTIME", trim.startMs.map(TrackTrim.tagValue) ?? "", in: &frames, version: version)
            setUserText("STOPTIME", trim.endMs.map(TrackTrim.tagValue) ?? "", in: &frames, version: version)
        }
    }

    static func readTrim(from url: URL) throws -> TrackTrim {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var tags: [String: [String]] = [:]
        for frame in try readExistingTag(from: handle).frames where frame.id == "TXXX" {
            if let (name, value) = userText(frame.data) { tags[name] = [value] }
        }
        return TrackTrim(tags: tags)
    }

    static func hasArtwork(at url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try readExistingTag(from: handle).frames.contains { $0.id == "APIC" }
    }

    static func applyArtwork(_ cover: CoverImage, to url: URL) throws {
        if try hasOnlyID3v1(url) {
            throw TagWriteError.io("Adding an ID3v2 tag would hide the file's ID3v1 tag")
        }

        try modify(url, touching: []) { frames, _ in
            frames.removeAll { frame in
                // Text encoding, MIME type, NUL, picture type.
                guard frame.id == "APIC", let end = frame.data.dropFirst().firstIndex(of: 0),
                      end + 1 < frame.data.count else { return false }
                return CoverImage.isReplaced(pictureType: Int(frame.data[end + 1]))
            }
            let data = [0x00] + Array("image/jpeg".utf8) + [0x00, 0x03, 0x00] + [UInt8](cover.data)
            frames.append(ID3v2Frame(id: "APIC", flags: 0, data: data))
        }
    }

    static func readReplayGain(from url: URL) throws -> ReplayGainFields {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return replayGainFields(in: try readExistingTag(from: handle).frames)
    }

    /// Writes the ReplayGain user text frames and the iTunNORM comment, where missing
    /// unless `overwrite`.
    static func applyReplayGain(_ tags: ReplayGainTags, to url: URL, overwrite: Bool = false) throws {
        if try hasOnlyID3v1(url) {
            throw TagWriteError.io("Adding an ID3v2 tag would hide the file's ID3v1 tag")
        }

        try modify(url, touching: []) { frames, version in
            let kept: ReplayGainFields = overwrite ? [] : replayGainFields(in: frames)
            for (field, name, value) in tags.replayGainValues where !kept.contains(field) {
                setUserText(name, value, in: &frames, version: version)
            }
            if !kept.contains(.soundCheck) {
                frames.removeAll { isSoundCheck($0) }
                let name = Array(ReplayGainTags.soundCheckName.utf8)
                let data = [0x00] + Array("eng".utf8) + name + [0x00] + Array(tags.soundCheck.utf8)
                frames.append(ID3v2Frame(id: "COMM", flags: 0, data: data))
            }
        }
    }

    private static func replayGainFields(in frames: [ID3v2Frame]) -> ReplayGainFields {
        let names = Set(frames.filter { $0.id == "TXXX" }.compactMap { userTextDescription($0.data)?.uppercased() })
        var fields: ReplayGainFields = []
        for (field, name) in ReplayGainTags.replayGainNames where names.contains(name) {
            fields.insert(field)
        }
        if frames.contains(where: { isSoundCheck($0) }) { fields.insert(.soundCheck) }
        return fields
    }

    /// A COMM frame is encoding, language, description, NUL, value. NULs and BOMs are
    /// skipped so that a UTF-16 description is recognised too.
    private static func isSoundCheck(_ frame: ID3v2Frame) -> Bool {
        frame.id == "COMM" && frame.data.dropFirst(4)
            .filter { $0 != 0 && $0 != 0xFF && $0 != 0xFE }
            .starts(with: Array(ReplayGainTags.soundCheckName.utf8))
    }

    private static func isTrim(_ frame: ID3v2Frame) -> Bool {
        guard frame.id == "TXXX", let name = userTextDescription(frame.data)?.uppercased() else { return false }
        return TrackTrim.allNames.contains(name)
    }

    private static func hasOnlyID3v1(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if try handle.read(upToCount: 3) == Data("ID3".utf8) { return false }
        let size = try handle.seekToEnd()
        guard size >= 128 else { return false }
        try handle.seek(toOffset: size - 128)
        return try handle.read(upToCount: 3) == Data("TAG".utf8)
    }

    private static func counterValue(_ bytes: ArraySlice<UInt8>) -> Int {
        bytes.reduce(0) { min(($0 << 8) | Int($1), Int(Int32.max)) }
    }

    private static func setPlayCount(_ count: Int, in frames: inout [ID3v2Frame]) {
        let counter = bigEndianEncode(min(max(count, 0), Int(Int32.max)))
        for index in frames.indices where frames[index].id == "POPM" {
            guard let terminator = frames[index].data.firstIndex(of: 0),
                  terminator + 1 < frames[index].data.count else { continue }
            frames[index].data = Array(frames[index].data[...(terminator + 1)]) + counter
        }
        frames.removeAll { $0.id == "PCNT" }
        frames.append(ID3v2Frame(id: "PCNT", flags: 0, data: counter))
    }

    /// Replaces (or removes, for an empty string) a TXXX frame. Both strings must be ASCII.
    private static func setUserText(_ name: String, _ value: String, in frames: inout [ID3v2Frame], version: UInt8) {
        frames.removeAll { $0.id == "TXXX" && userTextDescription($0.data)?.uppercased() == name }
        guard !value.isEmpty else { return }
        let encoding: UInt8 = version == 4 ? 0x03 : 0x00
        let data = [encoding] + Array(name.utf8) + [0x00] + Array(value.utf8)
        frames.append(ID3v2Frame(id: "TXXX", flags: 0, data: data))
    }

    private static func userText(_ data: [UInt8]) -> (name: String, value: String)? {
        guard let encodingByte = data.first else { return nil }
        let encodings: [String.Encoding] = [.isoLatin1, .utf16, .utf16BigEndian, .utf8]
        guard Int(encodingByte) < encodings.count,
              let text = String(bytes: data.dropFirst(), encoding: encodings[Int(encodingByte)]) else { return nil }
        let parts = text.split(separator: "\0").map { $0.replacingOccurrences(of: "\u{FEFF}", with: "") }
        guard parts.count >= 2 else { return nil }
        return (parts[0].uppercased(), parts[1])
    }

    /// Puts the frames captured in `snapshot` back, undoing the write that produced it.
    static func restore(_ snapshot: TagSnapshot, to url: URL) throws {
        guard !snapshot.frames.isEmpty else { return }
        try modify(url, touching: []) { frames, _ in
            func isStatistic(_ frame: ID3v2Frame) -> Bool {
                guard frame.id == "TXXX", let name = userTextDescription(frame.data)?.uppercased() else { return false }
                return name == "LAST_PLAYED" || name == "FAVORITE" || name.hasPrefix("REPLAYGAIN_")
            }
            // Statistics and trim times are not part of a tag edit, so undo leaves them alone.
            func isKept(_ frame: ID3v2Frame) -> Bool { isStatistic(frame) || isTrim(frame) }
            frames.removeAll { snapshot.frames.keys.contains($0.id) && !isKept($0) }
            frames.append(contentsOf: snapshot.frames.values.flatMap { $0 }.filter { !isKept($0) })
        }
    }

    // MARK: - Read-modify-write

    @discardableResult
    private static func modify(
        _ url: URL,
        touching ids: Set<String>,
        _ mutate: (inout [ID3v2Frame], UInt8) -> Void
    ) throws -> TagSnapshot {
        guard supports(url: url) else {
            throw TagWriteError.unsupportedFormat(url.pathExtension)
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forUpdating: url)
        } catch {
            throw TagWriteError.io(error.localizedDescription)
        }
        defer { try? handle.close() }

        do {
            let existing = try readExistingTag(from: handle)

            var snapshot = TagSnapshot(frames: [:])
            for id in ids {
                snapshot.frames[id] = existing.frames.filter { $0.id == id }
            }

            var frames = existing.frames
            mutate(&frames, existing.version)

            let body = serialize(frames, version: existing.version)
            let minimalTotal = 10 + body.count
            let region = existing.regionLength

            let total: Int
            let rewriteFile: Bool
            if region > 0, region >= minimalTotal {
                total = region           // fits: reuse the existing room as padding
                rewriteFile = false
            } else {
                total = minimalTotal + growthPadding
                rewriteFile = true
            }

            var tag = header(version: existing.version, tagSize: total - 10)
            tag += body
            tag += [UInt8](repeating: 0, count: total - tag.count)

            if rewriteFile {
                try AtomicFileRewriter.replaceHead(url: url, handle: handle, head: tag, oldHeadLength: region)
            } else {
                try handle.seek(toOffset: 0)
                try handle.write(contentsOf: Data(tag))
                try handle.synchronize()
            }
            return snapshot
        } catch let error as TagWriteError {
            throw error
        } catch {
            throw TagWriteError.io(error.localizedDescription)
        }
    }

    private static func touchedFrameIDs(for edit: TagEdit) -> Set<String> {
        var ids = Set<String>()
        if edit.title != nil { ids.insert("TIT2") }
        if edit.artist != nil { ids.insert("TPE1") }
        if edit.album != nil { ids.insert("TALB") }
        if edit.albumArtist != nil { ids.insert("TPE2") }
        if edit.composer != nil { ids.insert("TCOM") }
        if edit.genre != nil { ids.insert("TCON") }
        if edit.year != nil { ids.formUnion(["TYER", "TDRC"]) }
        if edit.trackNumber != nil || edit.trackTotal != nil { ids.insert("TRCK") }
        if edit.discNumber != nil || edit.discTotal != nil { ids.insert("TPOS") }
        if edit.compilation != nil { ids.formUnion(["TCMP", "TXXX"]) }
        return ids
    }

    // MARK: - Model

    private struct ExistingTag {
        var version: UInt8
        var frames: [ID3v2Frame]
        /// Bytes occupied at the start of the file by the old tag (header + body + padding + footer).
        /// Zero when the file has no ID3v2 tag.
        var regionLength: Int
    }

    // MARK: - Reading

    private static func readExistingTag(from handle: FileHandle) throws -> ExistingTag {
        try handle.seek(toOffset: 0)
        let head = [UInt8](try handle.read(upToCount: 10) ?? Data())

        guard head.count == 10, head[0] == 0x49, head[1] == 0x44, head[2] == 0x33 else {
            // No ID3v2 tag: start a new v2.3 tag (the most widely compatible flavour).
            return ExistingTag(version: 3, frames: [], regionLength: 0)
        }

        let major = head[3]
        let flags = head[5]
        guard major == 3 || major == 4 else {
            throw TagWriteError.unsupportedID3Version(major)
        }
        guard head[6..<10].allSatisfy({ $0 < 0x80 }) else { throw TagWriteError.corruptTag }

        let size = syncsafeDecode(head, at: 6)
        let hasFooter = major == 4 && (flags & 0x10) != 0
        let region = 10 + size + (hasFooter ? 10 : 0)

        try handle.seek(toOffset: 10)
        let body = [UInt8](try handle.read(upToCount: size) ?? Data())
        guard body.count == size else { throw TagWriteError.corruptTag }

        let frames = try parseFrames(body, version: major, headerFlags: flags)
        return ExistingTag(version: major, frames: frames, regionLength: region)
    }

    private static func parseFrames(_ body: [UInt8], version: UInt8, headerFlags: UInt8) throws -> [ID3v2Frame] {
        let unsyncAll = (headerFlags & 0x80) != 0
        var bytes = body
        if version == 3, unsyncAll {
            bytes = removeUnsynchronisation(bytes)
        }

        var pos = 0
        if (headerFlags & 0x40) != 0 {
            // Extended header: skipped and dropped on write (its CRC would be stale anyway).
            guard bytes.count >= 4 else { throw TagWriteError.corruptTag }
            pos = version == 3
                ? 4 + bigEndianDecode(bytes, at: 0)
                : syncsafeDecode(bytes, at: 0)
            guard pos <= bytes.count else { throw TagWriteError.corruptTag }
        }

        var frames: [ID3v2Frame] = []
        while pos + 10 <= bytes.count {
            let idBytes = Array(bytes[pos..<pos + 4])
            guard idBytes.allSatisfy({ ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39) }) else {
                break // padding (zeros) or garbage: end of frames
            }
            let size = version == 4
                ? syncsafeDecode(bytes, at: pos + 4)
                : bigEndianDecode(bytes, at: pos + 4)
            var flags = (UInt16(bytes[pos + 8]) << 8) | UInt16(bytes[pos + 9])
            let start = pos + 10
            let end = start + size
            guard size >= 0, end <= bytes.count else { break }

            var data = Array(bytes[start..<end])
            if version == 4 {
                if unsyncAll || (flags & 0x0002) != 0 {
                    data = removeUnsynchronisation(data)
                }
                flags &= ~UInt16(0x0002) // data is stored un-synchronised from here on
            }

            frames.append(ID3v2Frame(id: String(decoding: idBytes, as: UTF8.self), flags: flags, data: data))
            pos = end
        }
        return frames
    }

    // MARK: - Applying edits

    private static func apply(_ edit: TagEdit, to frames: inout [ID3v2Frame], version: UInt8) {
        setText("TIT2", edit.title, in: &frames, version: version)
        // v2.4 separates several values with NUL. v2.3 has no such list, so it keeps "A; B".
        let artist = edit.artist.map {
            MultiValueTag.split($0).joined(separator: version == 4 ? "\0" : "; ")
        }
        setText("TPE1", artist, in: &frames, version: version)
        setText("TALB", edit.album, in: &frames, version: version)
        setText("TPE2", edit.albumArtist, in: &frames, version: version)
        setText("TCOM", edit.composer, in: &frames, version: version)
        setText("TCON", edit.genre, in: &frames, version: version)

        if let year = edit.year {
            if year.isEmpty {
                frames.removeAll { $0.id == "TDRC" || $0.id == "TYER" }
            } else if version == 4 {
                setText("TDRC", year, in: &frames, version: version)
                frames.removeAll { $0.id == "TYER" }
            } else {
                let digits = String(year.prefix(4))
                let value = digits.count == 4 && digits.allSatisfy(\.isNumber) ? digits : year
                setText("TYER", value, in: &frames, version: version)
                frames.removeAll { $0.id == "TDRC" }
            }
        }

        setPair("TRCK", number: edit.trackNumber, total: edit.trackTotal, in: &frames, version: version)
        setPair("TPOS", number: edit.discNumber, total: edit.discTotal, in: &frames, version: version)

        if let compilation = edit.compilation {
            setCompilation(compilation, in: &frames, version: version)
        }
    }

    /// Replaces (or removes, for an empty string) a text frame. `nil` leaves it alone.
    /// The new frame takes the position of the first old one so frame order stays stable.
    private static func setText(_ id: String, _ value: String?, in frames: inout [ID3v2Frame], version: UInt8) {
        guard let value else { return }
        let firstIndex = frames.firstIndex { $0.id == id }
        frames.removeAll { $0.id == id }
        guard !value.isEmpty else { return }

        let frame = ID3v2Frame(id: id, flags: 0, data: encodeText(value, version: version))
        if let firstIndex {
            frames.insert(frame, at: min(firstIndex, frames.count))
        } else {
            frames.append(frame)
        }
    }

    /// Updates a "number/total" frame (TRCK, TPOS). A `nil` part keeps its old value, an empty
    /// string removes it; the frame disappears when neither part is left.
    private static func setPair(
        _ id: String,
        number: String?,
        total: String?,
        in frames: inout [ID3v2Frame],
        version: UInt8
    ) {
        guard number != nil || total != nil else { return }

        var oldNumber: String?
        var oldTotal: String?
        if let old = frames.first(where: { $0.id == id }), let text = decodeText(old.data) {
            let parts = text
                .split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if let first = parts.first, !first.isEmpty { oldNumber = first }
            if parts.count > 1, !parts[1].isEmpty { oldTotal = parts[1] }
        }

        func resolve(_ new: String?, old: String?) -> String? {
            guard let new else { return old }
            return new.isEmpty ? nil : new
        }
        let newNumber = resolve(number, old: oldNumber)
        let newTotal = resolve(total, old: oldTotal)

        let value: String
        switch (newNumber, newTotal) {
        case let (number?, total?): value = "\(number)/\(total)"
        case let (number?, nil): value = number
        case let (nil, total?): value = "/\(total)"
        case (nil, nil): value = ""
        }
        setText(id, value, in: &frames, version: version)
    }

    /// COMPILATION and ITUNESCOMPILATION (user text frames) plus iTunes' TCMP, all "1".
    private static func setCompilation(_ on: Bool, in frames: inout [ID3v2Frame], version: UInt8) {
        let names: Set<String> = ["COMPILATION", "ITUNESCOMPILATION"]
        frames.removeAll { $0.id == "TCMP" }
        frames.removeAll { frame in
            frame.id == "TXXX" && names.contains(userTextDescription(frame.data)?.uppercased() ?? "")
        }
        guard on else { return }

        frames.append(ID3v2Frame(id: "TCMP", flags: 0, data: encodeText("1", version: version)))
        for name in ["COMPILATION", "ITUNESCOMPILATION"] {
            // Both strings are plain ASCII, so ISO-8859-1 (v2.3) or UTF-8 (v2.4) is exact.
            let encoding: UInt8 = version == 4 ? 0x03 : 0x00
            let data = [encoding] + Array(name.utf8) + [0x00] + Array("1".utf8)
            frames.append(ID3v2Frame(id: "TXXX", flags: 0, data: data))
        }
    }

    /// Sets the rating byte of every POPM frame (1-5 stars -> 1/64/128/196/255, the scale
    /// that `MetadataMapping.normalizedRating` maps back). Clearing removes frames that carry
    /// no play counter and zeroes the rest.
    private static func setRating(_ rating: Int?, in frames: inout [ID3v2Frame]) {
        let byte: UInt8
        switch rating ?? 0 {
        case 1: byte = 1
        case 2: byte = 64
        case 3: byte = 128
        case 4: byte = 196
        case 5: byte = 255
        default: byte = 0
        }

        var found = false
        var index = 0
        while index < frames.count {
            defer { index += 1 }
            guard frames[index].id == "POPM",
                  let terminator = frames[index].data.firstIndex(of: 0),
                  terminator + 1 < frames[index].data.count else { continue }
            found = true
            let ratingIndex = terminator + 1
            let counter = frames[index].data[(ratingIndex + 1)...]
            if byte == 0, counter.allSatisfy({ $0 == 0 }) {
                frames.remove(at: index)
                index -= 1
            } else {
                frames[index].data[ratingIndex] = byte
            }
        }

        if !found, byte > 0 {
            // No e-mail, rating, 4-byte play counter of zero.
            frames.append(ID3v2Frame(id: "POPM", flags: 0, data: [0x00, byte, 0, 0, 0, 0]))
        }
    }

    // MARK: - Text encoding

    private static func encodeText(_ text: String, version: UInt8) -> [UInt8] {
        if version == 4 {
            return [0x03] + Array(text.utf8)
        }
        if text.allSatisfy({ $0.isASCII }) {
            return [0x00] + Array(text.utf8)
        }
        // v2.3 has no UTF-8: UTF-16 with a little-endian BOM.
        return [0x01, 0xFF, 0xFE] + text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
    }

    private static func decodeText(_ data: [UInt8]) -> String? {
        guard let encodingByte = data.first else { return nil }
        var payload = Array(data.dropFirst())
        let encoding: String.Encoding
        switch encodingByte {
        case 0:
            encoding = .isoLatin1
        case 1:
            if payload.starts(with: [0xFF, 0xFE]) {
                encoding = .utf16LittleEndian
                payload.removeFirst(2)
            } else if payload.starts(with: [0xFE, 0xFF]) {
                encoding = .utf16BigEndian
                payload.removeFirst(2)
            } else {
                encoding = .utf16LittleEndian
            }
        case 2:
            encoding = .utf16BigEndian
        case 3:
            encoding = .utf8
        default:
            return nil
        }
        guard let string = String(bytes: payload, encoding: encoding) else { return nil }
        return string.split(separator: "\0", omittingEmptySubsequences: true).first.map(String.init) ?? ""
    }

    /// The description of a TXXX frame (the string before the first terminator).
    private static func userTextDescription(_ data: [UInt8]) -> String? {
        guard let encodingByte = data.first, data.count > 1 else { return nil }
        let payload = Array(data.dropFirst())

        switch encodingByte {
        case 0, 3:
            let end = payload.firstIndex(of: 0) ?? payload.count
            return String(decoding: payload[..<end], as: UTF8.self)
        default:
            var end = 0
            while end + 1 < payload.count, !(payload[end] == 0 && payload[end + 1] == 0) { end += 2 }
            var raw = Array(payload[..<end])
            var encoding: String.Encoding = encodingByte == 2 ? .utf16BigEndian : .utf16LittleEndian
            if raw.starts(with: [0xFF, 0xFE]) {
                encoding = .utf16LittleEndian
                raw.removeFirst(2)
            } else if raw.starts(with: [0xFE, 0xFF]) {
                encoding = .utf16BigEndian
                raw.removeFirst(2)
            }
            return String(bytes: raw, encoding: encoding)
        }
    }

    // MARK: - Serialisation

    private static func header(version: UInt8, tagSize: Int) -> [UInt8] {
        [0x49, 0x44, 0x33, version, 0x00, 0x00] + syncsafeEncode(tagSize)
    }

    private static func serialize(_ frames: [ID3v2Frame], version: UInt8) -> [UInt8] {
        var out: [UInt8] = []
        for frame in frames {
            out += Array(frame.id.utf8)
            out += version == 4 ? syncsafeEncode(frame.data.count) : bigEndianEncode(frame.data.count)
            out += [UInt8(frame.flags >> 8), UInt8(frame.flags & 0xFF)]
            out += frame.data
        }
        return out
    }

    // MARK: - Byte helpers

    private static func syncsafeDecode(_ bytes: [UInt8], at offset: Int) -> Int {
        (Int(bytes[offset] & 0x7F) << 21)
            | (Int(bytes[offset + 1] & 0x7F) << 14)
            | (Int(bytes[offset + 2] & 0x7F) << 7)
            | Int(bytes[offset + 3] & 0x7F)
    }

    private static func syncsafeEncode(_ value: Int) -> [UInt8] {
        [
            UInt8((value >> 21) & 0x7F),
            UInt8((value >> 14) & 0x7F),
            UInt8((value >> 7) & 0x7F),
            UInt8(value & 0x7F)
        ]
    }

    private static func bigEndianDecode(_ bytes: [UInt8], at offset: Int) -> Int {
        (Int(bytes[offset]) << 24)
            | (Int(bytes[offset + 1]) << 16)
            | (Int(bytes[offset + 2]) << 8)
            | Int(bytes[offset + 3])
    }

    private static func bigEndianEncode(_ value: Int) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ]
    }

    /// Reverses unsynchronisation: every 0xFF 0x00 pair becomes 0xFF.
    private static func removeUnsynchronisation(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            out.append(bytes[index])
            if bytes[index] == 0xFF, index + 1 < bytes.count, bytes[index + 1] == 0x00 {
                index += 1 // drop the stuffed zero
            }
            index += 1
        }
        return out
    }
}
