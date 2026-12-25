import XCTest
@testable import Aelita

final class TagWriterTests: TemporaryDirectoryTestCase {
    private let edit = TagEdit(
        title: "New Title", artist: "Artist", album: "Album", albumArtist: "Album Artist",
        composer: "Composer", genre: "Jazz", year: "1999", trackNumber: "3", trackTotal: "12",
        discNumber: "1", discTotal: "2", compilation: true
    )

    private func compilationMarkers(_ fixture: Fixture) -> [String] {
        switch fixture {
        case .mp3: return ["TCMP", "ITUNESCOMPILATION"]
        case .flac, .opus: return ["COMPILATION=1", "ITUNESCOMPILATION=1"]
        case .m4a, .alac: return ["cpil"]
        }
    }

    func testEditKeepsOtherTagsAndAudio() throws {
        for fixture in Fixture.allCases {
            let url = try makeFile(fixture)
            _ = try TagWriter.apply(edit, to: url)

            XCTAssertTrue(try contains(url, "New Title"), "\(fixture)")
            XCTAssertTrue(try contains(url, "keep"), "\(fixture)")
            for marker in compilationMarkers(fixture) {
                XCTAssertTrue(try contains(url, marker), "\(fixture) \(marker)")
            }
            try assertAudioIntact(url, fixture)
        }
    }

    func testRestoreUndoesEdit() throws {
        for fixture in Fixture.allCases {
            let url = try makeFile(fixture)
            let snapshot = try TagWriter.apply(edit, to: url)
            try TagWriter.restore(snapshot, to: url)

            XCTAssertFalse(try contains(url, "New Title"), "\(fixture)")
            XCTAssertTrue(try contains(url, "Old"), "\(fixture)")
            for marker in compilationMarkers(fixture) {
                XCTAssertFalse(try contains(url, marker), "\(fixture) \(marker)")
            }
            try assertAudioIntact(url, fixture)
        }
    }

    func testLargeTagGrowsFile() throws {
        let long = String(repeating: "x", count: 20_000)
        for fixture in Fixture.allCases {
            let url = try makeFile(fixture)
            _ = try TagWriter.apply(TagEdit(title: long), to: url)

            XCTAssertTrue(try contains(url, long), "\(fixture)")
            try assertAudioIntact(url, fixture)

            // The padding added above absorbs a second edit in place.
            let size = try Data(contentsOf: url).count
            _ = try TagWriter.apply(TagEdit(title: "short"), to: url)
            XCTAssertEqual(try Data(contentsOf: url).count, size, "\(fixture)")
            try assertAudioIntact(url, fixture)
        }
    }

    func testStatisticsRoundTrip() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        for fixture in Fixture.allCases {
            let url = try makeFile(fixture)
            try TagWriter.applyStats(
                TrackStats(rating: 4, playCount: 7, lastPlayed: date, isFavorite: true),
                to: url
            )

            var stats = try TagWriter.loadStats(from: url)
            XCTAssertEqual(stats.rating, 4, "\(fixture)")
            XCTAssertEqual(stats.playCount, 7, "\(fixture)")
            XCTAssertEqual(stats.lastPlayed, date, "\(fixture)")
            XCTAssertEqual(stats.isFavorite, true, "\(fixture)")

            try TagWriter.applyStats(TrackStats(rating: 0, isFavorite: false), to: url)
            stats = try TagWriter.loadStats(from: url)
            XCTAssertNil(stats.rating, "\(fixture)")
            XCTAssertEqual(stats.isFavorite, false, "\(fixture)")
            XCTAssertEqual(stats.playCount, 7, "\(fixture)")
            try assertAudioIntact(url, fixture)
        }
    }

    func testUndoingTagEditKeepsStatistics() throws {
        for fixture in Fixture.allCases {
            let url = try makeFile(fixture)
            let snapshot = try TagWriter.apply(edit, to: url)
            try TagWriter.applyStats(TrackStats(playCount: 2, isFavorite: true), to: url)
            try TagWriter.restore(snapshot, to: url)

            let stats = try TagWriter.loadStats(from: url)
            XCTAssertEqual(stats.playCount, 2, "\(fixture)")
            XCTAssertEqual(stats.isFavorite, true, "\(fixture)")
        }
    }

    func testFragmentedM4AIsLeftUntouched() throws {
        let url = directory.appendingPathComponent("fragmented.m4a")
        let original = Data(Fixture.m4aBytes(fragmented: true))
        try original.write(to: url)

        XCTAssertThrowsError(try TagWriter.apply(edit, to: url))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testDamagedAndUnsupportedFilesAreLeftUntouched() throws {
        let junk = Data((0..<500).map { UInt8($0 % 13) })
        for name in ["a.flac", "a.m4a", "a.opus", "a.ogg"] {
            let url = directory.appendingPathComponent(name)
            try junk.write(to: url)

            XCTAssertThrowsError(try TagWriter.apply(edit, to: url), name)
            XCTAssertEqual(try Data(contentsOf: url), junk, name)
        }
    }

    func testStatisticsAreNotAddedToID3v1OnlyFile() throws {
        let url = directory.appendingPathComponent("v1.mp3")
        let original = Data(Fixture.audio + Array("TAG".utf8) + [UInt8](repeating: 0, count: 125))
        try original.write(to: url)

        try TagWriter.applyStats(TrackStats(playCount: 1), to: url)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
}
