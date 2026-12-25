import XCTest
@testable import Aelita

final class TrackTrimTests: TemporaryDirectoryTestCase {
    func testInputParsing() {
        XCTAssertEqual(TrackTrim.milliseconds(fromInput: "15"), 15_000)
        XCTAssertEqual(TrackTrim.milliseconds(fromInput: "15.25"), 15_250)
        XCTAssertEqual(TrackTrim.milliseconds(fromInput: "1:05.5"), 65_500)
        XCTAssertEqual(TrackTrim.milliseconds(fromInput: "90"), 90_000)
        XCTAssertEqual(TrackTrim.milliseconds(fromInput: "1:5"), 65_000)
        for bad in ["", "abc", "1:60", "1:2:3", "-1", "1.2345", "1.", ":5"] {
            XCTAssertNil(TrackTrim.milliseconds(fromInput: bad), bad)
        }
    }

    func testDisplayText() {
        XCTAssertEqual(TrackTrim.displayText(0), "0:00")
        XCTAssertEqual(TrackTrim.displayText(5_000), "0:05")
        XCTAssertEqual(TrackTrim.displayText(15_250), "0:15.250")
        XCTAssertEqual(TrackTrim.displayText(75_000), "1:15")
    }

    func testTagValuesAndAliases() {
        let trim = TrackTrim(tags: ["iTunesStartTime": ["15250"], "ENDTIME": ["200.5"]])
        XCTAssertEqual(trim, TrackTrim(startMs: 15_250, endMs: 200_500))
        XCTAssertEqual(TrackTrim(startMs: 2_000, endMs: 1_000), TrackTrim(startMs: 2_000))
        XCTAssertEqual(TrackTrim(startMs: 10_000, endMs: 60_000).playDuration(of: 100), 50)
    }

    func testTagRoundTripAndRemoval() throws {
        let trim = TrackTrim(startMs: 15_250, endMs: 200_000)
        for fixture in Fixture.allCases {
            let url = try makeFile(fixture)
            try TagWriter.applyTrim(trim, to: url)
            XCTAssertEqual(try TagWriter.loadTrim(from: url), trim, "\(fixture)")
            XCTAssertTrue(try contains(url, "15.250"), "\(fixture)")
            try assertAudioIntact(url, fixture)

            try TagWriter.applyTrim(TrackTrim(), to: url)
            XCTAssertEqual(try TagWriter.loadTrim(from: url), TrackTrim(), "\(fixture)")
            XCTAssertFalse(try contains(url, "15.250"), "\(fixture)")
            try assertAudioIntact(url, fixture)
        }
    }
}
