import Foundation
import GRDB
import Testing
@testable import Aelita

// A smart playlist's contents and counts both come from this SQL builder, so its rules, sorting and
// limit are checked directly against a small library.

private extension TestLibrary {
    func dbRead<T>(_ body: (Database) throws -> T) throws -> T { try queue.read(body) }
    func dbWrite<T>(_ body: (Database) throws -> T) throws -> T { try queue.write(body) }

    @discardableResult
    func insertFullTrack(
        _ title: String,
        artist: String = "Artist",
        album: String = "Album",
        albumArtist: String? = nil,
        composer: String = "Composer",
        genre: String = "Genre",
        year: String = "2000",
        duration: Double = 200,
        playCount: Int = 0,
        isFavorite: Bool = false,
        lastPlayed: Date? = nil,
        dateAdded: Date = Date(),
        rating: Int? = nil,
        trackNumber: Int? = 1,
        discNumber: Int? = 1,
        directory: String = "/Music/Dir",
        isDuplicate: Bool = false
    ) throws -> FullTrack {
        var track = FullTrack(url: URL(fileURLWithPath: "\(directory)/\(title)-\(UUID().uuidString).mp3"))
        track.title = title
        track.artist = artist
        track.album = album
        track.albumArtist = albumArtist
        track.composer = composer
        track.genre = genre
        track.year = year
        track.duration = duration
        track.playCount = playCount
        track.isFavorite = isFavorite
        track.lastPlayedDate = lastPlayed
        track.dateAdded = dateAdded
        track.rating = rating
        track.trackNumber = trackNumber
        track.discNumber = discNumber
        track.isDuplicate = isDuplicate
        track.folderId = folderId
        track.dateModified = Date()
        try dbWrite { db in
            try track.insert(db)
            if track.trackId == nil { track.trackId = db.lastInsertedRowID }
        }
        return track
    }

    /// The test database does not register the REGEXP function the app adds when it opens its own.
    func registerRegexp() throws {
        let regexp = DatabaseFunction("regexp", argumentCount: 2, pure: true) { values in
            guard let pattern = String.fromDatabaseValue(values[0]), let value = String.fromDatabaseValue(values[1]) else {
                return nil
            }
            return SmartPlaylistRegex.matches(value, pattern: pattern)
        }
        try dbWrite { db in db.add(function: regexp) }
    }
}

private typealias Rule = SmartPlaylistCriteria.Rule

private func criteria(
    _ field: String, _ condition: SmartPlaylistCriteria.Condition, _ value: String
) -> SmartPlaylistCriteria {
    SmartPlaylistCriteria(rules: [Rule(field: field, condition: condition, value: value)])
}

private func titles(_ tracks: [Track]) -> [String] { tracks.map(\.title) }

private let day: TimeInterval = 86_400

extension SharedState {
    // MARK: - SQL builder

    @Suite("Smart playlist queries")
    struct SmartPlaylistSQLTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        private func tracks(_ library: TestLibrary, _ criteria: SmartPlaylistCriteria) async throws -> [Track] {
            try await HideDuplicatesSetting.withAsync(false) {
                try await library.manager.getTracksForSmartPlaylist(Playlist(name: "Smart", criteria: criteria))
            }
        }

        private func sample() throws -> TestLibrary {
            let library = try TestLibrary()
            let now = Date()
            try library.insertFullTrack("Blue Monday", genre: "Synth", playCount: 10, lastPlayed: now - day, dateAdded: now - 100 * day)
            try library.insertFullTrack("Blue", genre: "Folk", playCount: 3, lastPlayed: now - 40 * day, dateAdded: now - 5 * day)
            try library.insertFullTrack("Red", genre: "Pop", playCount: 0, lastPlayed: nil, dateAdded: now - 2 * day)
            try library.insertFullTrack("Yellow", genre: "Rock", playCount: 7, lastPlayed: now - 3 * day, dateAdded: now - 400 * day)
            return library
        }

        @Test("a playlist with no usable rules matches the whole library")
        func noRules() async throws {
            let library = try sample()
            let all = try await tracks(library, SmartPlaylistCriteria())
            #expect(all.count == 4)
            #expect(library.manager.buildWhereClause(for: SmartPlaylistCriteria(), artists: [], genres: []) == nil)
        }

        @Test("only smart playlists produce tracks")
        func nonSmart() async throws {
            let library = try sample()
            #expect(try await library.manager.getTracksForSmartPlaylist(Playlist(name: "Regular")).isEmpty)
            #expect(library.manager.getTracksForSmartPlaylistSync(Playlist(name: "Regular")).isEmpty)
            #expect(library.manager.getTracksForSmartPlaylistSync(Playlist(stationCollectionNamed: "Stations")).isEmpty)
        }

        @Test("the synchronous fetch returns the same tracks as the async one")
        func syncMatchesAsync() async throws {
            let library = try sample()
            let playlist = Playlist(name: "Smart", criteria: criteria("genre", .equals, "Rock"))

            let sync = HideDuplicatesSetting.with(false) { library.manager.getTracksForSmartPlaylistSync(playlist) }
            let fromAsync = try await tracks(library, criteria("genre", .equals, "Rock"))

            #expect(titles(sync) == ["Yellow"])
            #expect(titles(fromAsync) == titles(sync))
        }

        @Test("a rule on an unknown field is dropped, so it never narrows an 'all' group and never widens an 'any' group")
        func unknownFieldIsDropped() async throws {
            let library = try sample()
            let bogus = Rule(field: "bogus", condition: .equals, value: "x")

            let onlyBogus = try await tracks(library, SmartPlaylistCriteria(rules: [bogus]))
            let anyGroup = try await tracks(library, SmartPlaylistCriteria(
                matchType: .any,
                rules: [Rule(field: "title", condition: .equals, value: "Red"), bogus]
            ))

            #expect(onlyBogus.count == 4)
            #expect(titles(anyGroup) == ["Red"])
            #expect(library.manager.buildWhereClause(for: SmartPlaylistCriteria(rules: [bogus]), artists: [], genres: []) == nil)
            #expect(library.manager.buildWhereClause(for: criteria("title", .equals, "Red"), artists: [], genres: []) != nil)
        }

        @Test("a numeric or date rule with a value it cannot read is dropped")
        func unreadableValuesAreDropped() async throws {
            let library = try sample()
            for rule in [
                criteria("playCount", .greaterThan, "lots"),
                criteria("lastPlayedDate", .greaterThan, "yesterday"),
                criteria("dateAdded", .inLast, "garbage"),
                criteria("year", .greaterThan, "recent")
            ] {
                #expect(try await tracks(library, rule).count == 4)
            }
        }

        @Test("results sort by the chosen key, in either direction, and the limit applies after sorting")
        func sortingAndLimit() async throws {
            let library = try sample()

            let byPlays = try await tracks(library, SmartPlaylistCriteria(limit: 2, sortBy: "playCount", sortAscending: false))
            let byTitle = try await tracks(library, SmartPlaylistCriteria(sortBy: "title", sortAscending: true))
            let byTitleDescending = try await tracks(library, SmartPlaylistCriteria(limit: 2, sortBy: "title", sortAscending: false))
            let byAdded = try await tracks(library, SmartPlaylistCriteria(sortBy: "dateAdded", sortAscending: true))

            #expect(titles(byPlays) == ["Blue Monday", "Yellow"])
            #expect(titles(byTitle) == ["Blue", "Blue Monday", "Red", "Yellow"])
            #expect(titles(byTitleDescending) == ["Yellow", "Red"])
            #expect(titles(byAdded) == ["Yellow", "Blue Monday", "Blue", "Red"])
        }

        @Test("never-played tracks sort first when ascending by last played date")
        func lastPlayedAscending() async throws {
            let library = try sample()

            let ordered = try await tracks(library, SmartPlaylistCriteria(sortBy: "lastPlayedDate", sortAscending: true))

            #expect(titles(ordered) == ["Red", "Blue", "Yellow", "Blue Monday"])
        }

        @Test("never-played tracks sort last when descending by last played date")
        func lastPlayedDescending() async throws {
            let library = try sample()

            // Descending swaps the placeholder for a missing date to the far future, which puts
            // never-played tracks first instead of last.
            try await withKnownIssue("a missing last-played date sorts first when descending") {
                let ordered = try await tracks(library, SmartPlaylistCriteria(sortBy: "lastPlayedDate", sortAscending: false))
                #expect(titles(ordered) == ["Blue Monday", "Yellow", "Blue", "Red"])
            }
        }

        @Test("the count honors the limit, while the editor's match count ignores it")
        func counts() async throws {
            let library = try sample()
            let limited = SmartPlaylistCriteria(limit: 3)

            let counted = try HideDuplicatesSetting.with(false) {
                try library.dbRead { db in try library.manager.countSmartPlaylistTracks(limited, artists: [], genres: [], db: db) }
            }
            let matches = await HideDuplicatesSetting.withAsync(false) { await library.manager.countMatchesForCriteria(limited) }

            #expect(counted == 3)
            #expect(matches == 4)
            #expect(library.manager.criteriaNeedsArtists(limited) == false)
            #expect(library.manager.criteriaNeedsGenres(limited) == false)
        }

        @Test("duplicates are left out of smart playlists when the preference is on")
        func duplicatesHidden() async throws {
            let library = try sample()
            try library.insertFullTrack("Blue copy", isDuplicate: true)
            let playlist = Playlist(name: "Smart", criteria: criteria("title", .startsWith, "Blue"))

            let shown = try await HideDuplicatesSetting.withAsync(false) { try await library.manager.getTracksForSmartPlaylist(playlist) }
            let hidden = try await HideDuplicatesSetting.withAsync(true) { try await library.manager.getTracksForSmartPlaylist(playlist) }

            #expect(shown.count == 3)
            #expect(hidden.count == 2)
        }

        @Test("ratings count a missing rating as zero")
        func ratings() async throws {
            let library = try TestLibrary()
            try library.insertFullTrack("Unrated", rating: nil)
            try library.insertFullTrack("Four", rating: 4)
            try library.insertFullTrack("Five", rating: 5)

            #expect(titles(try await tracks(library, criteria("rating", .lessThan, "3"))) == ["Unrated"])
            #expect(titles(try await tracks(library, criteria("rating", .equals, "0"))) == ["Unrated"])
            #expect(Set(titles(try await tracks(library, criteria("rating", .notEquals, "5")))) == ["Unrated", "Four"])
            #expect(Set(titles(try await tracks(library, criteria("rating", .greaterThanOrEqual, "4")))) == ["Four", "Five"])
        }

        @Test("a date rule matches by calendar day, ignoring the time of day")
        func absoluteDates() async throws {
            let library = try TestLibrary()
            let calendar = Calendar.current
            let target = calendar.startOfDay(for: Date().addingTimeInterval(-10 * day))
            let nextDay = try #require(calendar.date(byAdding: .day, value: 1, to: target))
            try library.insertFullTrack("Before", dateAdded: target.addingTimeInterval(-3600))
            try library.insertFullTrack("Morning", dateAdded: target.addingTimeInterval(60))
            try library.insertFullTrack("Noon", dateAdded: target.addingTimeInterval(12 * 3600))
            try library.insertFullTrack("After", dateAdded: nextDay.addingTimeInterval(3600))
            let text = SmartPlaylistDate.string(from: target)

            #expect(Set(titles(try await tracks(library, criteria("dateAdded", .equals, text)))) == ["Morning", "Noon"])
            #expect(titles(try await tracks(library, criteria("dateAdded", .greaterThan, text))) == ["After"])
            #expect(titles(try await tracks(library, criteria("dateAdded", .lessThan, text))) == ["Before"])
        }

        @Test("regular expressions match through the REGEXP function, and an invalid pattern matches nothing")
        func regex() async throws {
            let library = try sample()
            try library.registerRegexp()

            #expect(Set(titles(try await tracks(library, criteria("title", .regex, "^Blue")))) == ["Blue", "Blue Monday"])
            #expect(titles(try await tracks(library, criteria("title", .regex, "(unclosed"))).isEmpty)
        }

        @Test("wildcard characters typed into a rule value are matched literally")
        func likeWildcardsAreLiteral() async throws {
            let library = try sample()

            // The value goes into a LIKE pattern unescaped, so "_" matches any one character and
            // "Bl_e" finds "Blue".
            await withKnownIssue("LIKE wildcards in rule values are not escaped") {
                let matches = try? await tracks(library, criteria("title", .contains, "Bl_e"))
                #expect(matches?.isEmpty == true)
            }
        }
    }
}
