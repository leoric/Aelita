import Foundation
import Testing
@testable import Aelita

struct TrackSortHistoryTests {
    private func comparator(_ field: TrackSortField, ascending: Bool = true) -> KeyPathComparator<Track> {
        field.getComparator(ascending: ascending)
    }

    @Test
    func keepsThreeLevelsNewestFirst() {
        var order = [comparator(.title)]
        for field in [TrackSortField.year, .album, .artist] {
            order = TrackSortHistory.adding(comparator(field), after: order)
        }
        #expect(order == [comparator(.artist), comparator(.album), comparator(.year)])
    }

    @Test
    func changingDirectionKeepsOtherLevels() {
        let order = TrackSortHistory.adding(
            comparator(.artist, ascending: false),
            after: [comparator(.artist), comparator(.year)]
        )
        #expect(order == [comparator(.artist, ascending: false), comparator(.year)])
    }

    @Test
    func tieBreakersSurviveStorage() {
        let levels = [comparator(.album, ascending: false), comparator(.year)]
        #expect(TrackSortPreferences.decode(TrackSortPreferences.encode(levels[...])) == levels)
    }
}
