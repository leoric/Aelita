import Foundation
import GRDB
import Testing
@testable import Aelita

@Suite("Playlist model")
struct PlaylistModelTests {
    private func stored(_ id: Int64, album: Int64? = nil, artwork: UInt8? = nil, duration: Double = 100) -> Track {
        var track = makeTrack(title: "Track \(id)", duration: duration)
        track.trackId = id
        track.albumId = album
        track.albumArtworkData = artwork.map { Data([$0]) }
        return track
    }

    private func restored(
        type: PlaylistType,
        contentEditable: Bool = true,
        editable: Bool = true,
        tracks: [Track] = []
    ) -> Playlist {
        Playlist(
            id: UUID(),
            name: "Restored",
            tracks: tracks,
            dateCreated: Date(timeIntervalSince1970: 1_000),
            dateModified: Date(timeIntervalSince1970: 1_000),
            coverArtworkData: nil,
            type: type,
            isUserEditable: editable,
            isContentEditable: contentEditable,
            smartCriteria: type == .smart ? SmartPlaylistCriteria() : nil
        )
    }

    // MARK: - Initializers

    @Test("a new regular playlist is editable and starts empty")
    func regularDefaults() {
        let playlist = Playlist(name: "Mine")
        #expect(playlist.type == .regular)
        #expect(playlist.isUserEditable)
        #expect(playlist.isContentEditable)
        #expect(playlist.tracks.isEmpty)
        #expect(playlist.smartCriteria == nil)
        #expect(playlist.coverArtworkData == nil)
    }

    @Test("a smart playlist carries its criteria and cannot be filled by hand")
    func smartDefaults() {
        let criteria = SmartPlaylistCriteria(limit: 25, sortBy: "playCount", sortAscending: false)
        let playlist = Playlist(name: "Top", criteria: criteria)

        #expect(playlist.type == .smart)
        #expect(playlist.smartCriteria == criteria)
        #expect(playlist.trackLimit == 25)
        #expect(!playlist.isUserEditable)
        #expect(!playlist.isContentEditable)
    }

    @Test("a station collection is its own kind of playlist")
    func stationCollectionDefaults() {
        let playlist = Playlist(stationCollectionNamed: "Radio")
        #expect(playlist.type == .stations)
        #expect(playlist.isUserEditable)
        #expect(playlist.isContentEditable)
        #expect(playlist.tracks.isEmpty)
        #expect(playlist.smartCriteria == nil)
    }

    @Test("playlists are the same playlist when their ids match")
    func identity() {
        let original = Playlist(name: "Same")
        var renamed = original
        renamed.name = "Different"

        #expect(original == renamed)
        #expect(original != Playlist(name: "Same"))
        #expect(Set([original, renamed]).count == 1)
    }

    // MARK: - Membership

    @Test("adding a track appends it once and refreshes the modified date")
    func addTrack() {
        var playlist = restored(type: .regular)
        let track = stored(1)

        playlist.addTrack(track)
        playlist.addTrack(track)

        #expect(playlist.tracks.count == 1)
        #expect(playlist.dateModified > Date(timeIntervalSince1970: 1_000))
    }

    @Test("only a regular playlist that allows it can be edited by hand")
    func addTrackGuards() {
        var smart = restored(type: .smart)
        var locked = restored(type: .regular, contentEditable: false)
        var collection = restored(type: .stations)

        smart.addTrack(stored(1))
        locked.addTrack(stored(1))
        collection.addTrack(stored(1))

        #expect(smart.tracks.isEmpty)
        #expect(locked.tracks.isEmpty)
        #expect(collection.tracks.isEmpty)
    }

    @Test("removing a track matches by its database id")
    func removeByDatabaseId() {
        var playlist = restored(type: .regular, tracks: [stored(1), stored(2), stored(3)])
        // A different instance of the same stored track, as a reloaded library produces.
        playlist.removeTrack(stored(2))

        #expect(playlist.tracks.compactMap(\.trackId) == [1, 3])
        #expect(playlist.dateModified > Date(timeIntervalSince1970: 1_000))
    }

    @Test("a track with no database id is removed by identity")
    func removeByIdentity() {
        let unsaved = makeTrack(title: "Unsaved")
        let other = makeTrack(title: "Other")
        var playlist = restored(type: .regular, tracks: [unsaved, other])

        playlist.removeTrack(unsaved)

        #expect(playlist.tracks.map(\.title) == ["Other"])
    }

    @Test("removal is refused on playlists that cannot be edited by hand")
    func removeGuards() {
        var smart = restored(type: .smart, tracks: [stored(1)])
        var locked = restored(type: .regular, contentEditable: false, tracks: [stored(1)])

        smart.removeTrack(stored(1))
        locked.removeTrack(stored(1))

        #expect(smart.tracks.count == 1)
        #expect(locked.tracks.count == 1)
    }

    @Test("the total duration adds the tracks up and formats like a track length")
    func totalDuration() {
        let playlist = restored(type: .regular, tracks: [stored(1, duration: 3_000), stored(2, duration: 725)])
        #expect(playlist.totalDuration == 3_725)
        #expect(playlist.formattedTotalDuration == "1:02:05")
        #expect(restored(type: .regular).totalDuration == 0)
    }

    @Test("discover and in-memory evaluation depend on who owns the playlist and whether it refreshes")
    func eligibilityFlags() {
        let auto = Playlist(name: "Auto", criteria: SmartPlaylistCriteria(), isUserEditable: true)
        let frozen = Playlist(name: "Frozen", criteria: SmartPlaylistCriteria(autoUpdate: false), isUserEditable: true)
        let builtIn = Playlist(name: "Built-in", criteria: SmartPlaylistCriteria())
        let regular = Playlist(name: "Regular")

        #expect(auto.isDiscoverEligible)
        #expect(!builtIn.isDiscoverEligible)
        #expect(regular.isDiscoverEligible)

        #expect(auto.needsInMemorySmartEvaluation)
        #expect(!frozen.needsInMemorySmartEvaluation)
        #expect(!regular.needsInMemorySmartEvaluation)
    }

    // MARK: - Persistence

    @Test("a smart playlist reads back from the database with its criteria")
    func databaseRoundTrip() throws {
        let library = try TestLibrary()
        let criteria = SmartPlaylistCriteria(
            matchType: .any,
            rules: [.init(field: "genre", condition: .equals, value: "Rock")],
            groups: [.init(matchType: .all, rules: [.init(field: "year", condition: .greaterThan, value: "1990")])],
            limit: 10,
            sortBy: "playCount",
            sortAscending: false,
            autoUpdate: false
        )
        var playlist = Playlist(name: "Stored", criteria: criteria, isUserEditable: true)
        playlist.sortOrder = 7
        playlist.coverArtworkData = Data([1, 2, 3])

        try library.queue.write { db in try playlist.insert(db) }
        let fetched = try library.queue.read { db in
            try Playlist.filter(Playlist.Columns.id == playlist.id.uuidString).fetchOne(db)
        }
        let loaded = try #require(fetched)

        #expect(loaded.id == playlist.id)
        #expect(loaded.name == "Stored")
        #expect(loaded.type == .smart)
        #expect(loaded.isUserEditable)
        #expect(!loaded.isContentEditable)
        #expect(loaded.sortOrder == 7)
        #expect(loaded.coverArtworkData == Data([1, 2, 3]))
        #expect(loaded.smartCriteria == criteria)
        #expect(loaded.tracks.isEmpty)
    }

    @Test("a stored row with an unknown type or broken criteria still loads")
    func databaseTolerance() throws {
        let library = try TestLibrary()
        let id = UUID()
        try library.queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO playlists (
                        id, name, type, is_user_editable, is_content_editable,
                        date_created, date_modified, smart_criteria, sort_order
                    ) VALUES (?, 'Odd', 'bogus', 1, 1, ?, ?, '{not json', 0)
                    """,
                arguments: [id.uuidString, Date(), Date()]
            )
        }

        let fetched = try library.queue.read { db in
            try Playlist.filter(Playlist.Columns.id == id.uuidString).fetchOne(db)
        }
        let loaded = try #require(fetched)

        #expect(loaded.type == .regular)
        #expect(loaded.smartCriteria == nil)
    }

    // MARK: - Criteria

    @Test("criteria saved before groups and auto-update existed still decode")
    func legacyCriteria() throws {
        let json = """
            {"matchType":"all","rules":[{"field":"genre","condition":"equals","value":"Rock"}]}
            """
        let criteria = try JSONDecoder().decode(SmartPlaylistCriteria.self, from: Data(json.utf8))

        #expect(criteria.rules.count == 1)
        #expect(criteria.groups.isEmpty)
        #expect(criteria.limit == nil)
        #expect(criteria.sortBy == nil)
        #expect(criteria.sortAscending)
        #expect(criteria.autoUpdate)
    }

    @Test("a rule group without rules or subgroups decodes as empty")
    func sparseGroup() throws {
        let group = try JSONDecoder().decode(SmartPlaylistCriteria.RuleGroup.self, from: Data(#"{"matchType":"any"}"#.utf8))
        #expect(group.matchType == .any)
        #expect(group.rules.isEmpty)
        #expect(group.groups.isEmpty)
    }

    @Test("criteria survive encoding unchanged")
    func criteriaRoundTrip() throws {
        let criteria = SmartPlaylistCriteria(
            matchType: .any,
            rules: [.init(field: "rating", condition: .greaterThanOrEqual, value: "4")],
            groups: [.init(rules: [.init(field: "title", condition: .notContains, value: "live")])],
            limit: 50,
            sortBy: "dateAdded",
            sortAscending: false,
            autoUpdate: false
        )
        let decoded = try JSONDecoder().decode(SmartPlaylistCriteria.self, from: JSONEncoder().encode(criteria))
        #expect(decoded == criteria)
    }

    @Test("a field is referenced if any rule at any depth tests it")
    func references() {
        let criteria = SmartPlaylistCriteria(
            rules: [.init(field: "genre", condition: .equals, value: "Rock")],
            groups: [.init(groups: [.init(rules: [.init(field: "rating", condition: .equals, value: "5")])])]
        )

        #expect(criteria.references(field: "genre"))
        #expect(criteria.references(field: "rating"))
        #expect(!criteria.references(field: "year"))
        #expect(criteria.groups[0].references(field: "rating"))
        #expect(!criteria.groups[0].references(field: "genre"))
    }

    @Test("negated conditions point at their affirmative twin")
    func conditionTwins() {
        typealias Condition = SmartPlaylistCriteria.Condition
        #expect(Condition.notEquals.affirmativeTwin == .equals)
        #expect(Condition.notContains.affirmativeTwin == .contains)
        #expect(Condition.notStartsWith.affirmativeTwin == .startsWith)
        #expect(Condition.notEndsWith.affirmativeTwin == .endsWith)
        #expect(Condition.notInLast.affirmativeTwin == .inLast)
        #expect(Condition.equals.affirmativeTwin == nil)
        #expect(Condition.regex.affirmativeTwin == nil)

        #expect(Condition.inLast.isRelativeDate)
        #expect(Condition.notInLast.isRelativeDate)
        #expect(!Condition.greaterThan.isRelativeDate)
    }

    @Test("the built-in playlists are the three the app ships")
    func defaultPlaylists() {
        let defaults = Playlist.createDefaultSmartPlaylists()

        #expect(defaults.map(\.name) == [DefaultPlaylists.favorites, DefaultPlaylists.mostPlayed, DefaultPlaylists.recentlyPlayed])
        #expect(defaults.allSatisfy { $0.type == .smart && !$0.isUserEditable })
        #expect(defaults[1].trackLimit == 25)
        #expect(defaults[1].smartCriteria?.sortAscending == false)
        #expect(defaults[2].smartCriteria?.sortBy == "lastPlayedDate")
    }

    @Test("favorites follow the loved flag or a five-star rating")
    func favoritesCriteria() {
        let loved = Playlist.favoritesCriteria(for: .loved)
        #expect(loved.rules == [.init(field: "isFavorite", condition: .equals, value: "true")])
        #expect(loved.sortBy == "dateAdded")
        #expect(loved.sortAscending)

        let rated = Playlist.favoritesCriteria(for: .rating)
        #expect(rated.rules == [.init(field: "rating", condition: .equals, value: "5")])
    }

    // MARK: - Artwork

    @Test("membership digests ignore order and tell different sets apart")
    func membershipDigest() {
        #expect(Playlist.membershipDigest(of: [1, 2, 3]) == Playlist.membershipDigest(of: [3, 1, 2]))
        #expect(Playlist.membershipDigest(of: [1, 4]) != Playlist.membershipDigest(of: [2, 3]))
        #expect(Playlist.membershipDigest(of: [1, 2]) != Playlist.membershipDigest(of: [1, 2, 3]))
    }

    @Test("the artwork signature moves with membership and edits but not with order")
    func artworkSignature() {
        var playlist = restored(type: .regular, tracks: [stored(1), stored(2)])
        playlist.trackCount = 2
        let original = playlist.artworkSignature

        var reordered = playlist
        reordered.tracks = playlist.tracks.reversed()
        #expect(reordered.artworkSignature == original)

        var changed = playlist
        changed.tracks.append(stored(3))
        #expect(changed.artworkSignature != original)

        var counted = playlist
        counted.trackCount = 5
        #expect(counted.artworkSignature != original)

        var edited = playlist
        edited.dateModified = Date(timeIntervalSince1970: 2_000)
        #expect(edited.artworkSignature != original)
    }

    @Test("a custom cover is its own signature and its own artwork")
    func customCover() async {
        var playlist = restored(type: .regular, tracks: [stored(1, album: 1, artwork: 1)])
        playlist.coverArtworkData = Data([1, 2, 3])
        let original = playlist.artworkSignature

        #expect(playlist.artworkData == Data([1, 2, 3]))
        #expect(await playlist.warmArtworkCacheIfNeeded() == Data([1, 2, 3]))
        #expect(original.contains("custom-3"))

        playlist.coverArtworkData = Data([1, 2, 3, 4])
        #expect(playlist.artworkSignature != original)
    }

    @Test("a playlist without artwork has no cover to show")
    func noCover() async {
        let playlist = restored(type: .regular, tracks: [stored(1), stored(2)])
        #expect(playlist.artworkData == nil)
        #expect(await playlist.warmArtworkCacheIfNeeded() == nil)
        #expect(playlist.collageArtworkSources().isEmpty)
        #expect(Playlist.renderCollageArtwork(fromArtwork: []) == nil)
    }

    @Test("the collage takes one track per album first, in a stable order, up to four")
    func collageSelection() {
        // Albums 10, 10, 11, 12, 12, 13: the first track of each album comes first.
        let tracks = [
            stored(6, album: 13, artwork: 6),
            stored(2, album: 10, artwork: 2),
            stored(4, album: 12, artwork: 4),
            stored(1, album: 10, artwork: 1),
            stored(5, album: 12, artwork: 5),
            stored(3, album: 11, artwork: 3)
        ]
        let playlist = restored(type: .regular, tracks: tracks)

        #expect(playlist.collageArtworkSources().compactMap { $0?.first } == [1, 3, 4, 6])

        var reversed = playlist
        reversed.tracks = tracks.reversed()
        #expect(reversed.collageArtworkSources().compactMap { $0?.first } == [1, 3, 4, 6])
    }

    @Test("the collage fills remaining slots with repeats from an album, and skips tracks without artwork")
    func collageFill() {
        let playlist = restored(type: .regular, tracks: [
            stored(1, album: 1, artwork: 1),
            stored(2, album: 1, artwork: 2),
            stored(3, album: 2, artwork: 3),
            stored(4, album: 3, artwork: nil)
        ])

        #expect(playlist.collageArtworkSources().compactMap { $0?.first } == [1, 3, 2])
    }

    @Test("a shuffled collage picks from the same pool")
    func collageShuffled() {
        let tracks = (1...8).map { stored(Int64($0), album: Int64($0), artwork: UInt8($0)) }
        let playlist = restored(type: .regular, tracks: tracks)

        let picked = playlist.collageArtworkSources(shuffled: true).compactMap { $0?.first }

        #expect(picked.count == 4)
        #expect(Set(picked).count == 4)
        #expect(Set(picked).isSubset(of: Set((1...8).map { UInt8($0) })))
    }
}
