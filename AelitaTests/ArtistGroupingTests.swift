import Foundation
import Testing
@testable import Aelita

private func track(
    _ title: String,
    album: String,
    year: String,
    number: Int? = nil,
    disc: Int? = nil
) -> Track {
    var track = Track(url: URL(fileURLWithPath: "/Music/\(album)/\(title).mp3"))
    track.title = title
    track.artist = "Artist"
    track.album = album
    track.year = year
    track.trackNumber = number
    track.discNumber = disc
    return track
}

/// "Beta" (2019) has two discs; "Alpha" (2021) has no track or disc numbers.
private let tracks = [
    track("Second", album: "Beta", year: "2019", number: 2, disc: 1),
    track("Third", album: "Beta", year: "2019", number: 3, disc: 2),
    track("First", album: "Beta", year: "2019", number: 1, disc: 1),
    track("Zulu", album: "Alpha", year: "2021"),
    track("Echo", album: "Alpha", year: "2021")
]

private func groups(
    by field: ArtistAlbumGroupSortField = .albumName,
    albumsAscending: Bool = true,
    discsAscending: Bool = true,
    usesDefaultOrdering: Bool = true
) -> [AlbumGroup] {
    ArtistTrackGrouper.groups(
        from: tracks,
        usesDefaultOrdering: usesDefaultOrdering,
        fallbackSortOrder: [KeyPathComparator(\Track.title)],
        albumSortField: field,
        albumsAscending: albumsAscending,
        discsAscending: discsAscending
    )
}

@Suite
struct ArtistTrackGrouperTests {

    @Test
    func albumsSortByNameOrYearInEitherDirection() {
        #expect(groups().map(\.name) == ["Alpha", "Beta"])
        #expect(groups(albumsAscending: false).map(\.name) == ["Beta", "Alpha"])
        #expect(groups(by: .year).map(\.name) == ["Beta", "Alpha"])
        #expect(groups(by: .year).map(\.year) == [2019, 2021])
    }

    @Test
    func tracksUseTrackNumbersAndFallBackWhenTheyAreMissing() {
        let result = groups()
        #expect(result[0].tracks.map(\.title) == ["Echo", "Zulu"])
        #expect(result[1].tracks.map(\.title) == ["First", "Second", "Third"])
    }

    @Test
    func customOrderingKeepsTheIncomingOrder() {
        let result = groups(usesDefaultOrdering: false)
        #expect(result[1].tracks.map(\.title) == ["Second", "Third", "First"])
    }

    @Test
    func onlyTheFirstDiscSectionCarriesTheAlbumHeader() {
        let sections = ArtistTrackGrouper.sections(from: groups())
        #expect(sections.map(\.discNumber) == [nil, 1, 2])
        #expect(sections.map(\.albumName) == ["Alpha", "Beta", nil])
        #expect(sections[1].albumTracks?.count == 3)
        #expect(groups(discsAscending: false)[1].discGroups.map(\.number) == [2, 1])
    }
}

@Suite
struct ArtistAlbumSortStateTests {

    private let placeholder = [KeyPathComparator(\Track.sortableArtistAlbumColumn, order: .reverse)]

    @Test
    func headerClicksCycleThroughFourStates() {
        var state = ArtistAlbumSortState.artistAscending
        var seen = [state]
        for _ in 0..<4 {
            state = state.next
            seen.append(state)
        }
        #expect(seen == [
            .artistAscending, .artistDescending, .albumAscending, .albumDescending, .artistAscending
        ])
    }

    @Test
    func everyStateSurvivesARoundTripThroughItsComparator() {
        for state in [ArtistAlbumSortState.artistAscending, .artistDescending, .albumAscending, .albumDescending] {
            #expect(ArtistAlbumSortState(sortOrder: [state.comparator]) == state)
        }
        #expect(ArtistAlbumSortState(sortOrder: []) == nil)
    }

    @Test
    func clickingTheCombinedColumnAdvancesTheRealSort() {
        let current = [ArtistAlbumSortState.artistAscending.comparator]
        #expect(ArtistAlbumSortState.sortOrder(fromTable: placeholder, current: current)
            == [ArtistAlbumSortState.artistDescending.comparator])
    }

    @Test
    func writingBackWhatIsShownIsNotAClick() {
        let current = [ArtistAlbumSortState.albumDescending.comparator]
        let shown = ArtistAlbumSortState.tableSortOrder(for: current)
        #expect(ArtistAlbumSortState.sortOrder(fromTable: shown, current: current) == current)
    }
}
