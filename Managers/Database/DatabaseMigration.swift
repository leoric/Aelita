//
// DatabaseMigration.swift
//
// This file contains the database migration infrastructure for Aelita
// using GRDB's built-in migration system.
//

import Foundation
import GRDB

/// Manages database migrations using GRDB's built-in migration system
enum DatabaseMigrator {
    // swiftlint:disable function_body_length
    /// Creates and configures the database migrator with all migrations
    static func setupMigrator() -> GRDB.DatabaseMigrator {
        var migrator = GRDB.DatabaseMigrator()
        
        // MARK: - Initial Schema Migration
        migrator.registerMigration("v1_initial_schema") { db in
            // Check if this is a fresh database by looking for core tables
            let tracksExist = try db.tableExists("tracks")
            let foldersExist = try db.tableExists("folders")
            let artistsExist = try db.tableExists("artists")
            
            let tablesExist = tracksExist || foldersExist || artistsExist
            
            if !tablesExist {
                // Fresh database - create initial schema using static setup methods
                try DatabaseManager.setupDatabaseSchema(in: db)
            } else {
                // Existing database - this is our baseline
                Logger.info("Existing database detected, marking as v1 baseline")
            }
        }
        
        migrator.registerMigration("v2_add_folder_content_hash") { db in
            try db.alter(table: "folders") { t in
                t.add(column: "shasum_hash", .text)
            }
            Logger.info("Added shasum_hash column to folders table")
        }
        
        migrator.registerMigration("v3_add_category_query_indices") { db in
            // Composite index for track_artists queries (role + artist_id for faster joins)
            try db.createIndexIfNotExists(
                name: "idx_track_artists_role_artist",
                table: "track_artists",
                columns: ["role", "artist_id", "track_id"]
            )
            
            // Composite indices for duplicate-aware queries
            try db.createIndexIfNotExists(name: "idx_tracks_duplicate_artist", table: "tracks", columns: ["is_duplicate", "artist"])
            try db.createIndexIfNotExists(name: "idx_tracks_duplicate_album_artist", table: "tracks", columns: ["is_duplicate", "album_artist"])
            try db.createIndexIfNotExists(name: "idx_tracks_duplicate_composer", table: "tracks", columns: ["is_duplicate", "composer"])
            try db.createIndexIfNotExists(name: "idx_tracks_duplicate_genre", table: "tracks", columns: ["is_duplicate", "genre"])
            try db.createIndexIfNotExists(name: "idx_tracks_duplicate_year", table: "tracks", columns: ["is_duplicate", "year"])
            
            // Composite index for album_artists primary artist lookups
            try db.createIndexIfNotExists(
                name: "idx_album_artists_primary",
                table: "album_artists",
                columns: ["role", "position", "album_id", "artist_id"]
            )
            
            // Entity query optimization indices
            try db.createIndexIfNotExists(name: "idx_artists_name_normalized", table: "artists", columns: ["name", "normalized_name"])
            try db.createIndexIfNotExists(
                name: "idx_tracks_album_id_duplicate",
                table: "tracks",
                columns: ["album_id", "is_duplicate", "disc_number", "track_number"]
            )
            try db.createIndexIfNotExists(
                name: "idx_tracks_album_name_artist",
                table: "tracks",
                columns: ["album", "album_artist", "is_duplicate", "disc_number", "track_number"]
            )
            
            Logger.info("Created all indices")
            
            // Recalculate artist track counts with updated scope
            Logger.info("Recalculating artist track counts with updated scope...")
            
            let artistIds = try Artist
                .select(Artist.Columns.id, as: Int64.self)
                .fetchAll(db)
            
            var updatedCount = 0
            for artistId in artistIds {
                let trackCount = try TrackArtist
                    .joining(required: TrackArtist.track.filter(Track.Columns.isDuplicate == false))
                    .filter(TrackArtist.Columns.artistId == artistId)
                    .filter(TrackArtist.Columns.role == TrackArtist.Role.artist)
                    .select(TrackArtist.Columns.trackId, as: Int64.self)
                    .distinct()
                    .fetchCount(db)
                
                try db.execute(
                    sql: "UPDATE artists SET total_tracks = ? WHERE id = ?",
                    arguments: [trackCount, artistId]
                )
                updatedCount += 1
            }
            
            Logger.info("v3_add_category_query_indices migration completed")
        }
        
        // Rebuilt the former FTS5 table, which v19 replaces. The name stays registered
        // because existing databases have it recorded as applied.
        migrator.registerMigration("v4_rebuild_fts_with_unicode61_tokenizer") { _ in }
        
        migrator.registerMigration("v5_add_lossless_column") { db in
            try db.alter(table: "tracks") { t in
                t.add(column: "lossless", .boolean)
            }
            Logger.info("v5_add_lossless_column migration completed")
        }
        
        migrator.registerMigration("v6_update_most_played_criteria") { db in
            try db.execute(
                sql: """
                    UPDATE playlists
                    SET smart_criteria = REPLACE(smart_criteria, '"condition":"greaterThan"', '"condition":"greaterThanOrEqual"')
                    WHERE name = ? AND type = 'smart'
                    """,
                arguments: [DefaultPlaylists.mostPlayed]
            )
            Logger.info("v6_update_most_played_criteria migration completed")
        }

        migrator.registerMigration("v7_create_background_migrations_table") { db in
            try db.create(table: "background_migrations") { t in
                t.column("identifier", .text).primaryKey()
                t.column("completed_at", .datetime)
                t.column("progress", .text)
                t.column("resumable", .boolean).defaults(to: true)
            }
            Logger.info("v7_create_background_migrations_table migration completed")
        }
        
        migrator.registerMigration("v8_convert_artwork_to_heic") { db in
            try db.execute(
                sql: "INSERT INTO background_migrations (identifier, resumable) VALUES (?, ?)",
                arguments: ["v8_background_convert_artwork_to_heic", true]
            )
            Logger.info("v8_convert_artwork_to_heic: flagged for background artwork conversion")
        }
        
        migrator.registerMigration("v9_rebuild_artist_associations") { db in
            try db.execute(
                sql: "INSERT INTO background_migrations (identifier, resumable) VALUES (?, ?)",
                arguments: ["v9_background_rebuild_artist_associations", true]
            )
            Logger.info("v9_rebuild_artist_associations: flagged for background artist rebuild")
        }

        migrator.registerMigration("v10_add_filename_index_and_drop_pinned_icon_name") { db in
            try db.createIndexIfNotExists(
                name: "idx_tracks_filename",
                table: "tracks",
                columns: ["filename"]
            )
            try db.dropColumnIfExists(table: "pinned_items", column: "icon_name")
            Logger.info("v10_add_filename_index_and_drop_pinned_icon_name migration completed")
        }

        migrator.registerMigration("v11_add_merge_support") { db in
            // Alias tables: durable old-name -> canonical mapping so manual merges survive re-ingestion.
            try DatabaseManager.createArtistAliasesTable(in: db)
            try DatabaseManager.createAlbumAliasesTable(in: db)
            try db.createIndexIfNotExists(
                name: "idx_artist_aliases_canonical",
                table: "artist_aliases",
                columns: ["canonical_artist_id"]
            )
            try db.createIndexIfNotExists(
                name: "idx_album_aliases_canonical",
                table: "album_aliases",
                columns: ["canonical_album_id"]
            )

            // Backfill album_id on legacy title-only library album pins so distinct same-title
            // albums pin independently. Ambiguous titles resolve to the most-tracks album.
            let legacyAlbumPins = try PinnedItem
                .filter(PinnedItem.Columns.itemType == PinnedItem.ItemType.library.rawValue)
                .filter(PinnedItem.Columns.filterType == LibraryFilterType.albums.rawValue)
                .filter(PinnedItem.Columns.albumId == nil)
                .fetchAll(db)
            for pin in legacyAlbumPins {
                guard let pinId = pin.id, let title = pin.filterValue else { continue }
                let albumId = try Album
                    .select(Album.Columns.id, as: Int64.self)
                    .filter(Album.Columns.title == title)
                    .order(Album.Columns.totalTracks.desc)
                    .fetchOne(db)
                guard let albumId else { continue }
                try PinnedItem
                    .filter(PinnedItem.Columns.id == pinId)
                    .updateAll(db, PinnedItem.Columns.albumId.set(to: albumId))
            }
            Logger.info("v11_add_merge_support migration completed")
        }

        migrator.registerMigration("v12_backfill_album_artists") { db in
            // Tracks with no album-artist tag have no role='album_artist' junction row,
            // so they're missing from the Album Artists category. Flag a background
            // backfill that creates those rows from the track artist (resumably).
            try db.execute(
                sql: "INSERT INTO background_migrations (identifier, resumable) VALUES (?, ?)",
                arguments: ["v12_background_backfill_album_artists", true]
            )
            Logger.info("v12_backfill_album_artists: flagged for background album-artist backfill")
        }

        migrator.registerMigration(
            "v13_add_discover_radio_and_category_pins",
            merging: ["v13_add_discover_indices", "v14_add_internet_radio", "v15_pin_default_categories"]
        ) { db, appliedIdentifiers in
            // v10's plain filename index cannot serve the case-insensitive playlist-import query.
            try db.execute(sql: "DROP INDEX IF EXISTS idx_tracks_filename")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_tracks_filename_lower ON tracks(LOWER(filename))")

            if !appliedIdentifiers.contains("v13_add_discover_indices") {
                // Discover's Recently Played row scans tracks ordered by last_played_date.
                // The composite serves the common case (hideDuplicateTracks defaults to
                // true) as a range scan; the plain index covers the setting being off,
                // where the leading is_duplicate column can't be constrained.
                try db.createIndexIfNotExists(
                    name: "idx_tracks_last_played_date",
                    table: "tracks",
                    columns: ["last_played_date"]
                )
                try db.createIndexIfNotExists(
                    name: "idx_tracks_duplicate_last_played",
                    table: "tracks",
                    columns: ["is_duplicate", "last_played_date"]
                )

                // Fresh Music selects play_count = 0 at random; without this it scans
                // the whole tracks table.
                try db.createIndexIfNotExists(
                    name: "idx_tracks_duplicate_play_count",
                    table: "tracks",
                    columns: ["is_duplicate", "play_count"]
                )

                // Recently Played derives playlists from a pool of track ids;
                // playlist_tracks was only indexed by playlist_id, forcing a full scan
                // in that direction.
                try db.createIndexIfNotExists(
                    name: "idx_playlist_tracks_track_id",
                    table: "playlist_tracks",
                    columns: ["track_id"]
                )
            }

            if !appliedIdentifiers.contains("v14_add_internet_radio") {
                try DatabaseManager.createInternetRadioTable(in: db)
                try DatabaseManager.createPlaylistStationsTable(in: db)
            }

            // Pre-release databases used a playlist_id-only index. The composite
            // still serves that lookup and also avoids sorting collection contents.
            try db.execute(sql: "DROP INDEX IF EXISTS idx_playlist_stations_playlist_id")
            try DatabaseManager.createInternetRadioIndices(in: db)

            if !appliedIdentifiers.contains("v15_pin_default_categories") {
                // Existing installs get them at the top, matching a fresh seed; user pins keep their order.
                let existingCategoryPins = try PinnedItem
                    .filter(PinnedItem.Columns.itemType == PinnedItem.ItemType.category.rawValue)
                    .fetchCount(db)

                if existingCategoryPins == 0 {
                    let offset = DatabaseManager.defaultCategoryPins.count
                    try db.execute(sql: "UPDATE pinned_items SET sort_order = sort_order + \(offset)")
                    try DatabaseManager.insertDefaultCategoryPins(in: db, startingAt: 0)
                }
            }

            Logger.info("v13_add_discover_radio_and_category_pins migration completed")
        }

        migrator.registerMigration("v16_add_track_file_sync") { db in
            // What each file held when last compared with the library; see `MetadataSyncService`.
            try db.create(table: "track_file_sync", ifNotExists: true) { t in
                t.column("track_id", .integer).primaryKey().references("tracks", onDelete: .cascade)
                t.column("rating", .integer)
                t.column("play_count", .integer)
                t.column("last_played", .datetime)
                t.column("favorite", .boolean)
                t.column("pending", .boolean).notNull().defaults(to: false)
            }
        }

        migrator.registerMigration("v17_deduplicate_artwork") { db in
            // Album, artist and track covers were inline blobs, so one image used in several
            // places was stored several times. Move them into the content-addressed `artwork`
            // table, which stores each distinct image once.
            let moved = try ArtworkStore.migrateInlineBlobs(in: db)
            if moved > 0 {
                // The freed pages only shrink the file after a VACUUM, which cannot run inside a migration.
                try db.execute(
                    sql: "INSERT OR IGNORE INTO background_migrations (identifier, resumable) VALUES (?, ?)",
                    arguments: ["v17_background_vacuum_after_artwork_dedup", true]
                )
            }
            Logger.info("v17_deduplicate_artwork: moved \(moved) inline artwork blobs into the artwork table")
        }

        migrator.registerMigration("v18_add_track_trim") { db in
            // Soft trim. Not part of the `Track` / `FullTrack` encoding, so saving a track
            // or rescanning its file never overwrites what the user set.
            try db.alter(table: "tracks") { t in
                t.add(column: "start_ms", .integer)
                t.add(column: "end_ms", .integer)
                t.add(column: "trim_edited", .boolean).notNull().defaults(to: false)
                t.add(column: "trim_pending", .boolean).notNull().defaults(to: false)
            }
            Logger.info("v18_add_track_trim migration completed")
        }

        migrator.registerMigration("v19_replace_fts_with_search_table") { db in
            try db.execute(sql: "DROP TRIGGER IF EXISTS tracks_fts_insert")
            try db.execute(sql: "DROP TRIGGER IF EXISTS tracks_fts_update")
            try db.execute(sql: "DROP TRIGGER IF EXISTS tracks_fts_delete")
            try db.execute(sql: "DROP TABLE IF EXISTS tracks_fts")

            try DatabaseManager.createSearchTable(in: db)

            Logger.info("v19_replace_fts_with_search_table migration completed")
        }

        // MARK: - Future Migrations
        migrator.registerMigration("v20_explr_library_view") { db in
            // The Explr library schema (version 1): what Explr, a separate app that downloads
            // recommended music, reads to learn what the library has and which tracks the user
            // keeps (rated or favorited). Its column names are a contract with that app:
            // change `tracks` freely, but keep this view's columns (drop and recreate it if a
            // migration renames one of the columns it uses).
            try db.execute(sql: "DROP VIEW IF EXISTS explr_library")
            try db.execute(sql: """
                CREATE VIEW explr_library AS
                SELECT
                    id AS track_id,
                    title,
                    artist,
                    album_artist,
                    album,
                    path,
                    duration,
                    lower(json_extract(extended_metadata, '$.musicBrainzTrackId')) AS recording_mbid,
                    rating,
                    is_favorite
                FROM tracks
                WHERE is_duplicate = 0
                """)
        }

        migrator.registerMigration("v21_add_play_history") { db in
            // Title, artist, album and path are copies, so an entry stays readable and
            // findable after its track is removed or re-added under a new ID.
            try db.create(table: "play_history") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("session_key", .text).notNull().unique()
                t.column("track_id", .integer)
                t.column("path", .text).notNull()
                t.column("title", .text).notNull()
                t.column("artist", .text).notNull()
                t.column("album", .text).notNull()
                t.column("played_at", .datetime).notNull().indexed()
                t.column("position", .double).notNull()
                t.column("duration", .double).notNull()
            }
        }

        migrator.registerMigration("v22_add_nocase_path_index") { db in
            // For `findTrackByPath`'s case-insensitive fallback; the unique index on
            // `path` is case-sensitive, so every miss read the whole table.
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_tracks_path_nocase ON tracks(path COLLATE NOCASE)")
        }

        migrator.registerMigration("v23_split_releases_by_type") { db in
            // An album and a single with the same title and artist used to share one album row.
            try DatabaseManager.splitMixedReleaseAlbums(in: db)
        }

        migrator.registerMigration("v24_add_track_source") { db in
            // Virtual tracks: a segment of a disc image (CUE) or a song on a server. See `TrackSource`.
            try db.alter(table: "tracks") { t in
                t.add(column: "source_type", .text).notNull().defaults(to: "file")
                t.add(column: "source_ref", .text)
                t.add(column: "segment_start_ms", .integer)
                t.add(column: "segment_end_ms", .integer)
            }

            // Explr treats `path` as a file it can find, so virtual tracks are left out.
            try db.execute(sql: "DROP VIEW IF EXISTS explr_library")
            try db.execute(sql: """
                CREATE VIEW explr_library AS
                SELECT
                    id AS track_id,
                    title,
                    artist,
                    album_artist,
                    album,
                    path,
                    duration,
                    lower(json_extract(extended_metadata, '$.musicBrainzTrackId')) AS recording_mbid,
                    rating,
                    is_favorite
                FROM tracks
                WHERE is_duplicate = 0 AND source_type = 'file'
                """)
        }

        migrator.registerMigration("v25_add_album_cover_check") { db in
            // When an online cover lookup last found nothing, so it isn't repeated on every scan.
            try db.alter(table: "albums") { t in
                t.add(column: "cover_art_checked_at", .datetime)
            }
        }

        // Add new migrations here as: migrator.registerMigration("v26_description") { db in ... }

        return migrator
    }
    // swiftlint:enable function_body_length

    /// Apply all pending migrations to the database
    static func migrate(_ dbQueue: any DatabaseWriter) throws {
        // Needed by v19 and by later track writes, which all run on the single writer
        // connection. Covers connections opened without `DatabaseManager.makePool`.
        try dbQueue.write { db in
            DatabaseManager.registerSearchFunction(in: db)
        }

        let migrator = setupMigrator()
        try migrator.migrate(dbQueue)
        
        Logger.info("Database migrations completed")
    }
}

// MARK: - Migration Helpers

extension Database {
    /// Helper to safely add a column if it doesn't exist
    func addColumnIfNotExists(
        table: String,
        column: String,
        type: Database.ColumnType,
        defaultValue: DatabaseValueConvertible? = nil,
        notNull: Bool = false
    ) throws {
        let columns = try self.columns(in: table)
        let columnExists = columns.contains { $0.name == column }
        
        if !columnExists {
            try self.alter(table: table) { t in
                var columnDef = t.add(column: column, type)
                if let defaultValue = defaultValue {
                    columnDef = columnDef.defaults(to: defaultValue)
                }
                if notNull {
                    columnDef = columnDef.notNull()
                }
            }
        }
    }
    
    /// Helper to drop a column if it exists
    func dropColumnIfExists(table: String, column: String) throws {
        let columns = try self.columns(in: table)
        let columnExists = columns.contains { $0.name == column }
        
        if columnExists {
            try self.alter(table: table) { t in
                t.drop(column: column)
            }
        }
    }
    
    /// Helper to create an index if it doesn't exist
    func createIndexIfNotExists(
        name: String,
        table: String,
        columns: [String],
        unique: Bool = false
    ) throws {
        let indexExists = try self.indexes(on: table).contains { $0.name == name }
        
        if !indexExists {
            try self.create(
                index: name,
                on: table,
                columns: columns,
                unique: unique,
                ifNotExists: true
            )
        }
    }
    
    /// Helper to drop an index if it exists
    func dropIndexIfExists(_ name: String) throws {
        // Note: We need to find which table the index belongs to
        // For now, we'll try to drop it and ignore errors if it doesn't exist
        do {
            try self.drop(index: name)
        } catch {
            // Index might not exist, which is fine
        }
    }
    
    /// Helper to rename a table if it exists
    func renameTableIfExists(from oldName: String, to newName: String) throws {
        if try self.tableExists(oldName) && !self.tableExists(newName) {
            try self.rename(table: oldName, to: newName)
        }
    }
    
    /// Helper to create a table only if it doesn't exist
    func createTableIfNotExists(
        _ name: String,
        body: (TableDefinition) throws -> Void
    ) throws {
        try self.create(table: name, ifNotExists: true, body: body)
    }
    
    /// Helper to drop a table if it exists
    func dropTableIfExists(_ name: String) throws {
        if try self.tableExists(name) {
            try self.drop(table: name)
        }
    }
    
    /// Helper to rename a column if it exists
    func renameColumnIfExists(
        table: String,
        from oldName: String,
        to newName: String
    ) throws {
        let columns = try self.columns(in: table)
        let oldExists = columns.contains { $0.name == oldName }
        let newExists = columns.contains { $0.name == newName }
        
        if oldExists && !newExists {
            try self.alter(table: table) { t in
                t.rename(column: oldName, to: newName)
            }
        }
    }
}
