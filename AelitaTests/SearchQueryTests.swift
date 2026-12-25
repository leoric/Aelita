import Foundation
import GRDB
import Testing
@testable import Aelita

@Suite("Library search")
struct SearchQueryTests {
    private func makeQueue() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try queue.write { db in
            DatabaseManager.registerSearchFunction(in: db)
            try db.execute(sql: """
                CREATE TABLE tracks (
                    id INTEGER PRIMARY KEY, title TEXT, artist TEXT, album TEXT,
                    album_artist TEXT, composer TEXT, genre TEXT, year TEXT
                )
                """)
            let rows: [(Int, String, String, String)] = [
                (1, "Dream a Little Dream of Me", "Ella Fitzgerald & Louis Armstrong", "Ella & Louis"),
                (2, "Don't Stop", "Fleetwood Mac", "Rumours"),
                (3, "Back in Black", "AC/DC", "Back in Black"),
                (4, "La Vie en rose", "Édith Piaf", "Récital")
            ]
            // One row goes in before the table exists, to cover the initial fill
            for row in rows {
                try db.execute(
                    sql: "INSERT INTO tracks(id, title, artist, album) VALUES (?, ?, ?, ?)",
                    arguments: [row.0, row.1, row.2, row.3]
                )
                if row.0 == 1 {
                    try DatabaseManager.createSearchTable(in: db)
                }
            }
        }
        return queue
    }

    private func search(_ text: String, in queue: DatabaseQueue? = nil) throws -> [Int64] {
        guard let query = DatabaseManager.buildSearchQuery(text) else { return [] }
        return try (queue ?? makeQueue()).read { db in
            try Int64.fetchAll(db, sql: query.sql + " ORDER BY track_id", arguments: query.arguments)
        }
    }

    @Test("text is found anywhere in a word")
    func middleOfWord() throws {
        #expect(try search("iaf") == [4])
        #expect(try search("itzger") == [1])
        #expect(try search("wood ours") == [2])
        #expect(try search("ia") == [4])
    }

    @Test("case, accents and punctuation are ignored")
    func normalization() throws {
        #expect(try search("EDITH") == [4])
        #expect(try search("récit") == [4])
        #expect(try search("Ella&Louis") == [1])
        #expect(try search("ella &") == [1])
        #expect(try search("ac/dc") == [3])
        #expect(try search("Don’t") == [2])
    }

    @Test("a single word does not match across two fields")
    func fieldBoundaries() throws {
        #expect(try search("stop-fleet").isEmpty)
    }

    @Test("a query without letters or digits has nothing to search", arguments: ["&", " ?! ", ""])
    func symbolsOnly(text: String) {
        #expect(DatabaseManager.buildSearchQuery(text) == nil)
    }

    @Test("edits and deletions are picked up")
    func staysInSync() throws {
        let queue = try makeQueue()
        try queue.write { db in
            try db.execute(sql: "UPDATE tracks SET artist = 'Björk' WHERE id = 4")
            try db.execute(sql: "DELETE FROM tracks WHERE id = 2")
        }
        #expect(try search("jor", in: queue) == [4])
        #expect(try search("piaf", in: queue).isEmpty)
        #expect(try search("fleet", in: queue).isEmpty)
    }
}
