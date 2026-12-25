import SwiftUI
import Testing
import ViewInspector
@testable import Aelita

/// GUI tests that inspect the view tree and call button actions directly. No window is
/// opened and the pointer never moves.
@MainActor
@Suite
struct TrackControlViewTests {

    private func stars(
        rating: Int,
        isMixed: Bool,
        onSet: @escaping (Int?) -> Void = { _ in }
    ) -> TrackRatingStars {
        TrackRatingStars(
            rating: rating,
            isMixed: isMixed,
            filledColor: .yellow,
            hoveredStar: .constant(nil),
            onSet: onSet
        )
    }

    /// Clicks the star at `star` (1...5) and returns everything the control reported.
    private func click(star: Int, rating: Int, isMixed: Bool = false) throws -> [Int?] {
        var reported: [Int?] = []
        let control = stars(rating: rating, isMixed: isMixed) { reported.append($0) }
        let buttons = try control.inspect().findAll(ViewType.Button.self)
        try #require(buttons.count == 5)
        try buttons[star - 1].tap()
        return reported
    }

    @Test
    func clickingAnotherStarSetsThatRating() throws {
        #expect(try click(star: 4, rating: 2) == [4])
    }

    @Test
    func clickingTheCurrentStarClearsTheRating() throws {
        #expect(try click(star: 3, rating: 3) == [nil])
    }

    @Test
    func clickingTheAverageOfAMixedSelectionSetsItInsteadOfClearing() throws {
        #expect(try click(star: 3, rating: 3, isMixed: true) == [3])
    }

    @Test
    func mixedRatingShowsHalfFilledStarsUpToTheAverage() throws {
        let control = stars(rating: 3, isMixed: true)
        #expect(try control.inspect().findAll(HalfFilledSymbol.self).count == 3)
    }

    @Test
    func heartButtonReportsAToggle() throws {
        var toggles = 0
        let button = TrackLovedButton(state: .off) { toggles += 1 }
        try button.inspect().find(ViewType.Button.self).tap()
        #expect(toggles == 1)
    }
}
