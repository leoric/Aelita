//
// M4ATagWriter
//
// Minimal, dependency-free iTunes metadata (moov/udta/meta/ilst) writer for M4A (AAC and ALAC) files.
//
// Follows the rules of `ID3v2TagWriter`:
//   - only the items named in a `TagEdit` are touched; every other item and atom
//     (covr, lyrics, freeform items, chapters, ...) is carried over byte-for-byte
//   - the audio data is never modified
//   - `moov` is rewritten in place when it still fits (a following `free` atom is reused);
//     otherwise the file is rewritten through a temp file and swapped in atomically, and
//     the chunk offset tables (stco / co64) are shifted to match
//   - fragmented files that would need to move data are rejected
//   - every write returns a `TagSnapshot` of the items it touched, so it can be undone
//

import Foundation

enum M4ATagWriter {
    /// Free space added after `moov` when it has to grow and the file is rewritten.
    private static let growthPadding = 2048
    private static let maxMoovSize = 256 << 20

    static func supports(url: URL) -> Bool {
        ["m4a", "alac"].contains(url.pathExtension.lowercased())
    }

    // MARK: - Public API

    /// Applies `edit` to the file at `url` and returns the original state of the items it
    /// touched. Throws without modifying the file on failure.
    @discardableResult
    static func apply(_ edit: TagEdit, to url: URL) throws -> TagSnapshot {
        guard !edit.isEmpty else { return TagSnapshot(frames: [:]) }
        return try modify(url, touching: touchedItemIDs(for: edit)) { items in
            apply(edit, to: &items)
        }
    }

    /// Writes the `rate` item ("20"-"100") and the PLAYCOUNT, LASTPLAYED and FAVORITE
    /// freeform items.
    static func applyStats(_ stats: TrackStats, to url: URL) throws {
        try modify(url, touching: []) { items in
            if let rating = stats.rating {
                items.removeAll { $0.id == "----:RATING" }
                setText("rate", (1...5).contains(rating) ? String(rating * 20) : "", in: &items)
            }
            setFreeform("PLAYCOUNT", stats.playCount.map(String.init), in: &items)
            setFreeform("LASTPLAYED", stats.lastPlayed.map(TrackStats.string), in: &items)
            setFreeform("FAVORITE", stats.isFavorite.map { $0 ? "1" : "0" }, in: &items)
        }
    }

    /// Writes the ITUNES_START_TIME and ITUNES_STOP_TIME freeform items, replacing any
    /// alias of them.
    static func applyTrim(_ trim: TrackTrim, to url: URL) throws {
        try modify(url, touching: []) { items in
            items.removeAll { $0.id.hasPrefix("----:") && TrackTrim.allNames.contains(String($0.id.dropFirst(5))) }
            setFreeform("ITUNES_START_TIME", trim.startMs.map(TrackTrim.tagValue), in: &items)
            setFreeform("ITUNES_STOP_TIME", trim.endMs.map(TrackTrim.tagValue), in: &items)
        }
    }

    static func hasArtwork(at url: URL) throws -> Bool {
        try readItems(from: url).contains { $0.id == "covr" }
    }

    static func applyArtwork(_ cover: CoverImage, to url: URL) throws {
        try modify(url, touching: []) { items in
            // Data type 13: JPEG.
            replace("covr", with: dataItem("covr", type: 13, value: [UInt8](cover.data)), in: &items)
        }
    }

    static func readReplayGain(from url: URL) throws -> ReplayGainFields {
        replayGainFields(in: try readItems(from: url))
    }

    /// Writes the ReplayGain and iTunNORM freeform items, where missing unless `overwrite`.
    static func applyReplayGain(_ tags: ReplayGainTags, to url: URL, overwrite: Bool = false) throws {
        try modify(url, touching: []) { items in
            let kept: ReplayGainFields = overwrite ? [] : replayGainFields(in: items)
            func put(_ field: ReplayGainFields, _ name: String, _ value: String) {
                guard !kept.contains(field) else { return }
                // Item ids are upper-cased when read, so this also drops other spellings.
                items.removeAll { $0.id == "----:" + name.uppercased() }
                setFreeform(name, value, in: &items)
            }
            for (field, name, value) in tags.replayGainValues {
                put(field, name, value)
            }
            put(.soundCheck, ReplayGainTags.soundCheckName, tags.soundCheck)
        }
    }

    private static func replayGainFields(in items: [ID3v2Frame]) -> ReplayGainFields {
        let ids = Set(items.map(\.id))
        var fields: ReplayGainFields = []
        for (field, name) in ReplayGainTags.replayGainNames where ids.contains("----:" + name) {
            fields.insert(field)
        }
        if ids.contains("----:" + ReplayGainTags.soundCheckName.uppercased()) { fields.insert(.soundCheck) }
        return fields
    }

    static func readTrim(from url: URL) throws -> TrackTrim {
        let items = try readItems(from: url)
        var tags: [String: [String]] = [:]
        for item in items where item.id.hasPrefix("----:") {
            tags[String(item.id.dropFirst(5))] = text(of: item.id, in: items).map { [$0] }
        }
        return TrackTrim(tags: tags)
    }

    private static func readItems(from url: URL) throws -> [ID3v2Frame] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var payload = try readMovie(from: handle).moov.payload

        for type in ["udta", "meta", "ilst"] {
            guard let child = try parse(payload).atoms.first(where: { $0.type == type }) else { return [] }
            payload = child.payload
            // Skip the version/flags of a full `meta` atom.
            if type == "meta", payload.count >= 8, !payload[4..<8].elementsEqual("hdlr".utf8) {
                payload.removeFirst(4)
            }
        }
        return try parse(payload).atoms.map(item)
    }

    private static func text(of id: String, in items: [ID3v2Frame]) -> String? {
        guard let item = items.first(where: { $0.id == id }),
              let children = try? parse(Array(item.data.dropFirst(4))).atoms,
              let data = children.first(where: { $0.type == "data" })?.payload,
              data.count >= 8 else { return nil }
        return String(decoding: data.dropFirst(8), as: UTF8.self)
    }

    static func readStats(from url: URL) throws -> TrackStats {
        let items = try readItems(from: url)
        func text(_ id: String) -> String? { Self.text(of: id, in: items) }

        return TrackStats(
            rating: TrackStats.stars(from: text("rate") ?? text("----:RATING")),
            playCount: TrackStats.playCount(from: text("----:PLAYCOUNT")),
            lastPlayed: text("----:LASTPLAYED").flatMap(TrackStats.date),
            isFavorite: text("----:FAVORITE").map { $0 == "1" }
        )
    }

    /// Puts the items captured in `snapshot` back, undoing the write that produced it.
    static func restore(_ snapshot: TagSnapshot, to url: URL) throws {
        guard !snapshot.frames.isEmpty else { return }
        try modify(url, touching: []) { items in
            items.removeAll { snapshot.frames.keys.contains($0.id) }
            items.append(contentsOf: snapshot.frames.values.flatMap { $0 })
        }
    }

    // MARK: - Model

    private struct Atom {
        /// Four characters, mapped byte-for-byte through ISO-8859-1 (so "©" is 0xA9).
        var type: String
        var payload: [UInt8]
    }

    private struct ExistingMovie {
        var moov: Atom
        var offset: Int
        /// Size of `moov` plus any `free` / `skip` atoms directly after it.
        var regionLength: Int
        var isFragmented: Bool
    }

    // MARK: - Read-modify-write

    /// Items are handled as `ID3v2Frame`s: `id` is the atom type (`----:NAME` for freeform
    /// items) and `data` the item atom's payload, preceded by its four type bytes.
    @discardableResult
    private static func modify(
        _ url: URL,
        touching ids: Set<String>,
        _ mutate: (inout [ID3v2Frame]) -> Void
    ) throws -> TagSnapshot {
        guard supports(url: url) else {
            throw TagWriteError.unsupportedFormat(url.pathExtension)
        }

        do {
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }

            let existing = try readMovie(from: handle)
            var moov = existing.moov
            var snapshot = TagSnapshot(frames: [:])

            try withChild("udta", of: &moov.payload, create: []) { udta in
                // A new `meta` is a full atom (4 bytes of version/flags) with an iTunes handler.
                let handler = [UInt8](repeating: 0, count: 8) + Array("mdirappl".utf8)
                    + [UInt8](repeating: 0, count: 9)
                let newMeta = [0, 0, 0, 0] + serialize([Atom(type: "hdlr", payload: handler)])

                try withChild("meta", of: &udta, create: newMeta) { meta in
                    // QuickTime writes `meta` without version/flags.
                    let isPlain = meta.count >= 8 && meta[4..<8].elementsEqual("hdlr".utf8)
                    let versionLength = isPlain ? 0 : 4
                    guard meta.count >= versionLength else { throw TagWriteError.corruptTag }

                    var children = Array(meta.dropFirst(versionLength))
                    try withChild("ilst", of: &children, create: []) { ilst in
                        let parsed = try parse(ilst)
                        var items = parsed.atoms.map(item)
                        for id in ids {
                            snapshot.frames[id] = items.filter { $0.id == id }
                        }
                        mutate(&items)
                        ilst = serialize(items.map { frame in
                            Atom(type: typeString(frame.data[0..<4]), payload: Array(frame.data.dropFirst(4)))
                        }) + parsed.tail
                    }
                    meta = Array(meta.prefix(versionLength)) + children
                }
            }

            try write(moov, replacing: existing, in: url, handle: handle)
            return snapshot
        } catch let error as TagWriteError {
            throw error
        } catch {
            throw TagWriteError.io(error.localizedDescription)
        }
    }

    private static func write(_ moov: Atom, replacing existing: ExistingMovie, in url: URL, handle: FileHandle) throws {
        var bytes = serialize([moov])
        let region = existing.regionLength
        let spare = region - bytes.count

        if spare == 0 || spare >= 8 {
            // Fits: nothing after the region moves, so no offsets change.
            if spare > 0 { bytes += freeAtom(size: spare) }
            try handle.seek(toOffset: UInt64(existing.offset))
            try handle.write(contentsOf: Data(bytes))
            try handle.synchronize()
            return
        }

        guard !existing.isFragmented else {
            throw TagWriteError.io(String(localized: "Fragmented M4A files can't take larger tags"))
        }

        let padding = growthPadding + 8
        let shift = bytes.count + padding - region
        var shifted = moov
        try shiftChunkOffsets(in: &shifted.payload, from: existing.offset + region, by: shift)
        bytes = serialize([shifted]) + freeAtom(size: padding)

        try rewrite(url: url, handle: handle, replacing: existing.offset..<(existing.offset + region), with: bytes)
    }

    // MARK: - Reading

    private static func readMovie(from handle: FileHandle) throws -> ExistingMovie {
        let fileSize = Int(try handle.seekToEnd())
        var offset = 0
        var moov: (offset: Int, headerLength: Int, size: Int)?
        var regionEnd = 0
        var isFragmented = false

        while offset + 8 <= fileSize {
            try handle.seek(toOffset: UInt64(offset))
            let head = [UInt8](try handle.read(upToCount: 16) ?? Data())
            guard head.count >= 8 else { break }

            var size = bigEndian(head[0..<4])
            var headerLength = 8
            if size == 1, head.count == 16 {
                size = bigEndian(head[8..<16])
                headerLength = 16
            } else if size == 0 {
                size = fileSize - offset
            }
            guard size >= headerLength else { break }
            let type = typeString(head[4..<8])

            if type == "moov" {
                guard moov == nil, size <= maxMoovSize, size <= fileSize - offset else {
                    throw TagWriteError.corruptTag
                }
                moov = (offset, headerLength, size)
                regionEnd = offset + size
            } else if type == "free" || type == "skip", moov != nil, offset == regionEnd, size <= fileSize - offset {
                regionEnd += size
            } else if type == "moof" {
                isFragmented = true
            }

            // A truncated final atom ends the scan.
            guard size <= fileSize - offset else { break }
            offset += size
        }

        guard let moov else { throw TagWriteError.corruptTag }
        try handle.seek(toOffset: UInt64(moov.offset + moov.headerLength))
        let length = moov.size - moov.headerLength
        let payload = [UInt8](try handle.read(upToCount: length) ?? Data())
        guard payload.count == length else { throw TagWriteError.corruptTag }

        return ExistingMovie(
            moov: Atom(type: "moov", payload: payload),
            offset: moov.offset,
            regionLength: regionEnd - moov.offset,
            isFragmented: isFragmented
        )
    }

    /// Splits a container's payload into its children. `tail` holds bytes too short to be
    /// an atom, such as the zero terminator QuickTime puts at the end of `udta`.
    private static func parse(_ bytes: [UInt8]) throws -> (atoms: [Atom], tail: [UInt8]) {
        var atoms: [Atom] = []
        var position = 0
        while position + 8 <= bytes.count {
            var size = bigEndian(bytes[position..<position + 4])
            var headerLength = 8
            if size == 1, position + 16 <= bytes.count {
                size = bigEndian(bytes[position + 8..<position + 16])
                headerLength = 16
            } else if size == 0 {
                size = bytes.count - position
            }
            guard size >= headerLength, size <= bytes.count - position else { throw TagWriteError.corruptTag }
            atoms.append(Atom(
                type: typeString(bytes[position + 4..<position + 8]),
                payload: Array(bytes[position + headerLength..<position + size])
            ))
            position += size
        }
        return (atoms, Array(bytes[position...]))
    }

    /// Runs `body` on the payload of the first child of the given type, adding the child
    /// (with the `create` payload) if there is none.
    private static func withChild(
        _ type: String,
        of payload: inout [UInt8],
        create: [UInt8],
        _ body: (inout [UInt8]) throws -> Void
    ) throws {
        var (atoms, tail) = try parse(payload)
        let index = atoms.firstIndex { $0.type == type } ?? atoms.count
        if index == atoms.count {
            atoms.append(Atom(type: type, payload: create))
        }
        try body(&atoms[index].payload)
        payload = serialize(atoms) + tail
    }

    private static func item(_ atom: Atom) -> ID3v2Frame {
        var id = atom.type
        if id == "----", let children = try? parse(atom.payload).atoms,
           let name = children.first(where: { $0.type == "name" }) {
            id = "----:" + String(decoding: name.payload.dropFirst(4), as: UTF8.self).uppercased()
        }
        return ID3v2Frame(id: id, flags: 0, data: typeBytes(atom.type) + atom.payload)
    }

    // MARK: - Applying edits

    private static func touchedItemIDs(for edit: TagEdit) -> Set<String> {
        var ids = Set<String>()
        if edit.title != nil { ids.insert("©nam") }
        if edit.artist != nil { ids.insert("©ART") }
        if edit.album != nil { ids.insert("©alb") }
        if edit.albumArtist != nil { ids.insert("aART") }
        if edit.composer != nil { ids.insert("©wrt") }
        if edit.genre != nil { ids.formUnion(["©gen", "gnre"]) }
        if edit.year != nil { ids.insert("©day") }
        if edit.trackNumber != nil || edit.trackTotal != nil { ids.insert("trkn") }
        if edit.discNumber != nil || edit.discTotal != nil { ids.insert("disk") }
        if edit.compilation != nil {
            ids.formUnion(["cpil", "----:COMPILATION", "----:ITUNESCOMPILATION"])
        }
        return ids
    }

    private static func apply(_ edit: TagEdit, to items: inout [ID3v2Frame]) {
        setText("©nam", edit.title, in: &items)
        setText("©ART", edit.artist.map(MultiValueTag.normalized), in: &items)
        setText("©alb", edit.album, in: &items)
        setText("aART", edit.albumArtist, in: &items)
        setText("©wrt", edit.composer, in: &items)
        setText("©day", edit.year, in: &items)

        if edit.genre != nil {
            // `gnre` is the old numeric genre; it would compete with the text one.
            items.removeAll { $0.id == "gnre" }
            setText("©gen", edit.genre, in: &items)
        }

        // `trkn` has two reserved bytes after the total, `disk` doesn't.
        setPair("trkn", number: edit.trackNumber, total: edit.trackTotal, trailing: 2, in: &items)
        setPair("disk", number: edit.discNumber, total: edit.discTotal, trailing: 0, in: &items)

        if let compilation = edit.compilation {
            items.removeAll { ["----:COMPILATION", "----:ITUNESCOMPILATION"].contains($0.id) }
            // Data type 21: integer.
            replace("cpil", with: compilation ? dataItem("cpil", type: 21, value: [1]) : nil, in: &items)
        }
    }

    /// Replaces (or removes, for an empty string) a UTF-8 item. `nil` leaves it alone.
    private static func setText(_ id: String, _ value: String?, in items: inout [ID3v2Frame]) {
        guard let value else { return }
        // Data type 1: UTF-8.
        replace(id, with: value.isEmpty ? nil : dataItem(id, type: 1, value: Array(value.utf8)), in: &items)
    }

    /// Updates a binary number/total item. A `nil` part keeps its old value, an empty
    /// string zeroes it; the item disappears when both parts are zero.
    private static func setPair(
        _ id: String,
        number: String?,
        total: String?,
        trailing: Int,
        in items: inout [ID3v2Frame]
    ) {
        guard number != nil || total != nil else { return }

        var old = (number: 0, total: 0)
        if let item = items.first(where: { $0.id == id }),
           let children = try? parse(Array(item.data.dropFirst(4))).atoms,
           let data = children.first(where: { $0.type == "data" })?.payload,
           data.count >= 14 {
            // 8 bytes of type and locale, then 2 reserved bytes, number, total.
            old = (bigEndian(data[10..<12]), bigEndian(data[12..<14]))
        }

        func resolve(_ new: String?, old: Int) -> Int {
            guard let new else { return old }
            return min(max(Int(new) ?? 0, 0), 0xFFFF)
        }
        let newNumber = resolve(number, old: old.number)
        let newTotal = resolve(total, old: old.total)

        var item: ID3v2Frame?
        if newNumber != 0 || newTotal != 0 {
            let value: [UInt8] = [0, 0, UInt8(newNumber >> 8), UInt8(newNumber & 0xFF),
                                  UInt8(newTotal >> 8), UInt8(newTotal & 0xFF)]
                + [UInt8](repeating: 0, count: trailing)
            item = dataItem(id, type: 0, value: value)
        }
        replace(id, with: item, in: &items)
    }

    /// Removes every item with `id` and puts `item` where the first one was.
    private static func replace(_ id: String, with item: ID3v2Frame?, in items: inout [ID3v2Frame]) {
        let firstIndex = items.firstIndex { $0.id == id }
        items.removeAll { $0.id == id }
        guard let item else { return }
        items.insert(item, at: min(firstIndex ?? items.count, items.count))
    }

    /// Replaces (or removes, for an empty string) an iTunes freeform item.
    private static func setFreeform(_ name: String, _ value: String?, in items: inout [ID3v2Frame]) {
        guard let value else { return }
        let id = "----:" + name
        var item: ID3v2Frame?
        if !value.isEmpty {
            let children = [
                Atom(type: "mean", payload: [0, 0, 0, 0] + Array("com.apple.iTunes".utf8)),
                Atom(type: "name", payload: [0, 0, 0, 0] + Array(name.utf8)),
                Atom(type: "data", payload: [0, 0, 0, 1, 0, 0, 0, 0] + Array(value.utf8))
            ]
            item = ID3v2Frame(id: id, flags: 0, data: typeBytes("----") + serialize(children))
        }
        replace(id, with: item, in: &items)
    }

    private static func dataItem(_ id: String, type: UInt8, value: [UInt8]) -> ID3v2Frame {
        let data = Atom(type: "data", payload: [0, 0, 0, type, 0, 0, 0, 0] + value)
        return ID3v2Frame(id: id, flags: 0, data: typeBytes(id) + serialize([data]))
    }

    // MARK: - Chunk offsets

    /// Adds `shift` to every stco / co64 entry pointing at or after `boundary`.
    private static func shiftChunkOffsets(in payload: inout [UInt8], from boundary: Int, by shift: Int) throws {
        var (atoms, tail) = try parse(payload)
        for index in atoms.indices {
            switch atoms[index].type {
            case "trak", "mdia", "minf", "stbl":
                try shiftChunkOffsets(in: &atoms[index].payload, from: boundary, by: shift)
            case "stco", "co64":
                let width = atoms[index].type == "stco" ? 4 : 8
                var table = atoms[index].payload
                guard table.count >= 8 else { throw TagWriteError.corruptTag }
                let count = bigEndian(table[4..<8])
                guard count <= (table.count - 8) / width else { throw TagWriteError.corruptTag }

                for entry in 0..<count {
                    let range = (8 + entry * width)..<(8 + (entry + 1) * width)
                    var offset = bigEndian(table[range])
                    guard offset >= boundary else { continue }
                    offset += shift
                    guard width == 8 || offset <= Int(UInt32.max) else {
                        throw TagWriteError.io(String(localized: "The file is too large to add these tags"))
                    }
                    table.replaceSubrange(range, with: bigEndianBytes(offset, width: width))
                }
                atoms[index].payload = table
            default:
                break
            }
        }
        payload = serialize(atoms) + tail
    }

    // MARK: - Serialisation

    private static func serialize(_ atoms: [Atom]) -> [UInt8] {
        var out: [UInt8] = []
        for atom in atoms {
            out += bigEndianBytes(atom.payload.count + 8, width: 4)
            out += typeBytes(atom.type)
            out += atom.payload
        }
        return out
    }

    private static func freeAtom(size: Int) -> [UInt8] {
        serialize([Atom(type: "free", payload: [UInt8](repeating: 0, count: size - 8))])
    }

    // MARK: - File rewrite

    /// Writes the file into a temp file next to `url`, with `range` replaced by `bytes`,
    /// then atomically swaps it in.
    private static func rewrite(url: URL, handle: FileHandle, replacing range: Range<Int>, with bytes: [UInt8]) throws {
        try AtomicFileRewriter.rewrite(url: url) { out in
            try AtomicFileRewriter.copyPrefix(of: handle, count: range.lowerBound, to: out)
            try out.write(contentsOf: Data(bytes))
            try AtomicFileRewriter.copy(from: handle, startingAt: range.upperBound, to: out)
        }
    }

    // MARK: - Byte helpers

    private static func bigEndian(_ bytes: ArraySlice<UInt8>) -> Int {
        // Clamped so that a hostile 64-bit value can't overflow later additions.
        Int(min(bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }, UInt64(Int.max / 2)))
    }

    private static func bigEndianBytes(_ value: Int, width: Int) -> [UInt8] {
        (0..<width).reversed().map { UInt8((value >> (8 * $0)) & 0xFF) }
    }

    private static func typeString<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))
    }

    private static func typeBytes(_ type: String) -> [UInt8] {
        type.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) }
    }
}
