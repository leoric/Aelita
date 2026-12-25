import Foundation
import Testing
@testable import Aelita

/// The in-memory evaluator that decides which tracks a smart playlist holds. The SQL backend is
/// covered by `SmartPlaylistQueryTests`; this is the Swift side that runs over loaded tracks.
@Suite("Smart playlist evaluator")
struct SmartPlaylistEvaluatorTests {
    private typealias Condition = SmartPlaylistCriteria.Condition
    private typealias Rule = SmartPlaylistCriteria.Rule

    private let manager = PlaylistManager()

    private func matches(_ track: Track, _ field: String, _ condition: Condition, _ value: String) -> Bool {
        let criteria = SmartPlaylistCriteria(rules: [Rule(field: field, condition: condition, value: value)])
        return manager.evaluateTrackAgainstCriteria(track, criteria: criteria)
    }

    private func titles(_ tracks: [Track]) -> [String] { tracks.map(\.title) }

    private func daysAgo(_ days: Double) -> Date {
        Date().addingTimeInterval(-days * 86_400)
    }

    // MARK: - Text fields

    @Test("text rules compare case-insensitively")
    func textConditions() {
        let track = makeTrack(title: "Blue Monday", artist: "New Order")

        #expect(matches(track, "title", .contains, "MONDAY"))
        #expect(!matches(track, "title", .contains, "tuesday"))
        #expect(matches(track, "title", .equals, "blue monday"))
        #expect(!matches(track, "title", .equals, "blue"))
        #expect(matches(track, "artist", .startsWith, "new"))
        #expect(!matches(track, "artist", .startsWith, "order"))
        #expect(matches(track, "artist", .endsWith, "ORDER"))
        #expect(!matches(track, "artist", .endsWith, "new"))
    }

    @Test("a condition a text field does not support never matches")
    func unsupportedTextCondition() {
        let track = makeTrack(title: "Song")
        #expect(!matches(track, "title", .greaterThan, "a"))
        #expect(!matches(track, "title", .inLast, "7days"))
    }

    @Test("negated conditions are the affirmative rule inverted")
    func negatedConditions() {
        let track = makeTrack(title: "Blue Monday", artist: "New Order")

        #expect(!matches(track, "title", .notContains, "monday"))
        #expect(matches(track, "title", .notContains, "tuesday"))
        #expect(matches(track, "title", .notEquals, "other"))
        #expect(!matches(track, "title", .notEquals, "blue monday"))
        #expect(!matches(track, "artist", .notStartsWith, "new"))
        #expect(matches(track, "artist", .notEndsWith, "new"))
    }

    @Test("every text field reads its own track property")
    func textFields() {
        let track = makeTrack(
            title: "T", artist: "Art", album: "Alb", albumArtist: "AlbArt", composer: "Comp", genre: "Gen"
        )

        #expect(matches(track, "title", .equals, "t"))
        #expect(matches(track, "artist", .equals, "art"))
        #expect(matches(track, "album", .equals, "alb"))
        #expect(matches(track, "albumArtist", .equals, "albart"))
        #expect(matches(track, "composer", .equals, "comp"))
        #expect(matches(track, "genre", .equals, "gen"))
    }

    @Test("a missing album artist reads as an empty string")
    func missingAlbumArtist() {
        let track = makeTrack(albumArtist: nil)
        #expect(matches(track, "albumArtist", .equals, ""))
        #expect(!matches(track, "albumArtist", .contains, "x"))
    }

    @Test("the filename rule matches against the whole path")
    func filenameUsesFullPath() {
        let track = makeTrack(title: "Song")
        #expect(matches(track, "filename", .contains, "aelita-tests"))
        #expect(matches(track, "filename", .endsWith, "song.mp3"))
        #expect(matches(track, "filename", .startsWith, "/tmp/"))
    }

    // MARK: - Numeric fields

    @Test("numeric rules support every comparison")
    func numericConditions() {
        var track = makeTrack()
        track.playCount = 10

        #expect(matches(track, "playCount", .equals, "10"))
        #expect(!matches(track, "playCount", .equals, "9"))
        #expect(matches(track, "playCount", .greaterThan, "9"))
        #expect(!matches(track, "playCount", .greaterThan, "10"))
        #expect(matches(track, "playCount", .greaterThanOrEqual, "10"))
        #expect(!matches(track, "playCount", .greaterThanOrEqual, "11"))
        #expect(matches(track, "playCount", .lessThan, "11"))
        #expect(!matches(track, "playCount", .lessThan, "10"))
        #expect(matches(track, "playCount", .lessThanOrEqual, "10"))
        #expect(!matches(track, "playCount", .lessThanOrEqual, "9"))
        #expect(matches(track, "playCount", .notEquals, "9"))
    }

    @Test("a numeric rule with a value that is not a number never matches")
    func nonNumericRuleValue() {
        var track = makeTrack()
        track.playCount = 3
        #expect(!matches(track, "playCount", .equals, "three"))
        #expect(!matches(track, "playCount", .greaterThan, ""))
    }

    @Test("a numeric rule with a text condition does not match")
    func numericWithTextCondition() {
        var track = makeTrack()
        track.playCount = 3
        #expect(!matches(track, "playCount", .contains, "3"))
    }

    @Test("duration compares in seconds")
    func duration() {
        let track = makeTrack(duration: 200)
        #expect(matches(track, "duration", .greaterThan, "199.5"))
        #expect(matches(track, "duration", .lessThanOrEqual, "200"))
        #expect(!matches(track, "duration", .lessThan, "200"))
    }

    @Test("a numeric year compares as a number, anything else as text")
    func year() {
        #expect(matches(makeTrack(year: "1999"), "year", .greaterThan, "1990"))
        #expect(!matches(makeTrack(year: "1999"), "year", .lessThan, "1990"))
        // As text, "999" would sort after "1990"; as a number it is lower.
        #expect(matches(makeTrack(year: "999"), "year", .lessThan, "1990"))

        #expect(matches(makeTrack(year: "Unknown Year"), "year", .contains, "unknown"))
        #expect(!matches(makeTrack(year: "Unknown Year"), "year", .greaterThan, "1990"))
    }

    // MARK: - Boolean and date fields

    @Test("favourite rules only support equality")
    func favourites() {
        var favourite = makeTrack()
        favourite.isFavorite = true
        let plain = makeTrack()

        #expect(matches(favourite, "isFavorite", .equals, "true"))
        #expect(matches(favourite, "isFavorite", .equals, "TRUE"))
        #expect(!matches(favourite, "isFavorite", .equals, "false"))
        #expect(matches(plain, "isFavorite", .equals, "false"))
        #expect(!matches(plain, "isFavorite", .equals, "true"))
        #expect(matches(plain, "isFavorite", .notEquals, "true"))
        #expect(!matches(favourite, "isFavorite", .greaterThan, "true"))
    }

    @Test("a relative window matches dates inside it and the negation matches the rest")
    func relativeDates() {
        var recent = makeTrack()
        recent.lastPlayedDate = daysAgo(1)
        var old = makeTrack()
        old.lastPlayedDate = daysAgo(30)

        #expect(matches(recent, "lastPlayedDate", .inLast, "7days"))
        #expect(!matches(old, "lastPlayedDate", .inLast, "7days"))
        #expect(matches(old, "lastPlayedDate", .inLast, "2months"))
        #expect(matches(recent, "lastPlayedDate", .inLast, "1weeks"))

        #expect(!matches(recent, "lastPlayedDate", .notInLast, "7days"))
        #expect(matches(old, "lastPlayedDate", .notInLast, "7days"))
    }

    @Test("a malformed relative window never matches")
    func malformedRelativeDate() {
        var track = makeTrack()
        track.lastPlayedDate = daysAgo(1)
        #expect(!matches(track, "lastPlayedDate", .inLast, "soon"))
        #expect(!matches(track, "lastPlayedDate", .inLast, "0days"))
        #expect(!matches(track, "lastPlayedDate", .inLast, "7fortnights"))
    }

    @Test("a track that was never played matches no date window")
    func unplayedTrack() {
        let track = makeTrack()
        #expect(!matches(track, "lastPlayedDate", .inLast, "7days"))
        #expect(!matches(track, "lastPlayedDate", .greaterThan, "7days"))
    }

    @Test("the day-count form compares against a cutoff that many days back")
    func dayCountForm() {
        var recent = makeTrack()
        recent.lastPlayedDate = daysAgo(1)
        var old = makeTrack()
        old.lastPlayedDate = daysAgo(30)

        #expect(matches(recent, "lastPlayedDate", .greaterThan, "7days"))
        #expect(!matches(old, "lastPlayedDate", .greaterThan, "7days"))
        #expect(matches(old, "lastPlayedDate", .lessThan, "7days"))
        #expect(!matches(recent, "lastPlayedDate", .lessThan, "7days"))
        #expect(!matches(recent, "lastPlayedDate", .equals, "7days"))
        #expect(!matches(recent, "lastPlayedDate", .greaterThan, "manydays"))
    }

    @Test("a date value in any other format does not match")
    func otherDateFormats() {
        var track = makeTrack()
        track.lastPlayedDate = daysAgo(1)
        #expect(!matches(track, "lastPlayedDate", .greaterThan, "2020-01-01"))
    }

    @Test("an unknown field never matches")
    func unknownField() {
        #expect(!matches(makeTrack(), "bitrate", .equals, "320"))
    }

    // MARK: - Combining rules

    @Test("a group matching all rules needs every one, matching any needs one")
    func matchTypes() {
        let track = makeTrack(title: "Song", artist: "Band", genre: "Rock")
        let hit = Rule(field: "artist", condition: .equals, value: "band")
        let miss = Rule(field: "genre", condition: .equals, value: "jazz")

        #expect(manager.evaluateTrackAgainstCriteria(track, criteria: SmartPlaylistCriteria(matchType: .all, rules: [hit, miss])) == false)
        #expect(manager.evaluateTrackAgainstCriteria(track, criteria: SmartPlaylistCriteria(matchType: .any, rules: [hit, miss])))
        #expect(manager.evaluateTrackAgainstCriteria(track, criteria: SmartPlaylistCriteria(matchType: .all, rules: [hit])))
        #expect(manager.evaluateTrackAgainstCriteria(track, criteria: SmartPlaylistCriteria(matchType: .any, rules: [miss])) == false)
    }

    @Test("nested groups are combined by their own match type")
    func nestedGroups() {
        let rock = Rule(field: "genre", condition: .equals, value: "rock")
        let jazz = Rule(field: "genre", condition: .equals, value: "jazz")
        let loud = Rule(field: "title", condition: .contains, value: "loud")
        let quiet = Rule(field: "title", condition: .contains, value: "quiet")

        // (rock OR jazz) AND (loud OR quiet)
        let criteria = SmartPlaylistCriteria(
            matchType: .all,
            groups: [
                .init(matchType: .any, rules: [rock, jazz]),
                .init(matchType: .any, rules: [loud, quiet])
            ]
        )

        #expect(manager.evaluateTrackAgainstCriteria(makeTrack(title: "Loud", genre: "Rock"), criteria: criteria))
        #expect(manager.evaluateTrackAgainstCriteria(makeTrack(title: "Quiet", genre: "Jazz"), criteria: criteria))
        #expect(!manager.evaluateTrackAgainstCriteria(makeTrack(title: "Loud", genre: "Pop"), criteria: criteria))
        #expect(!manager.evaluateTrackAgainstCriteria(makeTrack(title: "Medium", genre: "Rock"), criteria: criteria))
    }

    @Test("rules and groups at the same level are combined together")
    func rulesAndGroups() {
        let rock = Rule(field: "genre", condition: .equals, value: "rock")
        let longTrack = Rule(field: "duration", condition: .greaterThan, value: "300")
        let criteria = SmartPlaylistCriteria(
            matchType: .any,
            rules: [rock],
            groups: [.init(matchType: .all, rules: [longTrack])]
        )

        #expect(manager.evaluateTrackAgainstCriteria(makeTrack(genre: "Rock", duration: 100), criteria: criteria))
        #expect(manager.evaluateTrackAgainstCriteria(makeTrack(genre: "Pop", duration: 400), criteria: criteria))
        #expect(!manager.evaluateTrackAgainstCriteria(makeTrack(genre: "Pop", duration: 100), criteria: criteria))
    }

    @Test("criteria with no rules match every track when matching all")
    func emptyCriteria() {
        #expect(manager.evaluateTrackAgainstCriteria(makeTrack(), criteria: SmartPlaylistCriteria(matchType: .all)))
        #expect(!manager.evaluateTrackAgainstCriteria(makeTrack(), criteria: SmartPlaylistCriteria(matchType: .any)))
    }

    // MARK: - Whole playlists

    @Test("only smart playlists are evaluated")
    func regularPlaylistIsEmpty() {
        let playlist = Playlist(name: "Mix", tracks: [makeTrack()])
        #expect(manager.evaluateSmartPlaylist(playlist, allTracks: [makeTrack()]).isEmpty)
    }

    @Test("a smart playlist filters, then sorts, then limits")
    func filterSortLimit() {
        let tracks = [
            makeTrack(title: "d", genre: "Rock"),
            makeTrack(title: "a", genre: "Rock"),
            makeTrack(title: "z", genre: "Jazz"),
            makeTrack(title: "c", genre: "Rock"),
            makeTrack(title: "b", genre: "Rock")
        ]
        let rock = Rule(field: "genre", condition: .equals, value: "rock")

        let all = Playlist(name: "Rock", criteria: SmartPlaylistCriteria(rules: [rock], sortBy: "title"))
        #expect(titles(manager.evaluateSmartPlaylist(all, allTracks: tracks)) == ["a", "b", "c", "d"])

        let limited = Playlist(name: "Rock", criteria: SmartPlaylistCriteria(rules: [rock], limit: 2, sortBy: "title"))
        #expect(titles(manager.evaluateSmartPlaylist(limited, allTracks: tracks)) == ["a", "b"])

        let descending = Playlist(
            name: "Rock",
            criteria: SmartPlaylistCriteria(rules: [rock], limit: 2, sortBy: "title", sortAscending: false)
        )
        #expect(titles(manager.evaluateSmartPlaylist(descending, allTracks: tracks)) == ["d", "c"])
    }

    @Test("without a sort the filter keeps the order it was given")
    func unsortedKeepsOrder() {
        let tracks = [makeTrack(title: "b"), makeTrack(title: "a"), makeTrack(title: "c")]
        let playlist = Playlist(name: "All", criteria: SmartPlaylistCriteria())
        #expect(titles(manager.evaluateSmartPlaylist(playlist, allTracks: tracks)) == ["b", "a", "c"])
    }

    @Test("a limit larger than the match count returns every match")
    func generousLimit() {
        let tracks = [makeTrack(title: "a"), makeTrack(title: "b")]
        let playlist = Playlist(name: "All", criteria: SmartPlaylistCriteria(limit: 50))
        #expect(manager.evaluateSmartPlaylist(playlist, allTracks: tracks).count == 2)
    }

    // MARK: - Sorting

    @Test("text fields sort case-insensitively")
    func sortByText() {
        let tracks = [
            makeTrack(title: "banana", artist: "y", album: "Q", albumArtist: "bb", composer: "m"),
            makeTrack(title: "Apple", artist: "X", album: "p", albumArtist: "AA", composer: "N"),
            makeTrack(title: "cherry", artist: "z", album: "R", albumArtist: nil, composer: "L")
        ]

        #expect(titles(manager.sortTracks(tracks, by: "title", ascending: true)) == ["Apple", "banana", "cherry"])
        #expect(titles(manager.sortTracks(tracks, by: "artist", ascending: true)) == ["Apple", "banana", "cherry"])
        #expect(titles(manager.sortTracks(tracks, by: "album", ascending: true)) == ["Apple", "banana", "cherry"])
        // A missing album artist sorts as an empty string, so it comes first.
        #expect(titles(manager.sortTracks(tracks, by: "albumArtist", ascending: true)) == ["cherry", "Apple", "banana"])
        #expect(titles(manager.sortTracks(tracks, by: "composer", ascending: true)) == ["cherry", "banana", "Apple"])
    }

    @Test("numeric fields sort by value, and descending reverses the order")
    func sortByNumbers() {
        var low = makeTrack(title: "low", duration: 100)
        low.playCount = 1
        var mid = makeTrack(title: "mid", duration: 200)
        mid.playCount = 5
        var high = makeTrack(title: "high", duration: 300)
        high.playCount = 9
        let tracks = [mid, high, low]

        #expect(titles(manager.sortTracks(tracks, by: "playCount", ascending: true)) == ["low", "mid", "high"])
        #expect(titles(manager.sortTracks(tracks, by: "playCount", ascending: false)) == ["high", "mid", "low"])
        #expect(titles(manager.sortTracks(tracks, by: "duration", ascending: true)) == ["low", "mid", "high"])
    }

    @Test("date fields sort oldest first, with a missing date counted as the oldest")
    func sortByDates() {
        var played = makeTrack(title: "played")
        played.lastPlayedDate = daysAgo(1)
        played.dateAdded = daysAgo(1)
        var earlier = makeTrack(title: "earlier")
        earlier.lastPlayedDate = daysAgo(10)
        earlier.dateAdded = daysAgo(10)
        var never = makeTrack(title: "never")
        never.lastPlayedDate = nil
        never.dateAdded = nil
        let tracks = [played, never, earlier]

        #expect(titles(manager.sortTracks(tracks, by: "lastPlayedDate", ascending: true)) == ["never", "earlier", "played"])
        #expect(titles(manager.sortTracks(tracks, by: "dateAdded", ascending: true)) == ["never", "earlier", "played"])
        #expect(titles(manager.sortTracks(tracks, by: "dateAdded", ascending: false)) == ["played", "earlier", "never"])
    }

    @Test("sorting by a field it does not know keeps every track")
    func sortByUnknownField() {
        let tracks = [makeTrack(title: "a"), makeTrack(title: "b"), makeTrack(title: "c")]
        let sorted = manager.sortTracks(tracks, by: "bitrate", ascending: true)
        #expect(Set(titles(sorted)) == ["a", "b", "c"])
    }
}
