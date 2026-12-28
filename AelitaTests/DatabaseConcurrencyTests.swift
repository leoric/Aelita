import Foundation
import GRDB
import Testing

@testable import Aelita

@Suite("Database concurrency")
struct DatabaseConcurrencyTests {
    private func makeLibrary() throws -> (manager: DatabaseManager, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pool = try DatabaseManager.makePool(path: directory.appendingPathComponent("test.db").path)
        return (try DatabaseManager(dbQueue: pool), directory)
    }

    @Test("a read doesn't wait for a write in progress and sees only committed rows")
    func readDuringWrite() throws {
        let (manager, directory) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let count: @Sendable (Database) throws -> Int = { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM folders") ?? 0
        }

        try manager.dbQueue.write { db in
            try db.execute(
                sql: "INSERT INTO folders (name, path, date_added, date_updated) VALUES ('a', '/a', ?, ?)",
                arguments: [Date(), Date()]
            )
            // On a serialized queue this nested read would trap instead of returning.
            let duringWrite = try manager.dbQueue.read(count)
            #expect(duringWrite == 0)
        }
        let afterWrite = try manager.dbQueue.read(count)
        #expect(afterWrite == 1)
    }

    @Test("read-only connections have the app's SQL functions")
    func functionsOnReaders() throws {
        let (manager, directory) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }

        let (folded, matched) = try manager.dbQueue.read { db in
            (
                try String.fetchOne(db, sql: "SELECT search_fold('AC/DC')"),
                try Bool.fetchOne(db, sql: "SELECT 'abc' REGEXP '^a'")
            )
        }
        #expect(folded == "ac dc")
        #expect(matched == true)
    }
}
