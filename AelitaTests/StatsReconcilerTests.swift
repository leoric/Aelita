import XCTest
@testable import Aelita

final class StatsReconcilerTests: XCTestCase {
    private func merge(
        _ library: LibraryStats,
        base: TrackStats = TrackStats(),
        file: TrackStats,
        policy: ConflictPolicy = .library
    ) -> LibraryStats {
        StatsReconciler.merge(library: library, base: base, file: file, policy: policy)
    }

    func testOnlyFileChanged() {
        let merged = merge(LibraryStats(rating: 2), base: TrackStats(rating: 2), file: TrackStats(rating: 5))
        XCTAssertEqual(merged.rating, 5)
    }

    func testOnlyLibraryChanged() {
        let merged = merge(LibraryStats(rating: 4), base: TrackStats(rating: 2), file: TrackStats(rating: 2))
        XCTAssertEqual(merged.rating, 4)
    }

    func testConflictFollowsPolicy() {
        let library = LibraryStats(rating: 4)
        let base = TrackStats(rating: 2)
        let file = TrackStats(rating: 1)
        XCTAssertEqual(merge(library, base: base, file: file, policy: .library).rating, 4)
        XCTAssertEqual(merge(library, base: base, file: file, policy: .file).rating, 1)
    }

    func testMissingFieldErasesNothing() {
        let library = LibraryStats(rating: 4, playCount: 3, lastPlayed: Date(), isFavorite: true)
        let base = TrackStats(rating: 4, playCount: 3, isFavorite: true)
        XCTAssertEqual(merge(library, base: base, file: TrackStats(), policy: .file), library)
    }

    func testPlaysFromBothSidesAddUp() {
        let merged = merge(LibraryStats(playCount: 7), base: TrackStats(playCount: 5), file: TrackStats(playCount: 8))
        XCTAssertEqual(merged.playCount, 10)
    }

    func testFirstSyncTakesHigherPlayCount() {
        XCTAssertEqual(merge(LibraryStats(playCount: 3), file: TrackStats(playCount: 9)).playCount, 9)
    }

    func testLaterPlayDateWins() {
        let old = Date(timeIntervalSince1970: 1_000)
        let new = Date(timeIntervalSince1970: 2_000)
        XCTAssertEqual(merge(LibraryStats(lastPlayed: old), file: TrackStats(lastPlayed: new)).lastPlayed, new)
        XCTAssertEqual(merge(LibraryStats(lastPlayed: new), file: TrackStats(lastPlayed: old)).lastPlayed, new)
    }

    func testStaleness() {
        let stats = LibraryStats(rating: 3)
        XCTAssertFalse(StatsReconciler.isStale(TrackStats(), comparedTo: stats))
        XCTAssertTrue(StatsReconciler.isStale(TrackStats(rating: 1), comparedTo: stats))
        XCTAssertEqual(StatsReconciler.differences(from: TrackStats(), to: stats).rating, 3)
        XCTAssertNil(StatsReconciler.differences(from: TrackStats(), to: stats).playCount)
    }
}
