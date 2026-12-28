import AppKit
import SwiftUI

/// Where a missing-artwork placeholder is drawn. Each place has its own setting under
/// Settings > Appearance.
enum MissingArtworkContext {
    /// The now-playing surfaces: player bar, Mini Player and Immersive mode.
    case player
    /// Everything else: playlists, albums, track lists, the track info panel, etc.
    case elsewhere

    var storageKey: String {
        switch self {
        case .player: return "useAppIconForMissingPlayerArtwork"
        case .elsewhere: return "useAppIconForMissingArtwork"
        }
    }

    var defaultValue: Bool {
        switch self {
        case .player: return true
        case .elsewhere: return false
        }
    }
}

enum AppIconArtwork {
    /// The running app's icon, drawn from its largest representation (the 1024 px
    /// `icon_512x512@2x` of the active app icon set). Left to itself AppKit may pick the 512 px
    /// `icon_512x512` for a large frame, which is soft on a 2x display.
    static let image: NSImage = {
        guard let icon = NSApplication.shared.applicationIconImage else { return NSImage() }
        guard let largest = icon.representations.max(by: { $0.pixelsWide < $1.pixelsWide }),
              largest.pixelsWide > 0 else { return icon }

        let size = largest.size == .zero ? NSSize(width: largest.pixelsWide / 2, height: largest.pixelsHigh / 2) : largest.size
        let image = NSImage(size: size)
        image.addRepresentation(largest)
        return image
    }()

    /// `icon_512x512@2x.png` itself, 1024 px, as the bundled `AppIconArtwork.heic`. The asset
    /// catalog's copy of that file (a link to this one) is turned into an icon by the compiler,
    /// not kept as a resource. Unlike `image`, this is not re-rendered by the system, so large
    /// frames show the real artwork.
    static let largeImage: NSImage = {
        guard let url = Bundle.main.url(forResource: "AppIconArtwork", withExtension: "heic"),
              let artwork = NSImage(contentsOf: url) else { return AppIconArtwork.image }
        return artwork
    }()

    /// How much of `largeImage` its artwork covers: about 667 of its 1024 px, the rest being
    /// transparent margin and shadow.
    static let largeArtworkFraction: CGFloat = 667.0 / 1024.0

    /// Albums and playlists have a cover to miss. Artists show initials, and categories and
    /// folders show the glyph of what they are, so those keep their own placeholders.
    static func applies(to entity: any Entity) -> Bool {
        entity is AlbumEntity || entity is PlaylistEntity
    }
}

/// The app icon, scaled to fit whatever frame the caller gives it.
struct AppIconImage: View {
    /// Fit the icon's artwork to the frame instead of its whole canvas, so it appears as large
    /// as a cover of the same size. The transparent margin then spills past the frame.
    var fillsFrame = false

    var body: some View {
        Image(nsImage: fillsFrame ? AppIconArtwork.largeImage : AppIconArtwork.image)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .scaleEffect(fillsFrame ? 1 / AppIconArtwork.largeArtworkFraction : 1)
    }
}

/// Stands in for artwork that is missing: the app icon when the setting for `context` is
/// on, otherwise the caller's usual placeholder. The caller sizes it with `.frame`.
struct MissingArtworkPlaceholder<Fallback: View>: View {
    @AppStorage private var useAppIcon: Bool
    private let isEligible: Bool
    private let iconFillsFrame: Bool
    private let fallback: Fallback

    /// - Parameter isEligible: false for placeholders that say what something is rather
    ///   than stand in for a missing cover; they always show `fallback`.
    /// - Parameter iconFillsFrame: see `AppIconImage.fillsFrame`.
    init(_ context: MissingArtworkContext,
         isEligible: Bool = true,
         iconFillsFrame: Bool = false,
         @ViewBuilder fallback: () -> Fallback) {
        _useAppIcon = AppStorage(wrappedValue: context.defaultValue, context.storageKey)
        self.isEligible = isEligible
        self.iconFillsFrame = iconFillsFrame
        self.fallback = fallback()
    }

    var body: some View {
        if useAppIcon && isEligible {
            AppIconImage(fillsFrame: iconFillsFrame)
        } else {
            fallback
        }
    }
}
