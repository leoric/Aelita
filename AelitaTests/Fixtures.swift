//
// Minimal audio files built in code, so the tests need no binary resources. The "audio" is a
// byte pattern: the writers never decode it, they only have to leave it alone.
//

import Foundation
import XCTest
@testable import Aelita

enum Fixture: String, CaseIterable {
    case flac, m4a, alac, mp3, opus

    static let audio: [UInt8] = [0xFF, 0xFB] + (0..<4000).map { UInt8($0 % 251) }

    var data: Data {
        switch self {
        case .flac: return Data(Self.flacBytes)
        case .m4a, .alac: return Data(Self.m4aBytes(fragmented: false))
        case .mp3: return Data(Self.mp3Bytes)
        case .opus: return Data(Self.opusBytes)
        }
    }

    private static func bigEndian(_ value: Int) -> [UInt8] {
        [24, 16, 8, 0].map { UInt8((value >> $0) & 0xFF) }
    }

    private static func littleEndian(_ value: Int) -> [UInt8] {
        bigEndian(value).reversed()
    }

    private static var flacBytes: [UInt8] {
        func string(_ value: String) -> [UInt8] {
            littleEndian(value.utf8.count) + Array(value.utf8)
        }
        let comments = string("fixture") + littleEndian(2) + string("TITLE=Old") + string("COMMENT=keep")
        let streamInfo: [UInt8] = [0, 0, 0, 34] + [UInt8](repeating: 0, count: 34)
        let commentHeader: [UInt8] = [0x84] + bigEndian(comments.count).dropFirst()
        return Array("fLaC".utf8) + streamInfo + commentHeader + comments + audio
    }

    struct OggPage {
        var sequence: UInt32
        var granule: UInt64
        var body: [UInt8]
        var checksumIsValid: Bool
    }

    private static func ogg(_ bytes: [UInt8], at offset: Int, count: Int) -> UInt64 {
        (0..<count).reduce(0) { $0 | (UInt64(bytes[offset + $1]) << UInt64(8 * $1)) }
    }

    /// Splits an Ogg file into pages. Stops at the first thing that isn't one.
    static func oggPages(in bytes: [UInt8]) -> [OggPage] {
        var pages: [OggPage] = []
        var offset = 0
        while offset + 27 <= bytes.count, Array(bytes[offset..<offset + 4]) == Array("OggS".utf8) {
            let segmentCount = Int(bytes[offset + 26])
            let tableEnd = offset + 27 + segmentCount
            guard tableEnd <= bytes.count else { break }
            let bodyLength = bytes[offset + 27..<tableEnd].reduce(0) { $0 + Int($1) }
            guard tableEnd + bodyLength <= bytes.count else { break }

            var page = Array(bytes[offset..<tableEnd + bodyLength])
            let stored = UInt32(ogg(page, at: 22, count: 4))
            page.replaceSubrange(22..<26, with: [0, 0, 0, 0])
            pages.append(OggPage(
                sequence: UInt32(ogg(bytes, at: offset + 18, count: 4)),
                granule: ogg(bytes, at: offset + 6, count: 8),
                body: Array(bytes[tableEnd..<tableEnd + bodyLength]),
                checksumIsValid: OpusTagWriter.checksum(page) == stored
            ))
            offset = tableEnd + bodyLength
        }
        return pages
    }

    /// An Ogg Opus file: identification header, OpusTags, then two pages of "audio".
    private static var opusBytes: [UInt8] {
        func string(_ value: String) -> [UInt8] {
            littleEndian(value.utf8.count) + Array(value.utf8)
        }
        func page(type: UInt8, granule: UInt64, sequence: Int, body: [UInt8]) -> [UInt8] {
            let segments = [UInt8](repeating: 255, count: body.count / 255) + [UInt8(body.count % 255)]
            var bytes = Array("OggS".utf8) + [0, type]
            bytes += (0..<8).map { UInt8((granule >> UInt64(8 * $0)) & 0xFF) }
            bytes += littleEndian(1) + littleEndian(sequence) + [0, 0, 0, 0]
            bytes += [UInt8(segments.count)] + segments + body
            bytes.replaceSubrange(22..<26, with: littleEndian(Int(OpusTagWriter.checksum(bytes))))
            return bytes
        }

        let head = Array("OpusHead".utf8) + [1, 2] + [0x38, 0x01] + littleEndian(48_000) + [0, 0, 0]
        let tags = Array("OpusTags".utf8) + string("fixture") + littleEndian(2)
            + string("TITLE=Old") + string("COMMENT=keep")
        let half = audio.count / 2
        return page(type: 0x02, granule: 0, sequence: 0, body: head)
            + page(type: 0, granule: 0, sequence: 1, body: tags)
            + page(type: 0, granule: 960, sequence: 2, body: Array(audio[..<half]))
            + page(type: 0x04, granule: 1920, sequence: 3, body: Array(audio[half...]))
    }

    private static func atom(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        bigEndian(payload.count + 8) + type.unicodeScalars.map { UInt8($0.value) } + payload
    }

    /// `moov` comes before `mdat`, so growing the tags has to move the audio.
    static func m4aBytes(fragmented: Bool) -> [UInt8] {
        let type = atom("ftyp", Array("M4A ".utf8) + [0, 0, 0, 0] + Array("M4A isom".utf8))

        func movie(audioOffset: Int) -> [UInt8] {
            let offsets = atom("stco", [0, 0, 0, 0] + bigEndian(1) + bigEndian(audioOffset))
            let track = atom("trak", atom("mdia", atom("minf", atom("stbl", offsets))))
            func item(_ name: String, _ value: String) -> [UInt8] {
                atom(name, atom("data", [0, 0, 0, 1, 0, 0, 0, 0] + Array(value.utf8)))
            }
            let handler = atom("hdlr", [UInt8](repeating: 0, count: 8) + Array("mdirappl".utf8)
                + [UInt8](repeating: 0, count: 9))
            let list = atom("ilst", item("©nam", "Old") + item("©cmt", "keep"))
            return atom("moov", track + atom("udta", atom("meta", [0, 0, 0, 0] + handler + list)))
        }

        let fragment = fragmented ? atom("moof", []) : []
        let audioOffset = type.count + movie(audioOffset: 0).count + fragment.count + 8
        return type + movie(audioOffset: audioOffset) + fragment + atom("mdat", audio)
    }

    private static var mp3Bytes: [UInt8] {
        func frame(_ id: String, _ payload: [UInt8]) -> [UInt8] {
            Array(id.utf8) + bigEndian(payload.count) + [0, 0] + payload
        }
        let frames = frame("TIT2", [0] + Array("Old".utf8))
            + frame("COMM", [0] + Array("eng".utf8) + [0] + Array("keep".utf8))
        // ID3v2.3 header with a syncsafe size.
        let size = [21, 14, 7, 0].map { UInt8((frames.count >> $0) & 0x7F) }
        return Array("ID3".utf8) + [3, 0, 0] + size + frames + audio
    }
}

/// A temporary directory per test.
class TemporaryDirectoryTestCase: XCTestCase {
    private(set) var directory = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("AelitaTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func makeFile(_ fixture: Fixture) throws -> URL {
        let url = directory.appendingPathComponent("\(UUID().uuidString).\(fixture.rawValue)")
        try fixture.data.write(to: url)
        return url
    }

    func contains(_ url: URL, _ text: String) throws -> Bool {
        try Data(contentsOf: url).range(of: Data(text.utf8)) != nil
    }

    func assertAudioIntact(_ url: URL, _ fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) throws {
        let data = [UInt8](try Data(contentsOf: url))
        switch fixture {
        case .flac, .mp3:
            XCTAssertEqual(Array(data.suffix(Fixture.audio.count)), Fixture.audio, "audio", file: file, line: line)
        case .opus:
            let pages = Fixture.oggPages(in: data)
            XCTAssertTrue(pages.allSatisfy(\.checksumIsValid), "checksums", file: file, line: line)
            XCTAssertEqual(pages.map(\.sequence), (0..<UInt32(pages.count)).map { $0 }, "sequence", file: file, line: line)
            // Header pages have granule position 0 (or -1 while the tags continue).
            let audio = pages.filter { $0.granule != 0 && $0.granule != .max }.flatMap(\.body)
            XCTAssertEqual(audio, Fixture.audio, "audio", file: file, line: line)
        case .m4a, .alac:
            // The chunk offset table must still point at the audio.
            let marker = try XCTUnwrap(Data(data).range(of: Data("stco".utf8)), file: file, line: line)
            let entry = marker.upperBound + 8
            let offset = data[entry..<entry + 4].reduce(0) { ($0 << 8) | Int($1) }
            XCTAssertEqual(
                Array(data.dropFirst(offset).prefix(Fixture.audio.count)),
                Fixture.audio,
                "audio",
                file: file,
                line: line
            )
        }
    }
}
