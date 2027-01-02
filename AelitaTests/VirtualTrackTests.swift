import Foundation
import XCTest

@testable import Aelita

final class VirtualTrackTests: XCTestCase {
    private let sheet = """
    REM GENRE Rock
    REM DATE 1999
    PERFORMER "The Band"
    TITLE "Whole Disc"
    FILE "Whole Disc.wav" WAVE
      TRACK 01 AUDIO
        TITLE "One"
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        TITLE "Two"
        PERFORMER "Guest"
        INDEX 00 03:58:00
        INDEX 01 04:00:37
      TRACK 03 AUDIO
        TITLE "Three"
        INDEX 01 101:00:00
    """

    private func file(_ path: String) -> URL {
        URL(fileURLWithPath: path, isDirectory: false)
    }

    private func plan(_ sheets: [String: String], _ audio: [String]) -> CuePlan {
        CuePlanner.plan(
            cueFiles: sheets.keys.sorted().map(file),
            audioFiles: audio.map(file),
            read: { sheets[$0.path].map { Data($0.utf8) } }
        )
    }

    func testParsesFieldsAndTimes() {
        let parsed = CueSheet.parse(sheet.replacingOccurrences(of: "\n", with: "\r\n"))
        XCTAssertEqual(parsed.title, "Whole Disc")
        XCTAssertEqual(parsed.rem["DATE"], "1999")
        XCTAssertEqual(parsed.tracks.map(\.startMs), [0, 240_493, 6_060_000])
        XCTAssertEqual(parsed.tracks[1].performer, "Guest")
    }

    func testPregapInThePreviousFileBelongsToTheFileOfIndexOne() {
        let parsed = CueSheet.parse("""
        FILE "01.wav" WAVE
          TRACK 01 AUDIO
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            INDEX 00 03:00:00
        FILE "02.wav" WAVE
            INDEX 01 00:00:00
        """)
        XCTAssertEqual(parsed.tracks.map(\.fileName), ["01.wav", "02.wav"])
    }

    func testDecodesLegacyCodePages() throws {
        let samples: [(String, String.Encoding)] = [
            ("TITLE \"Группа крови\"", .windowsCP1251),
            ("TITLE \"Café à Paris, señor\"", .windowsCP1252),
            ("TITLE \"さくらの歌\"", .shiftJIS)
        ]
        for (text, encoding) in samples {
            XCTAssertEqual(CueSheet.decode(try XCTUnwrap(text.data(using: encoding))), text)
        }
    }

    func testSheetHidesDiscImagesButNotOtherFormats() {
        let result = plan(
            ["/m/a/album.cue": sheet],
            ["/m/a/Whole Disc.flac", "/m/a/bonus.flac", "/m/a/x.mp3", "/m/b/y.flac"]
        )
        XCTAssertEqual(result.hidden, ["/m/a/Whole Disc.flac", "/m/a/bonus.flac"])
        XCTAssertEqual(result.tracks.map(\.endMs), [240_493, 6_060_000, nil])
        XCTAssertEqual(result.tracks[1].url.path, "/m/a/album.cue/02.flac")
    }

    func testTwoSheetsForOneImageCountOnce() {
        let result = plan(["/m/a/disc.cue": sheet, "/m/a/disc.ape.cue": sheet], ["/m/a/disc.ape"])
        XCTAssertEqual(result.tracks.count, 3)
    }

    func testSheetThatMatchesNothingHidesNothing() {
        let result = plan(["/m/a/broken.cue": sheet], ["/m/a/one.flac", "/m/a/two.flac"])
        XCTAssertTrue(result.tracks.isEmpty)
        XCTAssertTrue(result.hidden.isEmpty)
    }

    func testSheetWithOneFilePerTrackLeavesTheFilesAlone() {
        let perTrack = """
        FILE "01.wav" WAVE
          TRACK 01 AUDIO
            INDEX 01 00:00:00
        FILE "02.wav" WAVE
          TRACK 02 AUDIO
            INDEX 01 00:00:00
        """
        let result = plan(["/m/a/album.cue": perTrack], ["/m/a/01.flac", "/m/a/02.flac"])
        XCTAssertTrue(result.tracks.isEmpty)
        XCTAssertTrue(result.hidden.isEmpty)
    }

    func testVirtualTracksAreNotWritable() {
        var track = Track(url: file("/m/a/album.cue/02.flac"))
        track.source = .cue(audioPath: "/m/a/disc.flac", startMs: 1000, endMs: 3000)
        XCTAssertFalse(track.isWritable)
        XCTAssertFalse(TagWriter.supports(url: track.url))
        XCTAssertEqual(track.playbackURL.path, "/m/a/disc.flac")
        XCTAssertEqual(track.containingDirectory.path, "/m/a")
        XCTAssertEqual(track.segment?.duration(in: 10), 2)
    }

    func testContiguityNeedsTheSameFileAndNoGap() {
        var first = Track(url: file("/m/a/album.cue/01.flac"))
        var second = Track(url: file("/m/a/album.cue/02.flac"))
        first.source = .cue(audioPath: "/m/a/disc.flac", startMs: 0, endMs: 5)
        second.source = .cue(audioPath: "/m/a/disc.flac", startMs: 5, endMs: nil)
        XCTAssertTrue(first.isContinued(by: second))
        XCTAssertFalse(second.isContinued(by: first))

        second.source = .cue(audioPath: "/m/a/disc.flac", startMs: 6, endMs: nil)
        XCTAssertFalse(first.isContinued(by: second), "a gap")
        second.source = .cue(audioPath: "/m/a/other.flac", startMs: 5, endMs: nil)
        XCTAssertFalse(first.isContinued(by: second), "another file")
    }

    func testTheSheetNamedAfterItsAudioWins() {
        let text = sheet.replacingOccurrences(of: "Whole Disc.wav", with: "disc.wav")
        // "a.cue" sorts first, so only the naming rule can make "disc.cue" win.
        let result = plan(["/m/a/a.cue": text, "/m/a/disc.cue": text], ["/m/a/disc.ape"])
        XCTAssertEqual(result.tracks.map(\.cueURL.lastPathComponent), ["disc.cue", "disc.cue", "disc.cue"])
    }

    func testDataTracksAreLeftOut() {
        let parsed = CueSheet.parse("""
        FILE "disc.bin" BINARY
          TRACK 01 MODE1/2352
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            INDEX 01 01:00:00
        """)
        XCTAssertEqual(parsed.tracks.map(\.number), [2])
    }

    func testMissingOrInvalidIndexes() {
        let parsed = CueSheet.parse("""
        FILE "disc.wav" WAVE
          TRACK 01 AUDIO
            INDEX 00 00:02:00
          TRACK 02 AUDIO
            INDEX 01 00:61:00
          TRACK 03 AUDIO
        """)
        XCTAssertEqual(parsed.tracks.map(\.number), [1])
        XCTAssertEqual(parsed.tracks.map(\.startMs), [2000])
        XCTAssertNil(CueSheet.milliseconds(fromTimestamp: "00:00:75"))
        XCTAssertNil(CueSheet.milliseconds(fromTimestamp: "00:00"))
    }

    func testByteOrderMarkIsStripped() {
        let data = Data([0xEF, 0xBB, 0xBF]) + Data("TITLE x".utf8)
        XCTAssertEqual(CueSheet.decode(data), "TITLE x")
    }

    func testRelativeBackslashPathIsFollowed() {
        let text = #"""
        FILE "CD1\disc.wav" WAVE
          TRACK 01 AUDIO
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            INDEX 01 01:00:00
        """#
        let result = plan(["/m/a/album.cue": text], ["/m/a/CD1/disc.flac"])
        XCTAssertEqual(result.tracks.map(\.audioURL.path), ["/m/a/CD1/disc.flac", "/m/a/CD1/disc.flac"])
    }

    func testOneSheetCanCoverSeveralImages() {
        let text = """
        FILE "one.wav" WAVE
          TRACK 01 AUDIO
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            INDEX 01 01:00:00
        FILE "two.wav" WAVE
          TRACK 03 AUDIO
            INDEX 01 00:00:00
          TRACK 04 AUDIO
            INDEX 01 02:00:00
        """
        let result = plan(["/m/a/album.cue": text], ["/m/a/one.flac", "/m/a/two.flac"])
        XCTAssertEqual(result.tracks.map(\.endMs), [60_000, nil, 120_000, nil])
        XCTAssertEqual(result.hidden, ["/m/a/one.flac", "/m/a/two.flac"])
    }

    func testUnreadableSheetIsReported() {
        let result = CuePlanner.plan(cueFiles: [file("/m/a/album.cue")], audioFiles: [], read: { _ in nil })
        XCTAssertEqual(result.unreadable, ["/m/a/album.cue"])
        XCTAssertTrue(result.tracks.isEmpty)
    }

    func testEditingAServerKeepsItsKey() throws {
        let account = SubsonicAccount(address: try XCTUnwrap(URL(string: "http://old:4533")), username: "a")
        let edited = account.updating(address: try XCTUnwrap(URL(string: "https://new")), username: "b")
        XCTAssertEqual(edited.key, account.key)
        XCTAssertEqual(edited.directory, account.directory)
        XCTAssertEqual(edited.username, "b")
    }

    func testSongFileNameIdentifiesTheTrack() {
        XCTAssertEqual(SubsonicSong(id: "x1", title: "t", suffix: "FLAC").fileName, "x1.flac")
        XCTAssertEqual(SubsonicSong(id: "x2", title: "t").fileName, "x2.mp3")
    }

    func testServerAddressesAndErrors() {
        XCTAssertEqual(SubsonicClient.baseURL(from: " nas.local:4533/ ")?.absoluteString, "http://nas.local:4533")
        XCTAssertNil(SubsonicClient.baseURL(from: "ftp://nas.local"))
        let failure = Data(#"{"subsonic-response":{"status":"failed","error":{"message":"Wrong"}}}"#.utf8)
        XCTAssertThrowsError(try SubsonicClient.decode(failure))
    }
}
