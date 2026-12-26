import SwiftUI

extension Track {
    /// Opened from Finder and not in the library. (The launch-time placeholder also has no
    /// database ID, but is not a file.)
    var isExternal: Bool {
        trackId == nil && url.path != "/restored"
    }
}

/// The backdrop of the player bar and Track Info for a file that is not in the library:
/// soft diagonal bands in the artwork's color, fading across the panel.
struct ExternalStripes: View {
    let tint: Color

    var body: some View {
        Canvas { context, size in
            let band: CGFloat = 18
            var bands = Path()
            for x in stride(from: -size.height, to: size.width, by: band * 2) {
                bands.move(to: CGPoint(x: x, y: size.height))
                bands.addLine(to: CGPoint(x: x + size.height, y: 0))
                bands.addLine(to: CGPoint(x: x + size.height + band, y: 0))
                bands.addLine(to: CGPoint(x: x + band, y: size.height))
                bands.closeSubpath()
            }
            context.fill(bands, with: .linearGradient(
                Gradient(colors: [tint.opacity(0.2), tint.opacity(0.05)]),
                startPoint: .zero,
                endPoint: CGPoint(x: size.width, y: size.height)
            ))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct NotInLibraryBadge: View {
    var body: some View {
        Text("Not in Library")
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(.regularMaterial, in: Capsule())
            .fixedSize()
            .help("This file is not in your library, so favorites, playlists, play counts and tag editing are unavailable.")
    }
}
