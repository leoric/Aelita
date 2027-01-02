//
// FLACTagWriter
//
// Minimal, dependency-free Vorbis comment writer for FLAC files.
//
// Follows the rules of `ID3v2TagWriter`:
//   - only the comments named in a `TagEdit` are touched; every other comment and every
//     other metadata block (STREAMINFO, SEEKTABLE, CUESHEET, PICTURE, ...) is carried
//     over byte-for-byte
//   - the audio frames are never modified, and neither is an ID3v2 tag in front of the stream
//   - the metadata is rewritten in place when it still fits (PADDING is reused);
//     otherwise the file is rewritten through a temp file and swapped in atomically
//   - every write returns a `TagSnapshot` of the comments it touched, so it can be undone
//

import Foundation

enum FLACTagWriter {
    /// Padding added when the metadata has to grow and the file is rewritten.
    private static let growthPadding = 4096
    /// A metadata block stores its length in 24 bits.
    private static let maxBlockLength = 0xFF_FFFF

    private static let paddingType: UInt8 = 1
    private static let commentType: UInt8 = 4
    private static let pictureType: UInt8 = 6

    static func supports(url: URL) -> Bool {
        url.pathExtension.lowercased() == "flac"
    }

    // MARK: - Public API

    /// Applies `edit` to the file at `url` and returns the original state of the comments it
    /// touched. Throws without modifying the file on failure.
    @discardableResult
    static func apply(_ edit: TagEdit, to url: URL) throws -> TagSnapshot {
        guard !edit.isEmpty else { return TagSnapshot(frames: [:]) }
        return try modify(url, touching: VorbisComments.touchedKeys(for: edit)) { comments in
            VorbisComments.apply(edit, to: &comments)
        }
    }

    /// Writes the RATING (20-100), PLAYCOUNT, LASTPLAYED and FAVORITE comments.
    static func applyStats(_ stats: TrackStats, to url: URL) throws {
        try modify(url, touching: []) { comments in
            VorbisComments.applyStats(stats, to: &comments)
        }
    }

    static func readStats(from url: URL) throws -> TrackStats {
        VorbisComments.stats(from: try readComments(from: url))
    }

    /// Writes the ReplayGain and ITUNNORM comments, where missing.
    static func readReplayGain(from url: URL) throws -> ReplayGainFields {
        VorbisComments.replayGainFields(in: try readComments(from: url))
    }

    static func applyReplayGain(_ tags: ReplayGainTags, to url: URL, overwrite: Bool = false) throws {
        try modify(url, touching: []) { comments in
            VorbisComments.applyReplayGain(tags, to: &comments, overwrite: overwrite)
        }
    }

    static func applyTrim(_ trim: TrackTrim, to url: URL) throws {
        try modify(url, touching: []) { comments in
            VorbisComments.applyTrim(trim, to: &comments)
        }
    }

    static func readTrim(from url: URL) throws -> TrackTrim {
        VorbisComments.trim(from: try readComments(from: url))
    }

    static func hasArtwork(at url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if try readMetadata(from: handle).blocks.contains(where: { $0.type == pictureType }) { return true }
        return try readComments(from: url).contains(where: CoverImage.isPicture)
    }

    /// A PICTURE block is not part of the Vorbis comment, so this doesn't go through `modify`.
    static func applyArtwork(_ cover: CoverImage, to url: URL) throws {
        guard supports(url: url) else {
            throw TagWriteError.unsupportedFormat(url.pathExtension)
        }

        do {
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }

            var existing = try readMetadata(from: handle)
            existing.blocks.removeAll { $0.type == pictureType && CoverImage.isReplaced(pictureBlock: $0.data) }
            if let index = existing.blocks.firstIndex(where: { $0.type == commentType }) {
                let parsed = try VorbisComments.parse(existing.blocks[index].data)
                var comments = parsed.comments
                if comments.contains(where: CoverImage.isPicture) {
                    CoverImage.removeFrontCovers(from: &comments)
                    existing.blocks[index].data = VorbisComments.serialize(comments, vendor: parsed.vendor)
                }
            }

            let block = Block(type: pictureType, data: cover.pictureBlock)
            guard block.data.count <= maxBlockLength else {
                throw TagWriteError.io(String(localized: "The tags are too large for this file"))
            }
            existing.blocks.append(block)
            try write(existing, to: url, handle: handle)
        } catch let error as TagWriteError {
            throw error
        } catch {
            throw TagWriteError.io(error.localizedDescription)
        }
    }

    private static func readComments(from url: URL) throws -> [ID3v2Frame] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let blocks = try readMetadata(from: handle).blocks
        guard let block = blocks.first(where: { $0.type == commentType }) else { return [] }
        return try VorbisComments.parse(block.data).comments
    }

    /// Puts the comments captured in `snapshot` back, undoing the write that produced it.
    static func restore(_ snapshot: TagSnapshot, to url: URL) throws {
        guard !snapshot.frames.isEmpty else { return }
        try modify(url, touching: []) { comments in
            VorbisComments.restore(snapshot, into: &comments)
        }
    }

    // MARK: - Model

    private struct Block {
        var type: UInt8
        var data: [UInt8]
    }

    private struct ExistingMetadata {
        var blocks: [Block]
        /// Offset of the first block header (just past "fLaC").
        var start: Int
        /// Offset of the first audio frame.
        var end: Int
        var hasLeadingID3: Bool
    }

    // MARK: - Read-modify-write

    /// Comments are handled as `ID3v2Frame`s: `id` is the upper-cased field name and
    /// `data` the whole "NAME=value" entry as stored.
    @discardableResult
    private static func modify(
        _ url: URL,
        touching keys: Set<String>,
        _ mutate: (inout [ID3v2Frame]) -> Void
    ) throws -> TagSnapshot {
        guard supports(url: url) else {
            throw TagWriteError.unsupportedFormat(url.pathExtension)
        }

        do {
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }

            var existing = try readMetadata(from: handle)
            let commentIndex = existing.blocks.firstIndex { $0.type == commentType }

            // Readers show only the Vorbis comment once there is one, so creating it on top
            // of an ID3v2 tag would hide every field that isn't part of this edit.
            if commentIndex == nil, existing.hasLeadingID3 {
                throw TagWriteError.unsupportedFormat(url.pathExtension)
            }

            var vendor = Array("Aelita".utf8)
            var comments: [ID3v2Frame] = []
            if let commentIndex {
                let parsed = try VorbisComments.parse(existing.blocks[commentIndex].data)
                (vendor, comments) = (parsed.vendor, parsed.comments)
            }

            let snapshot = VorbisComments.snapshot(of: comments, keys: keys)

            mutate(&comments)

            let block = Block(type: commentType, data: VorbisComments.serialize(comments, vendor: vendor))
            guard block.data.count <= maxBlockLength else {
                throw TagWriteError.io(String(localized: "The tags are too large for this file"))
            }
            if let commentIndex {
                existing.blocks[commentIndex] = block
            } else {
                // STREAMINFO must stay first.
                existing.blocks.insert(block, at: min(1, existing.blocks.count))
            }

            try write(existing, to: url, handle: handle)
            return snapshot
        } catch let error as TagWriteError {
            throw error
        } catch {
            throw TagWriteError.io(error.localizedDescription)
        }
    }

    private static func write(_ metadata: ExistingMetadata, to url: URL, handle: FileHandle) throws {
        // All old padding is merged into a single block at the end.
        let blocks = metadata.blocks.filter { $0.type != paddingType }
        let needed = blocks.reduce(0) { $0 + 4 + $1.data.count }
        let room = metadata.end - metadata.start
        let spare = room - needed

        // Padding needs at least its 4-byte header; an exact fit needs none.
        let fits = spare == 0 || (spare >= 4 && spare - 4 <= maxBlockLength)
        var output = blocks
        if fits {
            if spare > 0 {
                output.append(Block(type: paddingType, data: [UInt8](repeating: 0, count: spare - 4)))
            }
        } else {
            output.append(Block(type: paddingType, data: [UInt8](repeating: 0, count: growthPadding)))
        }

        var bytes: [UInt8] = []
        for (index, block) in output.enumerated() {
            let lastFlag: UInt8 = index == output.count - 1 ? 0x80 : 0
            let length = block.data.count
            bytes += [
                block.type | lastFlag,
                UInt8((length >> 16) & 0xFF),
                UInt8((length >> 8) & 0xFF),
                UInt8(length & 0xFF)
            ]
            bytes += block.data
        }

        if fits {
            try handle.seek(toOffset: UInt64(metadata.start))
            try handle.write(contentsOf: Data(bytes))
            try handle.synchronize()
        } else {
            try handle.seek(toOffset: 0)
            let prefix = [UInt8](try handle.read(upToCount: metadata.start) ?? Data())
            guard prefix.count == metadata.start else { throw TagWriteError.corruptTag }
            try AtomicFileRewriter.replaceHead(url: url, handle: handle, head: prefix + bytes, oldHeadLength: metadata.end)
        }
    }

    // MARK: - Reading

    private static func readMetadata(from handle: FileHandle) throws -> ExistingMetadata {
        let fileSize = Int(try handle.seekToEnd())

        func read(_ count: Int, at offset: Int) throws -> [UInt8] {
            guard offset + count <= fileSize else { throw TagWriteError.corruptTag }
            try handle.seek(toOffset: UInt64(offset))
            let bytes = [UInt8](try handle.read(upToCount: count) ?? Data())
            guard bytes.count == count else { throw TagWriteError.corruptTag }
            return bytes
        }

        var offset = 0
        var hasLeadingID3 = false
        var magic = try read(4, at: 0)
        if magic.starts(with: Array("ID3".utf8)) {
            let head = try read(10, at: 0)
            let size = head[6..<10].reduce(0) { ($0 << 7) | Int($1 & 0x7F) }
            offset = 10 + size + ((head[5] & 0x10) != 0 ? 10 : 0)
            hasLeadingID3 = true
            magic = try read(4, at: offset)
        }
        guard magic == Array("fLaC".utf8) else { throw TagWriteError.corruptTag }
        offset += 4

        let start = offset
        var blocks: [Block] = []
        var isLast = false
        while !isLast {
            let head = try read(4, at: offset)
            isLast = (head[0] & 0x80) != 0
            let type = head[0] & 0x7F
            guard type != 127 else { throw TagWriteError.corruptTag }
            let length = (Int(head[1]) << 16) | (Int(head[2]) << 8) | Int(head[3])
            blocks.append(Block(type: type, data: try read(length, at: offset + 4)))
            offset += 4 + length
        }
        guard blocks.first?.type == 0 else { throw TagWriteError.corruptTag }

        return ExistingMetadata(blocks: blocks, start: start, end: offset, hasLeadingID3: hasLeadingID3)
    }
}
