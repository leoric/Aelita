import Foundation
import Testing
@testable import Aelita

@Suite("Album")
struct AlbumTests {
    @Test("a new album stores its title, normalised title and sort title")
    func initialisation() {
        let album = Album(title: "Greatest Hits")
        #expect(album.title == "Greatest Hits")
        #expect(album.normalizedTitle == "greatest hits")
        #expect(album.sortTitle == "Greatest Hits")
        #expect(album.id == nil)
    }

    @Test("title normalisation", arguments: [
        ("Greatest Hits", "greatest hits"),
        ("GREATEST HITS", "greatest hits"),
        ("  Greatest Hits  ", "greatest hits"),
        ("The Wall", "wall"),
        ("Abbey Road - Remastered", "abbey road remastered"),
        ("Two  Spaces", "two spaces"),
        ("", "")
    ])
    func normalisation(title: String, expected: String) {
        #expect(Album.normalizeTitle(title) == expected)
    }

    @Test("albums with the same title share a normalised title, which is why titles cannot identify an album")
    func sameTitleSameNormalisedTitle() {
        #expect(Album(title: "Greatest Hits").normalizedTitle == Album(title: "GREATEST HITS").normalizedTitle)
    }

    @Test("normalisation does not rewrite the inside of words")
    func normalisationKeepsWords() {
        withKnownIssue("'the ' is stripped even inside a word, so \"Breathe Me\" normalises to \"breame\"") {
            #expect(Album.normalizeTitle("Breathe Me") == "breathe me")
        }
    }
}

@Suite("AlbumEntity")
struct AlbumEntityTests {
    @Test("an entity with an album id has an id derived from it")
    func idDerivedFromAlbumId() {
        let entity = AlbumEntity(name: "Greatest Hits", trackCount: 3, albumId: 7)
        #expect(entity.id == UUID(uuidString: "00000000-0000-0000-0000-000000000007"))
        #expect(entity.albumId == 7)
    }

    @Test("REGRESSION: same-titled albums with different album ids get different entity ids")
    func sameTitleDifferentAlbumIds() {
        let first = AlbumEntity(name: "Greatest Hits", trackCount: 3, albumId: 1, artistName: "Artist A")
        let second = AlbumEntity(name: "Greatest Hits", trackCount: 3, albumId: 2, artistName: "Artist B")
        #expect(first.id != second.id)
        #expect(first.name == second.name)
    }

    @Test("the same album id always gives the same entity id, whatever the title says")
    func sameAlbumIdSameEntityId() {
        let first = AlbumEntity(name: "Greatest Hits", trackCount: 3, albumId: 5)
        let renamed = AlbumEntity(name: "Greatest Hits (Remaster)", trackCount: 9, albumId: 5)
        #expect(first.id == renamed.id)
    }

    @Test("without an album id the entity id comes from the lowercased title")
    func idFromTitle() {
        let lower = AlbumEntity(name: "greatest hits", trackCount: 1)
        let mixed = AlbumEntity(name: "Greatest Hits", trackCount: 1)
        let other = AlbumEntity(name: "Other", trackCount: 1)
        #expect(lower.id == mixed.id)
        #expect(lower.id != other.id)
        #expect(mixed.albumId == nil)
    }

    @Test("an id-based entity never collides with a title-based one")
    func idBasedVersusTitleBased() {
        #expect(AlbumEntity(name: "Greatest Hits", trackCount: 1, albumId: 1).id != AlbumEntity(name: "Greatest Hits", trackCount: 1).id)
    }

    @Test("the detailed initialiser keeps its metadata")
    func metadata() {
        let added = Date(timeIntervalSince1970: 1_000)
        let artwork = Data([1, 2, 3])
        let entity = AlbumEntity(
            name: "Album", trackCount: 4, artworkData: artwork, albumId: 9,
            year: "1994", duration: 600, artistName: "Someone", dateAdded: added
        )
        #expect(entity.trackCount == 4)
        #expect(entity.artworkData == artwork)
        #expect(entity.year == "1994")
        #expect(entity.subtitle == "1994")
        #expect(entity.duration == 600)
        #expect(entity.artistName == "Someone")
        #expect(entity.dateAdded == added)
        #expect(entity.tracks.isEmpty)
    }

    @Test("building from tracks counts them and borrows the first artwork found")
    func fromTracks() {
        var withArt = makeTrack(title: "With art")
        withArt.setArtworkData(Data([9, 9]))
        let entity = AlbumEntity(name: "Album", tracks: [makeTrack(title: "No art"), withArt])
        #expect(entity.trackCount == 2)
        #expect(entity.tracks.count == 2)
        #expect(entity.artworkData == Data([9, 9]))
        #expect(entity.albumId == nil)
        #expect(entity.subtitle == nil)
    }

    @Test("the unknown album placeholder is localised for display only")
    func displayName() {
        let unknown = AlbumEntity(name: LibraryFilterType.albums.unknownPlaceholder, trackCount: 1)
        #expect(unknown.displayName == LibraryFilterType.albums.localizedUnknownPlaceholder)
        #expect(AlbumEntity(name: "Real", trackCount: 1).displayName == "Real")
    }
}

@Suite("ArtistEntity and CategoryEntity")
struct OtherEntityTests {
    @Test("artist entity ids ignore case and differ per name")
    func artistIds() {
        #expect(ArtistEntity(name: "Beatles", trackCount: 1).id == ArtistEntity(name: "beatles", trackCount: 5).id)
        #expect(ArtistEntity(name: "Beatles", trackCount: 1).id != ArtistEntity(name: "Stones", trackCount: 1).id)
    }

    @Test("artist entity from tracks")
    func artistFromTracks() {
        let entity = ArtistEntity(name: "Beatles", tracks: [makeTrack(), makeTrack()])
        #expect(entity.trackCount == 2)
        #expect(entity.artworkData == nil)
        #expect(entity.subtitle?.contains("2") == true)
    }

    @Test("category ids depend on type and name, not case")
    func categoryIds() {
        let rock = CategoryEntity(name: "Rock", trackCount: 1, filterType: .genres)
        #expect(rock.id == CategoryEntity(name: "ROCK", trackCount: 9, filterType: .genres).id)
        #expect(rock.id != CategoryEntity(name: "Rock", trackCount: 1, filterType: .years).id)
        #expect(rock.id != CategoryEntity(name: "Jazz", trackCount: 1, filterType: .genres).id)
    }

    @Test("category display name, subtitle and artwork identity")
    func categoryPresentation() {
        let unknown = CategoryEntity(name: "Unknown Genre", trackCount: 2, filterType: .genres)
        #expect(unknown.displayName == LibraryFilterType.genres.localizedUnknownPlaceholder)
        #expect(unknown.subtitle?.contains("2") == true)
        #expect(unknown.artworkData == nil)
        #expect(unknown.artworkIdentity == "\(unknown.id.uuidString)-generated")
    }

    @Test("artist initials", arguments: [
        ("Pink Floyd", "PF"),
        ("Madonna", "M"),
        ("the rolling stones", "TS"),
        ("a b c", "AC"),
        ("", "")
    ])
    func initials(name: String, expected: String) {
        #expect(name.artistInitials == expected)
    }
}

@Suite("PinnedItem")
struct PinnedItemTests {
    private let hitsA = AlbumEntity(name: "Greatest Hits", trackCount: 3, albumId: 1)
    private let hitsB = AlbumEntity(name: "Greatest Hits", trackCount: 3, albumId: 2)

    // MARK: - Construction

    @Test("a category pin")
    func categoryPin() {
        let pin = PinnedItem(categoryType: .genres)
        #expect(pin.itemType == .category)
        #expect(pin.filterType == .genres)
        #expect(pin.filterValue == nil)
        #expect(pin.displayName == "Genres")
    }

    @Test("a library pin keeps the album id")
    func libraryPin() {
        let pin = PinnedItem(filterType: .albums, filterValue: "Greatest Hits", displayName: "Greatest Hits", subtitle: "1994", albumId: 4)
        #expect(pin.itemType == .library)
        #expect(pin.albumId == 4)
        #expect(pin.subtitle == "1994")
        #expect(pin.entityId == nil)
    }

    @Test("an album entity pin carries both the entity id and the album id")
    func albumEntityPin() {
        let pin = PinnedItem(albumEntity: hitsA)
        #expect(pin.filterType == .albums)
        #expect(pin.filterValue == "Greatest Hits")
        #expect(pin.entityId == hitsA.id)
        #expect(pin.albumId == 1)
    }

    @Test("an artist entity pin")
    func artistEntityPin() {
        let artist = ArtistEntity(name: "Beatles", trackCount: 2)
        let pin = PinnedItem(artistEntity: artist, artistId: 12)
        #expect(pin.filterType == .artists)
        #expect(pin.artistId == 12)
        #expect(pin.albumId == nil)
        #expect(pin.entityId == artist.id)
    }

    @Test("folder pins are keyed by path")
    func folderPin() {
        let pin = PinnedItem(folderPath: "/Music/Jazz", name: "Jazz")
        #expect(pin.itemType == .folder)
        #expect(pin.filterValue == "/Music/Jazz")
        #expect(pin.displayName == "Jazz")
        #expect(pin.filterType == nil)
    }

    // MARK: - matches(entity:)

    @Test("REGRESSION: a pinned album matches only the album with the same id")
    func pinnedAlbumMatchesById() {
        let pin = PinnedItem(albumEntity: hitsA)
        #expect(pin.matches(entity: hitsA))
        #expect(pin.matches(entity: hitsB) == false)
    }

    @Test("an id-bearing pin built from a library item matches by id, not title")
    func libraryPinWithAlbumId() {
        let pin = PinnedItem(filterType: .albums, filterValue: "Greatest Hits", displayName: "Greatest Hits", albumId: 2)
        #expect(pin.matches(entity: hitsA) == false)
        #expect(pin.matches(entity: hitsB))
    }

    @Test("a legacy pin without an album id matches by title")
    func legacyPinMatchesByTitle() {
        let pin = PinnedItem(filterType: .albums, filterValue: "Greatest Hits", displayName: "Greatest Hits")
        #expect(pin.matches(entity: hitsA))
        #expect(pin.matches(entity: hitsB))
        #expect(pin.matches(entity: AlbumEntity(name: "Other", trackCount: 1, albumId: 3)) == false)
    }

    @Test("an album pin never matches a non-album entity")
    func albumPinWrongKind() {
        let pin = PinnedItem(filterType: .albums, filterValue: "Greatest Hits", displayName: "x")
        #expect(pin.matches(entity: ArtistEntity(name: "Greatest Hits", trackCount: 1)) == false)
        #expect(pin.matches(entity: CategoryEntity(name: "Greatest Hits", trackCount: 1, filterType: .genres)) == false)
    }

    @Test("artist pins match artist entities by name")
    func artistPin() {
        let pin = PinnedItem(filterType: .artists, filterValue: "Beatles", displayName: "Beatles")
        #expect(pin.matches(entity: ArtistEntity(name: "Beatles", trackCount: 1)))
        #expect(pin.matches(entity: ArtistEntity(name: "Stones", trackCount: 1)) == false)
        #expect(pin.matches(entity: AlbumEntity(name: "Beatles", trackCount: 1)) == false)
    }

    @Test("an entity id match wins even when the stored name differs in case")
    func entityIdWins() {
        let pin = PinnedItem(artistEntity: ArtistEntity(name: "Beatles", trackCount: 1))
        #expect(pin.matches(entity: ArtistEntity(name: "beatles", trackCount: 1)))
    }

    @Test("genre, decade and year pins match category entities of the same type and value", arguments: [
        LibraryFilterType.genres, LibraryFilterType.decades, LibraryFilterType.years
    ])
    func categoryPins(type: LibraryFilterType) {
        let pin = PinnedItem(filterType: type, filterValue: "X", displayName: "X")
        #expect(pin.matches(entity: CategoryEntity(name: "X", trackCount: 1, filterType: type)))
        #expect(pin.matches(entity: CategoryEntity(name: "Y", trackCount: 1, filterType: type)) == false)
        let otherType: LibraryFilterType = type == .genres ? .years : .genres
        #expect(pin.matches(entity: CategoryEntity(name: "X", trackCount: 1, filterType: otherType)) == false)
        #expect(pin.matches(entity: ArtistEntity(name: "X", trackCount: 1)) == false)
    }

    @Test("composer and album artist pins never match entities")
    func unsupportedFilterTypes() {
        for type in [LibraryFilterType.composers, .albumArtists] {
            let pin = PinnedItem(filterType: type, filterValue: "X", displayName: "X")
            #expect(pin.matches(entity: ArtistEntity(name: "X", trackCount: 1)) == false)
        }
    }

    @Test("folder and category pins never match entities")
    func nonLibraryPins() {
        #expect(PinnedItem(folderPath: "/x", name: "x").matches(entity: ArtistEntity(name: "/x", trackCount: 1)) == false)
        #expect(PinnedItem(categoryType: .genres).matches(entity: CategoryEntity(name: "Rock", trackCount: 1, filterType: .genres)) == false)
    }

    // MARK: - Equality

    @Test("equality includes the album id")
    func equalityIncludesAlbumId() {
        let first = PinnedItem(filterType: .albums, filterValue: "Greatest Hits", displayName: "Greatest Hits", albumId: 1)
        let same = PinnedItem(filterType: .albums, filterValue: "Greatest Hits", displayName: "Greatest Hits", albumId: 1)
        let other = PinnedItem(filterType: .albums, filterValue: "Greatest Hits", displayName: "Greatest Hits", albumId: 2)
        #expect(first == same)
        #expect(first != other)
    }
}

@Suite("MergeRequest")
struct MergeRequestTests {
    @Test("kinds map to filter types and know whether they are artist roles", arguments: [
        (MergeRequest.Kind.artist, LibraryFilterType.artists, true),
        (MergeRequest.Kind.albumArtist, LibraryFilterType.albumArtists, true),
        (MergeRequest.Kind.composer, LibraryFilterType.composers, true),
        (MergeRequest.Kind.album, LibraryFilterType.albums, false)
    ])
    func kinds(kind: MergeRequest.Kind, type: LibraryFilterType, isArtistRole: Bool) {
        #expect(kind.filterType == type)
        #expect(kind.isArtistRole == isArtistRole)
    }

    @Test("an album request from the sidebar keeps the album id")
    func albumRequestKeepsId() throws {
        let request = try #require(MergeRequest(filterType: .albums, name: "Greatest Hits", albumId: 8))
        #expect(request.kind == .album)
        #expect(request.albumId == 8)
        #expect(request.name == "Greatest Hits")
    }

    @Test("artist-role requests ignore an album id", arguments: [
        LibraryFilterType.artists, LibraryFilterType.albumArtists, LibraryFilterType.composers
    ])
    func artistRequestsDropAlbumId(type: LibraryFilterType) throws {
        let request = try #require(MergeRequest(filterType: type, name: "X", albumId: 8))
        #expect(request.albumId == nil)
        #expect(request.kind.filterType == type)
    }

    @Test("categories that cannot be merged produce no request", arguments: [
        LibraryFilterType.genres, LibraryFilterType.decades, LibraryFilterType.years
    ])
    func nonMergeable(type: LibraryFilterType) {
        #expect(MergeRequest(filterType: type, name: "X") == nil)
    }

    @Test("the memberwise initialiser defaults the album id to nil")
    func defaultAlbumId() {
        #expect(MergeRequest(kind: .album, name: "X").albumId == nil)
    }

    @Test("a request equals itself but not a freshly built twin")
    func identity() {
        let request = MergeRequest(kind: .album, name: "X", albumId: 1)
        let copy = request
        #expect(request == copy)
        #expect(request != MergeRequest(kind: .album, name: "X", albumId: 1))
    }
}
