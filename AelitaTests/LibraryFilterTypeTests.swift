import Foundation
import Testing
@testable import Aelita

// Pure properties (no global state).
@Suite("LibraryFilterType properties")
struct LibraryFilterTypePropertyTests {
    @Test("there are eight filter types and raw values round-trip")
    func casesAndRawValues() {
        #expect(LibraryFilterType.allCases.count == 8)
        for type in LibraryFilterType.allCases {
            #expect(LibraryFilterType(rawValue: type.rawValue) == type)
        }
        #expect(LibraryFilterType(rawValue: "Nope") == nil)
    }

    @Test("release type: override, then tag, then title", arguments: [
        (nil, nil, "Revolver", ReleaseType.album),
        (nil, "ep", "Revolver", .ep),
        (nil, "single; remix", "Revolver", .single),
        (nil, "album; compilation", "Hits - Single", .album),
        (nil, nil, "Help - Single", .single),
        (nil, nil, "Help - EP", .ep),
        (nil, nil, "Sleep", .album),
        ("album", "single", "Help - Single", .album)
    ] as [(String?, String?, String, ReleaseType)])
    func releaseType(override: String?, tag: String?, title: String, expected: ReleaseType) {
        #expect(ReleaseType.resolve(override: override, tag: tag, title: title) == expected)
    }

    @Test("stable indexes follow declaration order and are unique")
    func stableIndexes() {
        #expect(LibraryFilterType.allCases.map(\.stableIndex) == Array(0..<LibraryFilterType.allCases.count))
    }

    @Test("database columns", arguments: [
        (LibraryFilterType.artists, "artist"),
        (LibraryFilterType.albums, "album"),
        (LibraryFilterType.singlesAndEPs, "album"),
        (LibraryFilterType.albumArtists, "album_artist"),
        (LibraryFilterType.composers, "composer"),
        (LibraryFilterType.genres, "genre"),
        (LibraryFilterType.decades, "year"),
        (LibraryFilterType.years, "year")
    ])
    func databaseColumn(type: LibraryFilterType, column: String) {
        #expect(type.databaseColumn == column)
    }

    @Test("the unknown placeholder is 'Unknown ' plus the singular raw value", arguments: LibraryFilterType.allCases)
    func unknownPlaceholder(type: LibraryFilterType) {
        #expect(type.unknownPlaceholder == "Unknown \(type.rawValue.dropLast())")
    }

    @Test("only the three artist-like categories use multi-artist parsing, each with its own role")
    func artistRoles() {
        #expect(LibraryFilterType.artists.artistRole == TrackArtist.Role.artist)
        #expect(LibraryFilterType.albumArtists.artistRole == TrackArtist.Role.albumArtist)
        #expect(LibraryFilterType.composers.artistRole == TrackArtist.Role.composer)
        for type in [LibraryFilterType.albums, .genres, .decades, .years] {
            #expect(type.artistRole == nil)
            #expect(type.usesMultiArtistParsing == false)
        }
        for type in [LibraryFilterType.artists, .albumArtists, .composers] {
            #expect(type.usesMultiArtistParsing)
        }
    }

    @Test("localizedDisplay only translates the unknown placeholder of the same type")
    func localizedDisplay() {
        for type in LibraryFilterType.allCases {
            #expect(type.localizedDisplay(type.unknownPlaceholder) == type.localizedUnknownPlaceholder)
            #expect(type.localizedDisplay("Real Value") == "Real Value")
            #expect(type.localizedDisplay("") == "")
        }
        #expect(LibraryFilterType.artists.localizedDisplay("Unknown Album") == "Unknown Album")
    }

    @Test("every presentation string and icon is non-empty", arguments: LibraryFilterType.allCases)
    func presentationIsPopulated(type: LibraryFilterType) {
        #expect(!type.singularDisplayName.isEmpty)
        #expect(!type.pluralDisplayName.isEmpty)
        #expect(!type.localizedUnknownPlaceholder.isEmpty)
        #expect(!type.allItemsTitle.isEmpty)
        #expect(!type.filterPlaceholder.isEmpty)
        #expect(!type.emptyStateMessage.isEmpty)
        #expect(!type.icon.isEmpty)
        #expect(!type.allItemIcon.isEmpty)
    }

    @Test("the item count label contains the count", arguments: LibraryFilterType.allCases)
    func itemCountLabel(type: LibraryFilterType) {
        #expect(type.itemCountLabel(37).contains("37"))
    }

    // MARK: - getValue

    @Test("getValue reads the matching track field")
    func getValueReadsFields() {
        let track = makeTrack(
            artist: "Some Artist", album: "Some Album", albumArtist: "Some Album Artist",
            composer: "Some Composer", genre: "Some Genre", year: "1994"
        )
        #expect(LibraryFilterType.artists.getValue(from: track) == "Some Artist")
        #expect(LibraryFilterType.albums.getValue(from: track) == "Some Album")
        #expect(LibraryFilterType.albumArtists.getValue(from: track) == "Some Album Artist")
        #expect(LibraryFilterType.composers.getValue(from: track) == "Some Composer")
        #expect(LibraryFilterType.genres.getValue(from: track) == "Some Genre")
        #expect(LibraryFilterType.years.getValue(from: track) == "1994")
    }

    @Test("a missing album artist reads as an empty string")
    func getValueMissingAlbumArtist() {
        #expect(LibraryFilterType.albumArtists.getValue(from: makeTrack(albumArtist: nil)) == "")
    }

    @Test("decades are derived from the first four characters of the year", arguments: [
        ("1994", "1990s"),
        ("1990", "1990s"),
        ("1999", "1990s"),
        ("2000", "2000s"),
        ("2019", "2010s"),
        ("1994-05-01", "1990s"),
        ("1969", "1960s")
    ])
    func decadeFromYear(year: String, decade: String) {
        #expect(LibraryFilterType.decades.getValue(from: makeTrack(year: year)) == decade)
    }

    @Test("an unparsable year has the unknown decade", arguments: ["", "abc", "Unknown Year", "19x4"])
    func unknownDecade(year: String) {
        #expect(LibraryFilterType.decades.getValue(from: makeTrack(year: year)) == "Unknown Decade")
    }

    // MARK: - trackMatches (non artist types)

    @Test("exact-match categories compare case-sensitively")
    func exactMatch() {
        let track = makeTrack(album: "Greatest Hits", genre: "Rock", year: "1994")
        #expect(LibraryFilterType.albums.trackMatches(track, filterValue: "Greatest Hits"))
        #expect(LibraryFilterType.albums.trackMatches(track, filterValue: "greatest hits") == false)
        #expect(LibraryFilterType.genres.trackMatches(track, filterValue: "Rock"))
        #expect(LibraryFilterType.genres.trackMatches(track, filterValue: "Jazz") == false)
        #expect(LibraryFilterType.years.trackMatches(track, filterValue: "1994"))
        #expect(LibraryFilterType.years.trackMatches(track, filterValue: "1995") == false)
    }

    @Test("an album filter matches by title only, so it cannot tell same-titled albums apart")
    func albumMatchIsByTitleOnly() {
        let first = makeTrack(album: "Greatest Hits", albumId: 1)
        let second = makeTrack(album: "Greatest Hits", albumId: 2)
        // Documents the contract: callers that need one specific album must filter on `albumId`.
        #expect(LibraryFilterType.albums.trackMatches(first, filterValue: "Greatest Hits"))
        #expect(LibraryFilterType.albums.trackMatches(second, filterValue: "Greatest Hits"))
    }

    @Test("the unknown placeholder matches empty and placeholder values", arguments: [
        LibraryFilterType.albums, LibraryFilterType.genres, LibraryFilterType.years,
        LibraryFilterType.albumArtists, LibraryFilterType.composers
    ])
    func unknownPlaceholderMatching(type: LibraryFilterType) {
        let empty = makeTrack(album: "", albumArtist: nil, composer: "", genre: "", year: "")
        let placeholder = makeTrack(
            album: type.unknownPlaceholder, albumArtist: type.unknownPlaceholder,
            composer: type.unknownPlaceholder, genre: type.unknownPlaceholder, year: type.unknownPlaceholder
        )
        let known = makeTrack(album: "A", albumArtist: "A", composer: "A", genre: "A", year: "1999")
        #expect(type.trackMatches(empty, filterValue: type.unknownPlaceholder))
        #expect(type.trackMatches(placeholder, filterValue: type.unknownPlaceholder))
        #expect(type.trackMatches(known, filterValue: type.unknownPlaceholder) == false)
    }

    @Test("decade matching", arguments: [
        ("1994", "1990s", true),
        ("1990", "1990s", true),
        ("1999", "1990s", true),
        ("2000", "1990s", false),
        ("1989", "1990s", false),
        ("2005", "2000s", true),
        ("abc", "1990s", false),
        ("", "1990s", false)
    ])
    func decadeMatching(year: String, decade: String, expected: Bool) {
        #expect(LibraryFilterType.decades.trackMatches(makeTrack(year: year), filterValue: decade) == expected)
    }

    @Test("the unknown decade matches empty, out-of-range and unparsable years", arguments: [
        ("", true),
        ("Unknown Year", true),
        ("abc", true),
        ("1850", true),
        ("2150", true),
        ("1900", false),
        ("2100", false),
        ("1994", false),
        ("2024", false)
    ])
    func unknownDecadeMatching(year: String, expected: Bool) {
        let type = LibraryFilterType.decades
        #expect(type.trackMatches(makeTrack(year: year), filterValue: type.unknownPlaceholder) == expected)
    }

    // MARK: - Filter requests

    @Test("filter item generation: generic categories count tracks per value, blanks become 'Unknown X'")
    func genericFilterItems() {
        let tracks = [
            makeTrack(genre: "Rock"), makeTrack(genre: "Rock"), makeTrack(genre: "Jazz"),
            makeTrack(genre: ""), makeTrack(genre: "")
        ]
        let items = LibraryFilterType.genres.getFilterItems(from: tracks)
        let counts = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.count) })
        #expect(counts == ["Rock": 2, "Jazz": 1, "Unknown Genre": 2])
        #expect(items.allSatisfy { $0.filterType == .genres && !$0.isAllItem && $0.albumId == nil })
    }

    @Test("filter item generation for decades and years")
    func decadeAndYearItems() {
        let tracks = [makeTrack(year: "1994"), makeTrack(year: "1999"), makeTrack(year: "2001"), makeTrack(year: "")]

        let decades = Dictionary(uniqueKeysWithValues: LibraryFilterType.decades.getFilterItems(from: tracks).map { ($0.name, $0.count) })
        #expect(decades == ["1990s": 2, "2000s": 1, "Unknown Decade": 1])

        let years = Dictionary(uniqueKeysWithValues: LibraryFilterType.years.getFilterItems(from: tracks).map { ($0.name, $0.count) })
        #expect(years == ["1994": 1, "1999": 1, "2001": 1, "Unknown Year": 1])
    }

    @Test("no tracks, no items")
    func noTracks() {
        for type in LibraryFilterType.allCases {
            #expect(type.getFilterItems(from: []).isEmpty)
        }
    }

    @Test("album items are produced per distinct title")
    func albumItemsPerTitle() {
        let tracks = [makeTrack(album: "A"), makeTrack(album: "A"), makeTrack(album: "B"), makeTrack(album: "")]
        let counts = Dictionary(uniqueKeysWithValues: LibraryFilterType.albums.getFilterItems(from: tracks).map { ($0.name, $0.count) })
        #expect(counts == ["A": 2, "B": 1, "Unknown Album": 1])
    }
}

// Tests that go through `ArtistParser`, whose lookup tables are process-wide.
extension SharedState {
    @Suite("LibraryFilterType artist handling")
    struct LibraryFilterTypeArtistTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        @Test("a track matches any artist of a multi-artist string")
        func multiArtistMatch() {
            let track = makeTrack(artist: "Alpha feat. Beta")
            #expect(LibraryFilterType.artists.trackMatches(track, filterValue: "Alpha"))
            #expect(LibraryFilterType.artists.trackMatches(track, filterValue: "Beta"))
            #expect(LibraryFilterType.artists.trackMatches(track, filterValue: "Gamma") == false)
        }

        @Test("artist matching is normalised, so case differences do not matter")
        func normalisedMatch() {
            let track = makeTrack(artist: "Alpha feat. Beta")
            #expect(LibraryFilterType.artists.trackMatches(track, filterValue: "alpha"))
            #expect(LibraryFilterType.artists.trackMatches(track, filterValue: "BETA"))
        }

        @Test("the unknown artist matches empty and placeholder artists only")
        func unknownArtist() {
            let type = LibraryFilterType.artists
            #expect(type.trackMatches(makeTrack(artist: ""), filterValue: type.unknownPlaceholder))
            #expect(type.trackMatches(makeTrack(artist: "Unknown Artist"), filterValue: type.unknownPlaceholder))
            #expect(type.trackMatches(makeTrack(artist: "Someone"), filterValue: type.unknownPlaceholder) == false)
        }

        @Test("album artists and composers are parsed like artists")
        func otherArtistRoles() {
            let track = makeTrack(albumArtist: "Alpha & Beta", composer: "Gamma; Delta")
            #expect(LibraryFilterType.albumArtists.trackMatches(track, filterValue: "Beta"))
            #expect(LibraryFilterType.composers.trackMatches(track, filterValue: "Delta"))
            #expect(LibraryFilterType.composers.trackMatches(track, filterValue: "Alpha") == false)
        }

        @Test("artist filter items merge variants and count each track once per artist")
        func artistFilterItems() {
            let tracks = [
                makeTrack(artist: "A feat. B"),
                makeTrack(artist: "A"),
                makeTrack(artist: "a"),
                makeTrack(artist: "C")
            ]
            let items = LibraryFilterType.artists.getFilterItems(from: tracks)
            let counts = Dictionary(uniqueKeysWithValues: items.map { ($0.name.lowercased(), $0.count) })
            #expect(counts == ["a": 3, "b": 1, "c": 1])
            #expect(items.allSatisfy { $0.filterType == .artists })
        }

        @Test("a track with an empty artist counts towards the unknown artist")
        func unknownArtistItem() {
            let items = LibraryFilterType.artists.getFilterItems(from: [makeTrack(artist: ""), makeTrack(artist: "")])
            #expect(items.count == 1)
            #expect(items.first?.name == "Unknown Artist")
            #expect(items.first?.count == 2)
        }

        @Test("the same track is counted once even if an artist is listed twice")
        func duplicateArtistInOneTrack() {
            let items = LibraryFilterType.artists.getFilterItems(from: [makeTrack(artist: "A; a")])
            #expect(items.count == 1)
            #expect(items.first?.count == 1)
        }
    }
}
