//
// ArtworkStore.swift
//
// Content-addressed storage for cover art. Every distinct image is stored once in the `artwork`
// table, keyed by the SHA-256 of its bytes, and albums, artists and tracks hold an `artwork_id`
// pointing at it. The same cover used as an album cover, an artist fallback image and a track
// override therefore costs one blob plus a few integers instead of one blob per use.
//

import CryptoKit
import Foundation
import GRDB
import os

/// A cover that stays in the database until something needs its bytes. A row's picture is
/// only ever recompressed and ids are not reused until the database is erased, so the id
/// together with the erase count serves as a cache identity.
struct ArtworkReference: Sendable {
    let id: Int64
    let dbQueue: any DatabaseReader
    private let generation: Int

    init(id: Int64, dbQueue: any DatabaseReader) {
        self.id = id
        self.dbQueue = dbQueue
        generation = Self.currentGeneration.withLock { $0 }
    }

    private static let currentGeneration = OSAllocatedUnfairLock(initialState: 0)

    var identity: String { "\(ObjectIdentifier(dbQueue).hashValue)-\(generation)-\(id)" }

    /// Call after erasing a database: ids start over, so cached images must stop matching.
    static func invalidateIdentities() {
        currentGeneration.withLock { $0 += 1 }
    }

    /// Blocks on the database: keep off the main thread for more than a few images, and
    /// never call from inside a database access.
    func loadData() -> Data? {
        do {
            return try dbQueue.read { db in try ArtworkStore.data(id: id, in: db) }
        } catch {
            Logger.error("Failed to load artwork \(id): \(error)")
            return nil
        }
    }
}

enum ArtworkStore {
    // MARK: - Schema

    static func createTable(in db: Database) throws {
        try db.createTableIfNotExists("artwork") { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("hash", .text).notNull()
            t.column("data", .blob).notNull()
        }
    }

    /// `hash` serves interning; the reference indices serve `ON DELETE SET NULL` and orphan sweeps.
    static func createIndices(in db: Database) throws {
        try db.createIndexIfNotExists(name: "idx_artwork_hash", table: "artwork", columns: ["hash"])
        try db.createIndexIfNotExists(name: "idx_albums_artwork_id", table: "albums", columns: ["artwork_id"])
        try db.createIndexIfNotExists(name: "idx_artists_artwork_id", table: "artists", columns: ["artwork_id"])
        try db.createIndexIfNotExists(name: "idx_tracks_track_artwork_id", table: "tracks", columns: ["track_artwork_id"])
    }

    // MARK: - Reading

    static func hash(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// SQL for an expression yielding the image bytes that `alias.column` points at, so a query
    /// can keep selecting an `artwork_data` value without joining or grouping on the blob.
    static func dataSQL(for alias: String, column: String = "artwork_id") -> String {
        "(SELECT aw.data FROM artwork aw WHERE aw.id = \(alias).\(column))"
    }

    static func data(id: Int64, in db: Database) throws -> Data? {
        guard let row = try Row.fetchOne(db, sql: "SELECT data FROM artwork WHERE id = ?", arguments: [id]) else {
            return nil
        }
        return row[0]
    }

    static func albumArtworkId(_ albumId: Int64, in db: Database) throws -> Int64? {
        try optionalInt64(db, "SELECT artwork_id FROM albums WHERE id = ?", [albumId])
    }

    static func artistArtworkId(_ artistId: Int64, in db: Database) throws -> Int64? {
        try optionalInt64(db, "SELECT artwork_id FROM artists WHERE id = ?", [artistId])
    }

    /// The id of the stored image with exactly these bytes, without storing anything.
    static func find(_ data: Data, in db: Database) throws -> Int64? {
        try findId(forHash: hash(of: data), in: db)
    }

    // MARK: - Writing

    /// Returns the id of the stored image with these bytes, storing it first if it is new.
    @discardableResult
    static func intern(_ data: Data, in db: Database) throws -> Int64 {
        let digest = hash(of: data)
        if let id = try findId(forHash: digest, in: db) { return id }
        try db.execute(sql: "INSERT INTO artwork (hash, data) VALUES (?, ?)", arguments: [digest, data])
        return db.lastInsertedRowID
    }

    static func reference(for data: Data, in db: Database, dbQueue: any DatabaseReader) throws -> ArtworkReference? {
        try findId(forHash: hash(of: data), in: db).map { ArtworkReference(id: $0, dbQueue: dbQueue) }
    }

    /// Swaps the bytes of one stored image (for example after recompression), keeping its id.
    static func replaceData(id: Int64, with data: Data, in db: Database) throws {
        try db.execute(
            sql: "UPDATE artwork SET data = ?, hash = ? WHERE id = ?",
            arguments: [data, hash(of: data), id]
        )
    }

    // MARK: - Cleanup

    private static let unreferenced = """
        NOT EXISTS (SELECT 1 FROM albums WHERE albums.artwork_id = artwork.id)
        AND NOT EXISTS (SELECT 1 FROM artists WHERE artists.artwork_id = artwork.id)
        AND NOT EXISTS (SELECT 1 FROM tracks WHERE tracks.track_artwork_id = artwork.id)
        """

    static func releaseIfUnused(_ id: Int64?, in db: Database) throws {
        guard let id else { return }
        try db.execute(sql: "DELETE FROM artwork WHERE id = ? AND \(unreferenced)", arguments: [id])
    }

    @discardableResult
    static func deleteOrphans(in db: Database) throws -> Int {
        try db.execute(sql: "DELETE FROM artwork WHERE \(unreferenced)")
        return Int(db.changesCount)
    }

    /// Recompression changes bytes in place, so two rows can end up holding the same image.
    /// Points every reference at the lowest id per hash and drops the rest.
    static func mergeDuplicates(in db: Database) throws {
        let references = [("albums", "artwork_id"), ("artists", "artwork_id"), ("tracks", "track_artwork_id")]
        for (table, column) in references {
            try db.execute(
                sql: """
                    UPDATE \(table) SET \(column) = (
                        SELECT MIN(b.id) FROM artwork b
                        WHERE b.hash = (SELECT a.hash FROM artwork a WHERE a.id = \(table).\(column))
                    )
                    WHERE \(column) IS NOT NULL
                    """
            )
        }
        try deleteOrphans(in: db)
    }

    // MARK: - Migration from inline blobs

    private static let legacyColumns: [(table: String, blob: String, reference: String)] = [
        ("albums", "artwork_data", "artwork_id"),
        ("artists", "artwork_data", "artwork_id"),
        ("tracks", "track_artwork_data", "track_artwork_id")
    ]

    /// Moves every inline `artwork_data` blob into the `artwork` table and drops the old columns.
    /// Does nothing for tables that no longer have them, so it is safe on a fresh database.
    /// - Returns: How many blobs were moved.
    @discardableResult
    static func migrateInlineBlobs(in db: Database) throws -> Int {
        try createTable(in: db)

        var moved = 0
        for spec in legacyColumns {
            let columns = try db.columns(in: spec.table).map(\.name)
            guard columns.contains(spec.blob) else { continue }

            if !columns.contains(spec.reference) {
                try db.alter(table: spec.table) { t in
                    t.add(column: spec.reference, .integer).references("artwork", onDelete: .setNull)
                }
            }

            var lastId: Int64 = 0
            while true {
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT id, \(spec.blob) AS blob FROM \(spec.table)
                        WHERE \(spec.blob) IS NOT NULL AND id > ?
                        ORDER BY id LIMIT 200
                        """,
                    arguments: [lastId]
                )
                if rows.isEmpty { break }

                for row in rows {
                    let id: Int64 = row["id"]
                    lastId = id
                    guard let blob: Data = row["blob"], !blob.isEmpty else { continue }
                    let artworkId = try intern(blob, in: db)
                    try db.execute(
                        sql: "UPDATE \(spec.table) SET \(spec.reference) = ? WHERE id = ?",
                        arguments: [artworkId, id]
                    )
                    moved += 1
                }
            }

            try db.alter(table: spec.table) { t in
                t.drop(column: spec.blob)
            }
        }

        try createIndices(in: db)
        return moved
    }

    // MARK: - Helpers

    private static func findId(forHash digest: String, in db: Database) throws -> Int64? {
        try optionalInt64(db, "SELECT id FROM artwork WHERE hash = ? ORDER BY id LIMIT 1", [digest])
    }

    private static func optionalInt64(_ db: Database, _ sql: String, _ arguments: StatementArguments) throws -> Int64? {
        guard let row = try Row.fetchOne(db, sql: sql, arguments: arguments) else { return nil }
        return row[0]
    }
}
