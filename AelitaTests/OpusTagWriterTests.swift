import XCTest
@testable import Aelita

final class OpusTagWriterTests: TemporaryDirectoryTestCase {
    func testTagsThatFitAreWrittenInPlace() throws {
        let url = try makeFile(.opus)
        // Longer than the fixture's "Old": a same-length edit would fit exactly and add no padding.
        _ = try TagWriter.apply(TagEdit(title: "A longer title"), to: url)   // adds padding
        let size = try Data(contentsOf: url).count

        _ = try TagWriter.apply(TagEdit(title: "Another, different title"), to: url)
        XCTAssertEqual(try Data(contentsOf: url).count, size)
        XCTAssertTrue(try contains(url, "Another, different title"))
        try assertAudioIntact(url, .opus)
    }

    func testTagsSpanningSeveralPagesRenumberTheAudioPages() throws {
        // More than 255 * 255 bytes: the OpusTags packet needs a second page.
        let huge = String(repeating: "x", count: 70_000)
        let url = try makeFile(.opus)
        let snapshot = try TagWriter.apply(TagEdit(title: huge), to: url)

        let pages = Fixture.oggPages(in: [UInt8](try Data(contentsOf: url)))
        XCTAssertEqual(pages.count, 5)
        XCTAssertTrue(try contains(url, "COMMENT=keep"))
        try assertAudioIntact(url, .opus)

        // Undoing keeps the page layout (the packet's padding absorbs the shrink).
        try TagWriter.restore(snapshot, to: url)
        XCTAssertFalse(try contains(url, huge))
        try assertAudioIntact(url, .opus)
    }

    func testFollowingChainedStreamIsCopiedUntouched() throws {
        let url = try makeFile(.opus)
        let first = [UInt8](try Data(contentsOf: url))
        let second = Self.withSerial(0x1234_5678, first)
        try Data(first + second).write(to: url)

        // Forces the header from two pages to three, which renumbers what follows it.
        _ = try TagWriter.apply(TagEdit(title: String(repeating: "x", count: 70_000)), to: url)

        let bytes = [UInt8](try Data(contentsOf: url))
        let pages = Fixture.oggPages(in: bytes)
        XCTAssertTrue(pages.allSatisfy(\.checksumIsValid))
        XCTAssertEqual(pages.map(\.sequence), [0, 1, 2, 3, 4, 0, 1, 2, 3])
        XCTAssertEqual(Array(bytes.suffix(second.count)), second)
    }

    func testOtherCommentsSurvive() throws {
        let url = try makeFile(.opus)
        _ = try TagWriter.apply(TagEdit(artist: "A"), to: url)
        XCTAssertTrue(try contains(url, "COMMENT=keep"))
        XCTAssertTrue(try contains(url, "ARTIST=A"))
    }

    func testSeveralArtistsBecomeSeveralComments() throws {
        for fixture in [Fixture.flac, .opus] {
            let url = try makeFile(fixture)
            _ = try TagWriter.apply(TagEdit(artist: "First; Second"), to: url)

            XCTAssertTrue(try contains(url, "ARTIST=First"), "\(fixture)")
            XCTAssertTrue(try contains(url, "ARTIST=Second"), "\(fixture)")
            XCTAssertFalse(try contains(url, "First; Second"), "\(fixture)")
            try assertAudioIntact(url, fixture)
        }
    }

    /// Gives every page of an Ogg stream another serial number, fixing the checksums.
    private static func withSerial(_ serial: UInt32, _ bytes: [UInt8]) -> [UInt8] {
        var out = bytes
        var offset = 0
        while offset + 27 <= out.count {
            let segmentCount = Int(out[offset + 26])
            let bodyLength = out[offset + 27..<offset + 27 + segmentCount].reduce(0) { $0 + Int($1) }
            let length = 27 + segmentCount + bodyLength

            out.replaceSubrange(offset + 14..<offset + 18, with: (0..<4).map { UInt8((serial >> UInt32(8 * $0)) & 0xFF) })
            out.replaceSubrange(offset + 22..<offset + 26, with: [0, 0, 0, 0])
            let crc = OpusTagWriter.checksum(Array(out[offset..<offset + length]))
            out.replaceSubrange(offset + 22..<offset + 26, with: (0..<4).map { UInt8((crc >> UInt32(8 * $0)) & 0xFF) })
            offset += length
        }
        return out
    }

    func testCorruptChecksumLeavesFileUntouched() throws {
        let url = try makeFile(.opus)
        var bytes = [UInt8](try Data(contentsOf: url))
        // Flip a byte inside the OpusTags page.
        let marker = try XCTUnwrap(Data(bytes).range(of: Data("TITLE=Old".utf8)))
        bytes[marker.lowerBound] ^= 0xFF
        try Data(bytes).write(to: url)

        XCTAssertThrowsError(try TagWriter.apply(TagEdit(title: "New"), to: url))
        XCTAssertEqual([UInt8](try Data(contentsOf: url)), bytes)
    }
}
