//
// OpusTagWriter
//
// Minimal, dependency-free Vorbis comment writer for Ogg Opus files (RFC 7845).
//
// Follows the rules of `ID3v2TagWriter` and `FLACTagWriter`:
//   - only the comments named in a `TagEdit` are touched; every other comment, including
//     embedded pictures (METADATA_BLOCK_PICTURE), is carried over as it is
//   - the audio is never modified: the identification header page and the audio pages are
//     copied as they are (only their sequence numbers and checksums can change)
//   - every write returns a `TagSnapshot` of the comments it touched, so it can be undone
//
// The tags live in the "OpusTags" packet, which sits on its own page(s) right after the
// identification header. When the new tags fit in the old packet (its padding is reused)
// only those pages are rewritten in place. Otherwise the file is rewritten through a temp
// file and swapped in atomically; if that changes the number of header pages, the sequence
// numbers and checksums of the audio pages are updated to match. Only the first logical
// stream is edited: in a chained file, the streams that follow it are copied untouched.
//

import Foundation

enum OpusTagWriter {
    /// Zero bytes added after the comments when the packet has to grow, so that the next
    /// edits fit in place.
    private static let growthPadding = 4096

    private static let pageHeaderLength = 27
    private static let maxPageSegments = 255
    private static let capturePattern = Array("OggS".utf8)
    private static let headMagic = Array("OpusHead".utf8)
    private static let tagsMagic = Array("OpusTags".utf8)

    private static let continuedFlag: UInt8 = 0x01
    private static let firstPageFlag: UInt8 = 0x02
    private static let noPacketEndsHere = UInt64.max
    private static let copyChunkSize = 1 << 20

    static func supports(url: URL) -> Bool {
        url.pathExtension.lowercased() == "opus"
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
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return VorbisComments.stats(from: try readHeader(from: handle).comments)
    }

    static func hasArtwork(at url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try readHeader(from: handle).comments.contains(where: CoverImage.isPicture)
    }

    static func applyArtwork(_ cover: CoverImage, to url: URL) throws {
        try modify(url, touching: []) { comments in
            CoverImage.removeFrontCovers(from: &comments)
            comments.append(cover.vorbisComment)
        }
    }

    static func readReplayGain(from url: URL) throws -> ReplayGainFields {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return VorbisComments.replayGainFields(in: try readHeader(from: handle).comments)
    }

    /// Writes the ReplayGain and ITUNNORM comments, where missing.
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
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return VorbisComments.trim(from: try readHeader(from: handle).comments)
    }

    /// Puts the comments captured in `snapshot` back, undoing the write that produced it.
    static func restore(_ snapshot: TagSnapshot, to url: URL) throws {
        guard !snapshot.frames.isEmpty else { return }
        try modify(url, touching: []) { comments in
            VorbisComments.restore(snapshot, into: &comments)
        }
    }

    // MARK: - Model

    private struct Page {
        var headerType: UInt8
        var serial: UInt32
        var sequence: UInt32
        var segments: [UInt8]
        var body: [UInt8]
    }

    private struct Header {
        var vendor: [UInt8]
        var comments: [ID3v2Frame]
        /// Length of the whole OpusTags packet, padding included.
        var packetLength: Int
        var serial: UInt32
        var firstSequence: UInt32
        /// Offset of the first page of the OpusTags packet.
        var start: Int
        /// Offset just past its last page, where the audio begins.
        var end: Int
        var pageCount: Int
    }

    // MARK: - Read-modify-write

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

            let header = try readHeader(from: handle)
            var comments = header.comments

            let snapshot = VorbisComments.snapshot(of: comments, keys: keys)

            mutate(&comments)

            // Keeping the old packet length when the tags still fit keeps the page layout,
            // and with it the rest of the file, exactly as it was.
            let core = tagsMagic + VorbisComments.serialize(comments, vendor: header.vendor)
            let padding = core.count <= header.packetLength ? header.packetLength - core.count : growthPadding
            let packet = core + [UInt8](repeating: 0, count: padding)

            let pages = paginate(packet, serial: header.serial, firstSequence: header.firstSequence)
            try write(pages, replacing: header, in: url, handle: handle)
            return snapshot
        } catch let error as TagWriteError {
            throw error
        } catch {
            throw TagWriteError.io(error.localizedDescription)
        }
    }

    private static func write(_ pages: [[UInt8]], replacing header: Header, in url: URL, handle: FileHandle) throws {
        let bytes = pages.flatMap { $0 }

        if pages.count == header.pageCount, bytes.count == header.end - header.start {
            try handle.seek(toOffset: UInt64(header.start))
            try handle.write(contentsOf: Data(bytes))
            try handle.synchronize()
            return
        }

        let shift = pages.count - header.pageCount
        try AtomicFileRewriter.rewrite(url: url) { out in
            try AtomicFileRewriter.copyPrefix(of: handle, count: header.start, to: out)
            try out.write(contentsOf: Data(bytes))

            if shift == 0 {
                try AtomicFileRewriter.copy(from: handle, startingAt: header.end, to: out)
            } else {
                try copyRenumbered(from: handle, startingAt: header.end, by: shift, serial: header.serial, to: out)
            }
        }
    }

    /// Copies the audio pages, moving their sequence numbers by `shift`. Their content and
    /// granule positions are untouched; only the checksum is recomputed.
    ///
    /// A page that begins another logical stream (a chained file) ends the stream whose tags
    /// were edited: it and everything after it keep their own numbering and are copied as
    /// they are.
    private static func copyRenumbered(
        from handle: FileHandle,
        startingAt start: Int,
        by shift: Int,
        serial: UInt32,
        to out: FileHandle
    ) throws {
        let fileSize = Int(try handle.seekToEnd())
        var offset = start
        var renumbering = true
        var buffer = Data()

        while offset < fileSize {
            let (page, original) = try readPage(from: handle, at: offset, fileSize: fileSize)
            offset += original.count

            if (page.headerType & firstPageFlag) != 0 { renumbering = false }

            var raw = original
            if renumbering {
                // Pages of some other stream in the middle of this one: not something that
                // can be renumbered consistently.
                guard page.serial == serial else { throw TagWriteError.unsupportedFormat("opus") }

                let sequence = UInt32(truncatingIfNeeded: Int(page.sequence) + shift)
                raw.replaceSubrange(18..<22, with: littleEndian(sequence))
                raw.replaceSubrange(22..<26, with: [0, 0, 0, 0])
                raw.replaceSubrange(22..<26, with: littleEndian(checksum(raw)))
            }

            buffer.append(contentsOf: raw)
            if buffer.count >= copyChunkSize {
                try out.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty {
            try out.write(contentsOf: buffer)
        }
    }

    // MARK: - Reading

    private static func readHeader(from handle: FileHandle) throws -> Header {
        let fileSize = Int(try handle.seekToEnd())

        // The identification header is alone on the first page.
        let (first, firstRaw) = try readPage(from: handle, at: 0, fileSize: fileSize)
        guard (first.headerType & firstPageFlag) != 0,
              first.sequence == 0,
              first.body.starts(with: headMagic) else { throw TagWriteError.corruptTag }

        // The OpusTags packet starts on a fresh page and ends on a page of its own, so that
        // the audio starts on a fresh page too.
        let start = firstRaw.count
        var offset = start
        var packet: [UInt8] = []
        var pageCount = 0
        while true {
            let (page, raw) = try readPage(from: handle, at: offset, fileSize: fileSize)
            let isContinuation = (page.headerType & continuedFlag) != 0
            guard page.serial == first.serial,
                  page.sequence == first.sequence + 1 + UInt32(pageCount),
                  (page.headerType & firstPageFlag) == 0,
                  isContinuation == (pageCount > 0) else { throw TagWriteError.corruptTag }

            packet += page.body
            offset += raw.count
            pageCount += 1

            let packetEnds = page.segments.filter { $0 < 255 }.count
            if packetEnds == 0 { continue }
            // Another packet on the same page isn't something this writer can move around.
            guard packetEnds == 1, let last = page.segments.last, last < 255 else {
                throw TagWriteError.unsupportedFormat("opus")
            }
            break
        }

        guard packet.starts(with: tagsMagic) else { throw TagWriteError.corruptTag }
        let parsed = try VorbisComments.parse(Array(packet.dropFirst(tagsMagic.count)))

        return Header(
            vendor: parsed.vendor,
            comments: parsed.comments,
            packetLength: packet.count,
            serial: first.serial,
            firstSequence: first.sequence + 1,
            start: start,
            end: offset,
            pageCount: pageCount
        )
    }

    /// Reads and checks one page. Returns it together with its bytes as stored.
    private static func readPage(from handle: FileHandle, at offset: Int, fileSize: Int) throws -> (Page, [UInt8]) {
        func read(_ count: Int, at position: Int) throws -> [UInt8] {
            guard position + count <= fileSize else { throw TagWriteError.corruptTag }
            guard count > 0 else { return [] }
            try handle.seek(toOffset: UInt64(position))
            let bytes = [UInt8](try handle.read(upToCount: count) ?? Data())
            guard bytes.count == count else { throw TagWriteError.corruptTag }
            return bytes
        }

        let head = try read(pageHeaderLength, at: offset)
        guard head.starts(with: capturePattern), head[4] == 0 else { throw TagWriteError.corruptTag }
        let segments = try read(Int(head[26]), at: offset + pageHeaderLength)
        let bodyLength = segments.reduce(0) { $0 + Int($1) }
        let body = try read(bodyLength, at: offset + pageHeaderLength + segments.count)

        let raw = head + segments + body
        var zeroed = raw
        zeroed.replaceSubrange(22..<26, with: [0, 0, 0, 0])
        guard checksum(zeroed) == UInt32(integer(raw, at: 22, count: 4)) else { throw TagWriteError.corruptTag }

        let page = Page(
            headerType: head[5],
            serial: UInt32(integer(head, at: 14, count: 4)),
            sequence: UInt32(integer(head, at: 18, count: 4)),
            segments: segments,
            body: body
        )
        return (page, raw)
    }

    // MARK: - Writing pages

    /// Splits `packet` into pages of at most 255 segments each. A page that doesn't finish
    /// the packet has granule position -1, as the Ogg spec requires; the last one has 0, like
    /// every header page.
    private static func paginate(_ packet: [UInt8], serial: UInt32, firstSequence: UInt32) -> [[UInt8]] {
        // Lacing: full 255-byte segments, then one shorter segment (possibly empty) that ends
        // the packet.
        let segments = [UInt8](repeating: 255, count: packet.count / 255) + [UInt8(packet.count % 255)]

        var pages: [[UInt8]] = []
        var segmentIndex = 0
        var byteIndex = 0
        while segmentIndex < segments.count {
            let chunk = Array(segments[segmentIndex..<min(segmentIndex + maxPageSegments, segments.count)])
            let bodyLength = chunk.reduce(0) { $0 + Int($1) }
            let isLast = segmentIndex + chunk.count == segments.count

            pages.append(page(
                headerType: pages.isEmpty ? 0 : continuedFlag,
                granule: isLast ? 0 : noPacketEndsHere,
                serial: serial,
                sequence: firstSequence + UInt32(pages.count),
                segments: chunk,
                body: Array(packet[byteIndex..<byteIndex + bodyLength])
            ))
            segmentIndex += chunk.count
            byteIndex += bodyLength
        }
        return pages
    }

    private static func page(
        headerType: UInt8,
        granule: UInt64,
        serial: UInt32,
        sequence: UInt32,
        segments: [UInt8],
        body: [UInt8]
    ) -> [UInt8] {
        var bytes = capturePattern + [0, headerType]
        bytes += littleEndian(granule) + littleEndian(serial) + littleEndian(sequence)
        bytes += [0, 0, 0, 0, UInt8(segments.count)]
        bytes += segments + body
        bytes.replaceSubrange(22..<26, with: littleEndian(checksum(bytes)))
        return bytes
    }

    // MARK: - Byte helpers

    /// CRC-32 as Ogg defines it: polynomial 0x04C11DB7, no reflection, no final XOR.
    static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0
        for byte in bytes {
            crc = (crc << 8) ^ crcTable[Int((crc >> 24) ^ UInt32(byte))]
        }
        return crc
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        var value = UInt32(index) << 24
        for _ in 0..<8 {
            value = (value & 0x8000_0000) != 0 ? (value << 1) ^ 0x04C1_1DB7 : value << 1
        }
        return value
    }

    private static func littleEndian<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        (0..<(T.bitWidth / 8)).map { UInt8(truncatingIfNeeded: value >> T(8 * $0)) }
    }

    private static func integer(_ bytes: [UInt8], at offset: Int, count: Int) -> UInt64 {
        (0..<count).reduce(0) { $0 | (UInt64(bytes[offset + $1]) << UInt64(8 * $1)) }
    }
}
