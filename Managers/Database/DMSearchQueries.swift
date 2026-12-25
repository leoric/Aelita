//
// DatabaseManager class extension
//
// This extension contains all search-related query methods.
//
// `track_search` holds one normalized text per track, and `instr()` finds each search word
// anywhere in it, including the middle of a word. Triggers on `tracks` keep it up to date.
//

import Foundation
import GRDB

extension DatabaseManager {
    /// Search tracks for text anywhere in their title, artist, album and other indexed fields
    func searchTracks(_ searchText: String) -> [Track] {
        guard let query = Self.buildSearchQuery(searchText) else { return [] }

        do {
            var tracks = try dbQueue.read { db in
                try Track.lightweightRequest()
                    .filter(sql: "id IN (\(query.sql))", arguments: query.arguments)
                    .fetchAll(db)
            }

            populateAlbumArtworkForTracks(&tracks)

            return tracks
        } catch {
            Logger.error("Search failed: \(error)")
            return []
        }
    }

    /// Builds a query for the IDs of the tracks that contain every word of the search text.
    /// Returns nil when no word has a letter or digit.
    static func buildSearchQuery(_ searchText: String) -> (sql: String, arguments: StatementArguments)? {
        let terms = searchText.split(whereSeparator: \.isWhitespace)
            .map { normalizedForSearch(String($0)) }
            .filter { !$0.isEmpty }
        guard !terms.isEmpty else { return nil }

        let conditions = Array(repeating: "instr(text, ?) > 0", count: terms.count).joined(separator: " AND ")
        return ("SELECT track_id FROM track_search WHERE \(conditions)", StatementArguments(terms))
    }

    // MARK: - Normalization

    /// Removes differences in case, accents and punctuation: "AC/DC" becomes "ac dc".
    static func normalizedForSearch(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .precomposedStringWithCanonicalMapping
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Makes `search_fold(...)` available to SQL. The triggers on `tracks` call it, so it must be
    /// registered on every connection that writes tracks.
    static func registerSearchFunction(in db: Database) {
        let searchFold = DatabaseFunction("search_fold", pure: true) { values in
            // One line per field, so that a search word can't match across two fields
            values
                .map { normalizedForSearch(String.fromDatabaseValue($0) ?? "") }
                .joined(separator: "\n")
        }
        db.add(function: searchFold)
    }

    // MARK: - Helper Methods

    /// Generate SQL placeholders for IN clause
    func databaseQuestionMarks(count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }
}
