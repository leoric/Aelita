import GRDB
import XCTest
@testable import Aelita

final class ExploreFolderKindTests: XCTestCase {
    func testRecognisesExplrFolderNames() {
        XCTAssertEqual(ExploreFolderKind.kind(forFolderName: "Weekly-Exploration"), .weeklyExploration)
        XCTAssertEqual(ExploreFolderKind.kind(forFolderName: "Weekly-Exploration-2026-Week48"), .weeklyExploration)
        XCTAssertEqual(ExploreFolderKind.kind(forFolderName: "weekly jams 2026-11-26"), .weeklyJams)
        XCTAssertEqual(ExploreFolderKind.kind(forFolderName: "Daily_Jams-2026-12-20"), .dailyJams)
        XCTAssertEqual(ExploreFolderKind.kind(forFolderName: "On-Repeat"), .onRepeat)
        XCTAssertEqual(ExploreFolderKind.kind(forFolderName: "Fresh-Releases-2026-Week50"), .freshReleases)
    }

    func testIgnoresOtherFolders() {
        XCTAssertNil(ExploreFolderKind.kind(forFolderName: "Weekly"))
        XCTAssertNil(ExploreFolderKind.kind(forFolderName: "My Weekly-Exploration"))
        XCTAssertNil(ExploreFolderKind.kind(forFolderName: "Weekly-Explorations-Archive"))
    }

    func testSuffix() {
        XCTAssertEqual(ExploreFolderKind.suffix(ofFolderName: "Weekly-Exploration-2026-Week48", kind: .weeklyExploration), "2026 week48")
        XCTAssertNil(ExploreFolderKind.suffix(ofFolderName: "Weekly-Exploration", kind: .weeklyExploration))
    }

    func testLikePatternMatchesRootLevelFoldersOnly() throws {
        let queue = try DatabaseQueue()
        let root = "/Users/me/Music_100%"
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE t (path TEXT)")
            for path in [
                "\(root)/Weekly-Exploration-2026-Week48/Artist/Album/a.mp3",
                "\(root)/weekly exploration/b.mp3",
                "\(root)/Other/Weekly-Exploration/c.mp3",
                "\(root)/Daily-Jams/d.mp3",
                "/Users/me/Music_1000/Weekly-Exploration/e.mp3"
            ] {
                try db.execute(sql: "INSERT INTO t VALUES (?)", arguments: [path])
            }
        }
        let matches = try queue.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT path FROM t WHERE path LIKE ? ESCAPE '\\' ORDER BY path",
                arguments: [ExploreFolderKind.weeklyExploration.likePattern(root: root)]
            )
        }
        XCTAssertEqual(matches.count, 2)
        XCTAssertTrue(matches.allSatisfy { $0.hasPrefix(root + "/") })
    }

    func testInfoDetailLine() {
        let info = ExploreFolderInfo(
            kind: .dailyJams, folderName: "Daily-Jams-2026-12-20", path: "/m/Daily-Jams-2026-12-20",
            trackCount: 12, newestTrackAdded: Date()
        )
        XCTAssertTrue(info.detail.hasSuffix("12 tracks"))
        XCTAssertTrue(info.detail.hasPrefix("2026 12 20"))
    }
}

final class ExtendedMetadataMusicBrainzTests: XCTestCase {
    /// Explr's `explr_library` view extracts the recording ID with this key.
    func testRecordingIdKeepsItsJSONKey() throws {
        var extended = ExtendedMetadata()
        extended.musicBrainzTrackId = "rec"
        let json = try XCTUnwrap(extended.toJSON())
        XCTAssertTrue(json.contains("\"musicBrainzTrackId\":\"rec\""))
        XCTAssertEqual(ExtendedMetadata.fromJSON(json)?.musicBrainzTrackId, "rec")
    }
}
