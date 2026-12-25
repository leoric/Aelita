import SwiftUI

/// What the shown tracks have in common: all on, all off, or a mix.
enum SelectionState: Equatable {
    case off, on, mixed
}

/// A symbol drawn as an outline with only its top half filled: the "mixed" state of a heart
/// or star that is on for some of the selected tracks and off for others.
struct HalfFilledSymbol: View {
    let outline: String
    let filled: String
    let color: Color
    let size: CGFloat

    var body: some View {
        ZStack {
            Image(systemName: outline)
                .foregroundColor(color)
            Image(systemName: filled)
                .foregroundColor(color)
                // Two equal halves; only the upper one lets the filled glyph through.
                .mask(VStack(spacing: 0) {
                    Rectangle()
                    Color.clear
                })
        }
        .font(.system(size: size))
    }
}

/// The heart in the Track Info panel's Details list for one or several tracks: filled when
/// they are all loved, an outline when none is, and half filled when they differ. Clicking
/// it loves them all, or, when they all are loved already, unloves them all.
struct TrackLovedButton: View {
    let state: SelectionState
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            symbol
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(state == .on ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites"))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var symbol: some View {
        switch state {
        case .on:
            Image(systemName: Icons.heartFill)
                .font(.system(size: 14))
                .foregroundColor(.loved)
        case .off:
            Image(systemName: Icons.heart)
                .font(.system(size: 14))
                .foregroundColor(.secondary)
        case .mixed:
            HalfFilledSymbol(outline: Icons.heart, filled: Icons.heartFill, color: .loved, size: 14)
        }
    }
}
