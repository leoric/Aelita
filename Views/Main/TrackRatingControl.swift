import SwiftUI

/// Five clickable stars in the Track Info panel's Details list. An unrated track shows five
/// outlines. Clicking a star sets that rating on every shown track; clicking the star that
/// matches their shared rating clears it. Hovering previews the result.
///
/// When the tracks have different ratings the stars show their average, rounded up, with
/// the top half of each star filled.
struct TrackRatingControl: View {
    /// 0 when unrated; the rounded-up average when `isMixed`.
    let rating: Int
    /// The shown tracks have different ratings.
    let isMixed: Bool
    let onSet: (Int?) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredStar: Int?

    /// Same palette as the track table's rating column.
    private var filledColor: Color {
        colorScheme == .light ? Color(red: 0.133, green: 0.773, blue: 0.166) : .yellow
    }

    var body: some View {
        TrackRatingStars(
            rating: rating,
            isMixed: isMixed,
            filledColor: filledColor,
            hoveredStar: $hoveredStar,
            onSet: onSet
        )
    }
}

/// The stars themselves. Everything they depend on is passed in, so tests can read them
/// without putting them on screen.
struct TrackRatingStars: View {
    let rating: Int
    let isMixed: Bool
    let filledColor: Color
    @Binding var hoveredStar: Int?
    let onSet: (Int?) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(1...5, id: \.self) { star in
                Button {
                    onSet(!isMixed && star == rating ? nil : star)
                } label: {
                    symbol(for: star)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside {
                        hoveredStar = star
                    } else if hoveredStar == star {
                        hoveredStar = nil
                    }
                }
                .help(!isMixed && star == rating
                      ? String(localized: "Clear rating")
                      : String(localized: "\(star) of 5 stars"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func symbol(for star: Int) -> some View {
        if let hovered = hoveredStar {
            plain(filled: star <= hovered)
        } else if isMixed && star <= rating {
            HalfFilledSymbol(outline: Icons.star, filled: Icons.starFill, color: filledColor, size: 14)
        } else {
            plain(filled: !isMixed && star <= rating)
        }
    }

    private func plain(filled: Bool) -> some View {
        Image(systemName: filled ? Icons.starFill : Icons.star)
            .font(.system(size: 14))
            .foregroundColor(filled ? filledColor : .secondary.opacity(0.5))
    }
}
