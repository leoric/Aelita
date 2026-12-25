import Foundation
import Testing
@testable import Aelita

@Suite("ConsolidationJournal")
struct ConsolidationJournalTests {
    private func move(_ id: Int64, _ from: String, _ to: String) -> ConsolidationJournal.Move {
        ConsolidationJournal.Move(trackId: id, folderId: 7, source: from, destination: to)
    }

    private func log(_ lines: String...) -> String {
        lines.joined(separator: "\n") + "\n"
    }

    @Test("a batch that began but never committed is reported with its moves")
    func openBatch() {
        let text = log(
            "# header",
            "BEGIN\t1\tAlbum A",
            "MOVE\t1\t7\t/m/a.mp3\t/m/A/a.mp3",
            "COMMIT\t1",
            "BEGIN\t2\tAlbum B",
            "MOVE\t2\t7\t/m/b.mp3\t/m/B/b.mp3",
            "MOVE\t3\t7\t/m/c.mp3\t/m/B/c.mp3"
        )
        let result = ConsolidationJournal.parse(text)
        #expect(result.openBatch == 2)
        #expect(result.openBatchMoves == [move(2, "/m/b.mp3", "/m/B/b.mp3"), move(3, "/m/c.mp3", "/m/B/c.mp3")])
    }

    @Test("committed and reverted batches leave nothing to recover")
    func nothingOpen() {
        let text = log(
            "BEGIN\t1\tA", "MOVE\t1\t7\t/a\t/b", "COMMIT\t1",
            "BEGIN\t2\tB", "MOVE\t2\t7\t/c\t/d", "REVERT\t2"
        )
        let result = ConsolidationJournal.parse(text)
        #expect(result.openBatch == nil)
        #expect(result.openBatchMoves.isEmpty)
    }

    @Test("tabs, newlines and backslashes in paths survive a round trip")
    func escaping() {
        let path = "/m/odd\tname\nwith\\slash.mp3"
        #expect(ConsolidationJournal.unescape(ConsolidationJournal.escape(path)) == path)
        let text = log("BEGIN\t1\tx", "MOVE\t1\t7\t\(ConsolidationJournal.escape(path))\t/m/new.mp3")
        #expect(ConsolidationJournal.parse(text).openBatchMoves == [move(1, path, "/m/new.mp3")])
    }

    @Test("the library folders written at the start are read back")
    func roots() {
        let text = log("ROOT\t1\t/m/Library", "ROOT\t2\t/m/Other", "BEGIN\t1\tA")
        #expect(ConsolidationJournal.parse(text).roots == [1: "/m/Library", 2: "/m/Other"])
    }
}
