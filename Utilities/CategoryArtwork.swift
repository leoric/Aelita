import AppKit
import CoreText

// Split out of `ImageUtils`, which is at SwiftLint's type-length limit.

private final class CategoryArtworkOperation: Operation, @unchecked Sendable {
    private let continuation: CheckedContinuation<Data?, Never>
    private let work: (@escaping () -> Bool) -> Data?

    init(
        continuation: CheckedContinuation<Data?, Never>,
        work: @escaping (@escaping () -> Bool) -> Data?
    ) {
        self.continuation = continuation
        self.work = work
        super.init()
    }

    override func main() {
        continuation.resume(returning: isCancelled ? nil : work { self.isCancelled })
    }
}

// MARK: - Procedural Artwork Style

/// Visual family for generated artwork: a hue band plus a background figure, one per type.
enum CategoryArtworkStyle: String {
    case genre
    case year
    case decade
    case folder
    /// Pre-1.7 look. Radio stations bake artwork at creation, so this must not change.
    case plain

    /// Narrow hue range per type, except genres, which take the whole wheel.
    private var hueBand: (start: CGFloat, span: CGFloat) {
        switch self {
        case .genre: return (0, 1)         // full wheel
        case .year: return (0.45, 0.17)    // teal → blue
        case .decade: return (0.03, 0.11)  // amber → peach
        case .folder: return (0.25, 0.13)  // sage → green
        case .plain: return (0, 1)
        }
    }

    /// Hue distance between a tile's two stops, capped so one tile never reads as a duotone.
    private var gradientSpread: CGFloat {
        min(hueBand.span * 0.45, 0.1)
    }

    /// Bucketed so two entities either share a hue or differ visibly, never collide invisibly.
    private var hueBucketCount: Int {
        max(6, Int((hueBand.span * 24).rounded()))
    }

    private static let goldenRatio: CGFloat = 0.618033988749895

    /// Only years and decades: short fixed-width values that won't truncate at tile size.
    var drawsLabel: Bool {
        self == .year || self == .decade
    }

    func palette(hue hueHash: Int, isDark: Bool) -> CategoryArtworkPalette {
        let band = hueBand

        if self == .plain {
            // Preserved verbatim: golden-ratio hue spacing across the full wheel.
            let goldenRatio = Self.goldenRatio
            let hue = CGFloat(hueHash % 997) / 997.0
            let secondHue = (hue + goldenRatio).truncatingRemainder(dividingBy: 1.0)
            let thirdHue = (hue + goldenRatio * 2).truncatingRemainder(dividingBy: 1.0)
            return CategoryArtworkPalette(
                start: NSColor(hue: hue, saturation: 0.55, brightness: 0.85, alpha: 1),
                end: NSColor(hue: secondHue, saturation: 0.5, brightness: 0.8, alpha: 1),
                accent: NSColor(hue: thirdHue, saturation: 0.5, brightness: 0.9, alpha: 1),
                accentAlpha: 0.2,
                label: .white
            )
        }

        // Golden-ratio stepping, so consecutive buckets land far apart on the band.
        let bucket = hueHash % hueBucketCount
        let position = (CGFloat(bucket) * Self.goldenRatio).truncatingRemainder(dividingBy: 1.0)
        let hue = (band.start + position * band.span).truncatingRemainder(dividingBy: 1.0)
        let secondHue = (hue + gradientSpread).truncatingRemainder(dividingBy: 1.0)

        // Tone varies within a bucket, so a hue collision still reads as a different shade.
        let tone = CGFloat(ImageUtils.mix(hueHash, 11) % 101) / 100.0 - 0.5

        func tint(_ hue: CGFloat, saturation: CGFloat, brightness: CGFloat) -> NSColor {
            NSColor(
                hue: hue,
                saturation: min(max(saturation + tone * 0.14, 0.15), 0.7),
                brightness: min(max(brightness - tone * 0.05, 0.22), 0.98),
                alpha: 1
            )
        }

        // Pastel in light mode, pulled down in dark so a wall of tiles doesn't glare.
        return CategoryArtworkPalette(
            start: tint(hue, saturation: isDark ? 0.42 : 0.34, brightness: isDark ? 0.42 : 0.94),
            end: tint(secondHue, saturation: isDark ? 0.5 : 0.46, brightness: isDark ? 0.30 : 0.86),
            accent: NSColor(hue: secondHue, saturation: isDark ? 0.35 : 0.30, brightness: isDark ? 0.62 : 1.0, alpha: 1),
            accentAlpha: isDark ? 0.14 : 0.32,
            // Stepped away from the backdrop's brightness, or the number is as faint as the lines.
            label: isDark
                ? NSColor(hue: secondHue, saturation: 0.22, brightness: 0.95, alpha: 0.42)
                : NSColor(hue: secondHue, saturation: 0.38, brightness: 0.58, alpha: 0.5)
        )
    }
}

struct CategoryArtworkPalette {
    let start: NSColor
    let end: NSColor
    let accent: NSColor
    let accentAlpha: CGFloat
    let label: NSColor
}

extension ImageUtils {
    private static let generationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
        queue.qualityOfService = .utility
        return queue
    }()

    private static let generatedArtworkCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        // The key carries the colour scheme, so both appearances would otherwise be retained.
        cache.countLimit = 1_000
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    /// Scheme is in the key: each style renders a light and a dark variant off the same seed.
    private static func artworkCacheKey(seed: String, style: CategoryArtworkStyle, isDark: Bool) -> NSString {
        "\(seed)-\(style.rawValue)-\(isDark ? "d" : "l")" as NSString
    }

    /// Cache lookup only, so it is safe in a view body; nil if nothing has rendered yet.
    static func generatedCategoryArtwork(seed: String, style: CategoryArtworkStyle, isDark: Bool) -> Data? {
        generatedArtworkCache.object(forKey: artworkCacheKey(seed: seed, style: style, isDark: isDark)) as Data?
    }

    /// The off-main hop every procedural entity takes to render its artwork.
    static func proceduralArtwork(
        seed: String,
        style: CategoryArtworkStyle,
        isDark: Bool,
        label: String? = nil
    ) async -> Data? {
        final class Holder: @unchecked Sendable {
            var operation: CategoryArtworkOperation?
        }
        let holder = Holder()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let operation = CategoryArtworkOperation(continuation: continuation) { isCancelled in
                    cachedCategoryArtwork(
                        seed: seed,
                        style: style,
                        isDark: isDark,
                        label: label,
                        isCancelled: isCancelled
                    )
                }
                holder.operation = operation
                generationQueue.addOperation(operation)
            }
        } onCancel: {
            holder.operation?.cancel()
        }
    }

    static func cachedCategoryArtwork(
        seed: String,
        style: CategoryArtworkStyle,
        isDark: Bool,
        label: String? = nil,
        isCancelled: () -> Bool = { false }
    ) -> Data? {
        let cacheKey = artworkCacheKey(seed: seed, style: style, isDark: isDark)
        if let cached = generatedArtworkCache.object(forKey: cacheKey) {
            return cached as Data
        }

        guard !isCancelled() else { return nil }
        let generated = generateCategoryArtwork(
            seed: seed,
            style: style,
            isDark: isDark,
            label: label,
            isCancelled: isCancelled
        )
        if let generated {
            generatedArtworkCache.setObject(generated as NSData, forKey: cacheKey, cost: generated.count)
        }
        return generated
    }

    // MARK: - Procedural Artwork

    /// Mix two integers into a new pseudo-random value (xorshift-style)
    fileprivate static func mix(_ a: Int, _ b: Int) -> Int {
        var x = a &+ b &* 2654435761
        x ^= (x >> 16)
        x &*= 0x45d9f3b
        x ^= (x >> 16)
        return x & Int.max
    }

    /// Deterministic: the same seed and style always produce the same image.
    static func generateCategoryArtwork(
        seed: String,
        style: CategoryArtworkStyle,
        isDark: Bool,
        label: String? = nil,
        isCancelled: () -> Bool = { false }
    ) -> Data? {
        guard !isCancelled() else { return nil }
        let size = 240
        let hash = seed.deterministicHash
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        let hColor = mix(hash, 1)
        let hLayout = mix(hash, 2)
        let hAngle = mix(hash, 3)

        let palette = style.palette(hue: hColor, isDark: isDark)

        let angle = CGFloat(hAngle % 628) / 100.0  // 0 to ~2π
        let endX = CGFloat(size) * (0.5 + 0.5 * cos(angle))
        let endY = CGFloat(size) * (0.5 + 0.5 * sin(angle))

        guard let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [palette.start.cgColor, palette.end.cgColor] as CFArray,
            locations: [0, 1]
        ) else { return nil }

        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: CGFloat(size) - endX, y: CGFloat(size) - endY),
            end: CGPoint(x: endX, y: endY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )

        guard !isCancelled() else { return nil }
        drawGeometry(in: ctx, size: size, style: style, palette: palette, layoutHash: hLayout)

        guard !isCancelled() else { return nil }
        if style.drawsLabel, let label, !label.isEmpty {
            drawCornerLabel(label, in: ctx, size: size, color: palette.label)
        }

        guard !isCancelled() else { return nil }
        guard let cgImage = ctx.makeImage() else { return nil }
        return encodeJPEG(cgImage, quality: 0.85)
    }

    /// Background figure under the label; each style draws a different one.
    private static func drawGeometry(
        in ctx: CGContext,
        size: Int,
        style: CategoryArtworkStyle,
        palette: CategoryArtworkPalette,
        layoutHash: Int
    ) {
        let side = CGFloat(size)

        switch style {
        case .plain, .genre:
            // Scattered organic shapes, the look Aelita has shipped since 1.6.
            for index in 0..<(3 + layoutHash % 3) {
                let shapeHash = mix(layoutHash, index &* 31)
                let x = CGFloat(shapeHash % (size + 80)) - 40
                let y = CGFloat(mix(shapeHash, 7) % (size + 80)) - 40
                let diameter = CGFloat(100 + mix(shapeHash, 13) % 120)
                ctx.setFillColor(
                    (index.isMultiple(of: 2) ? palette.accent : palette.start)
                        .withAlphaComponent(palette.accentAlpha + CGFloat(mix(shapeHash, 19) % 15) / 100)
                        .cgColor
                )

                switch mix(shapeHash, 37) % 3 {
                case 0:
                    ctx.fillEllipse(in: CGRect(x: x - diameter / 2, y: y - diameter / 2, width: diameter, height: diameter))
                case 1:
                    ctx.addPath(CGPath(
                        roundedRect: CGRect(x: x - diameter / 2, y: y - diameter / 2, width: diameter, height: diameter * 0.75),
                        cornerWidth: 16,
                        cornerHeight: 16,
                        transform: nil
                    ))
                    ctx.fillPath()
                default:
                    ctx.saveGState()
                    ctx.translateBy(x: x, y: y)
                    ctx.rotate(by: .pi / 4)
                    let radius = diameter * 0.4
                    ctx.fill(CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2))
                    ctx.restoreGState()
                }
            }

        case .year:
            // Vertical bars, reading as measured rather than organic.
            let barCount = 11
            let barWidth = side / CGFloat(barCount * 2 - 1)
            ctx.setFillColor(palette.accent.withAlphaComponent(palette.accentAlpha).cgColor)
            for index in 0..<barCount {
                let height = side * (0.25 + CGFloat(mix(layoutHash, index &* 17) % 60) / 100)
                ctx.fill(CGRect(x: CGFloat(index * 2) * barWidth, y: 0, width: barWidth, height: height))
            }

        case .decade:
            let corner = mix(layoutHash, 5) % 4
            let origin = CGPoint(
                x: corner == 1 || corner == 2 ? side : 0,
                y: corner >= 2 ? side : 0
            )
            ctx.setFillColor(palette.accent.withAlphaComponent(palette.accentAlpha).cgColor)
            let rayCount = 9
            for index in stride(from: 0, to: rayCount, by: 2) {
                let start = (.pi / 2) * CGFloat(index) / CGFloat(rayCount) + CGFloat(corner) * (.pi / 2)
                let end = (.pi / 2) * CGFloat(index + 1) / CGFloat(rayCount) + CGFloat(corner) * (.pi / 2)
                let reach = side * 1.6
                ctx.beginPath()
                ctx.move(to: origin)
                ctx.addLine(to: CGPoint(x: origin.x + cos(start) * reach, y: origin.y + sin(start) * reach))
                ctx.addLine(to: CGPoint(x: origin.x + cos(end) * reach, y: origin.y + sin(end) * reach))
                ctx.closePath()
                ctx.fillPath()
            }

        case .folder:
            // Stacked sheets, echoing the folder metaphor.
            ctx.setFillColor(palette.accent.withAlphaComponent(palette.accentAlpha).cgColor)
            for index in 0..<3 {
                let inset = side * (0.12 + CGFloat(index) * 0.09)
                let offset = side * 0.05 * CGFloat(index)
                ctx.addPath(CGPath(
                    roundedRect: CGRect(x: inset + offset, y: inset - offset, width: side - inset * 2, height: side - inset * 2),
                    cornerWidth: 18,
                    cornerHeight: 18,
                    transform: nil
                ))
                ctx.fillPath()
            }
        }
    }

    /// Core Text, not `NSString.draw`: no `NSGraphicsContext` here, so that would draw nothing.
    private static func drawCornerLabel(_ text: String, in ctx: CGContext, size: Int, color: NSColor) {
        let side = CGFloat(size)
        let inset = side * 0.045
        let available = side - inset * 2

        // Optical bounds, not typographic: ascent overshoots digits and unbalances the top margin.
        func line(at fontSize: CGFloat) -> (line: CTLine, ink: CGRect) {
            let attributed = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .bold),
                .foregroundColor: color
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            return (line, CTLineGetBoundsWithOptions(line, .useOpticalBounds))
        }

        var measured = line(at: side * 0.25)

        // Shrink to fit rather than truncate; below the floor it's unreadable, so drop it.
        if measured.ink.width > available {
            let fitted = side * 0.25 * (available / measured.ink.width)
            guard fitted >= side * 0.08 else { return }
            measured = line(at: fitted)
        }

        ctx.saveGState()
        ctx.textMatrix = .identity
        // `maxX`/`maxY`: the ink rect is relative to the text origin.
        ctx.textPosition = CGPoint(
            x: side - inset - measured.ink.maxX,
            y: side - inset - measured.ink.maxY
        )
        CTLineDraw(measured.line, ctx)
        ctx.restoreGState()
    }

    /// Baked in rather than overlaid by the view, so rows and the player bar get it too.
    static func generateStationArtwork(name: String) -> Data? {
        let size = 240
        guard let backgroundData = generateCategoryArtwork(seed: "station-\(name)", style: .plain, isDark: false),
              let backgroundSource = CGImageSourceCreateWithData(backgroundData as CFData, nil),
              let background = CGImageSourceCreateImageAtIndex(backgroundSource, 0, nil) else { return nil }

        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        let full = CGRect(x: 0, y: 0, width: size, height: size)
        ctx.draw(background, in: full)

        // Near-black rather than gray: the generated gradients sit at high brightness,
        // so a mid-gray glyph washes out against them.
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 128, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor(white: 0.11, alpha: 1)]))
        guard let symbol = NSImage(systemSymbolName: Icons.antennaRadiowaves, accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig),
            let symbolImage = symbol.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            // Without the glyph the gradient alone is still usable artwork.
            return backgroundData
        }

        let glyphHeight = CGFloat(size) * 0.52
        let glyphWidth = glyphHeight * CGFloat(symbolImage.width) / CGFloat(symbolImage.height)
        let glyphRect = CGRect(
            x: (CGFloat(size) - glyphWidth) / 2,
            y: (CGFloat(size) - glyphHeight) / 2,
            width: glyphWidth,
            height: glyphHeight
        )

        // No flip: `CGContext.draw` already lands the image upright in a bottom-left
        // origin context. Getting this wrong renders it upside down.
        ctx.saveGState()
        // A light halo, not a dark shadow: it separates a dark glyph from dark gradient.
        ctx.setShadow(offset: .zero, blur: 12, color: NSColor.white.withAlphaComponent(0.65).cgColor)
        ctx.draw(symbolImage, in: glyphRect)
        ctx.restoreGState()

        guard let cgImage = ctx.makeImage() else { return backgroundData }
        return encodeJPEG(cgImage, quality: 0.85)
    }
}

// MARK: - Explore Covers

/// Covers for the Explr playlist folders, drawn in code on a 600pt canvas with a top-left
/// origin. One look for both appearances.
extension ImageUtils {
    private static let exploreCoverCache = NSCache<NSString, NSData>()
    private static let exploreCoverSize = 600

    static func cachedExploreCover(for kind: ExploreFolderKind) -> Data? {
        exploreCoverCache.object(forKey: kind.rawValue as NSString) as Data?
    }

    /// Encoded as JPEG because the artwork pipeline passes image data around.
    static func exploreCover(for kind: ExploreFolderKind) -> Data? {
        if let cached = cachedExploreCover(for: kind) { return cached }

        let size = exploreCoverSize
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        ctx.translateBy(x: 0, y: CGFloat(size))
        ctx.scaleBy(x: 1, y: -1)

        switch kind {
        case .weeklyExploration: drawWeeklyExploration(in: ctx)
        case .weeklyJams: drawWeeklyJams(in: ctx)
        case .dailyJams: drawDailyJams(in: ctx)
        case .onRepeat: drawOnRepeat(in: ctx)
        case .freshReleases: drawFreshReleases(in: ctx)
        }

        guard let cgImage = ctx.makeImage(),
              let data = encodeJPEG(cgImage, quality: 0.9) else { return nil }
        exploreCoverCache.setObject(data as NSData, forKey: kind.rawValue as NSString)
        return data
    }

    // MARK: Covers

    private static func drawDailyJams(in ctx: CGContext) {
        drawBackdrop(in: ctx, from: 0x6e324b, to: 0x481a30)

        let center = CGPoint(x: 301, y: 364)
        for (radius, alpha) in [(CGFloat(141), CGFloat(1)), (179, 0.7), (218, 0.42)] {
            let arch = CGMutablePath()
            arch.move(to: CGPoint(x: center.x - radius, y: 362))
            arch.addArc(center: center, radius: radius, startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
            arch.addLine(to: CGPoint(x: center.x + radius, y: 362))
            stroke(arch, in: ctx, color: exploreColor(0xe8ab7c, alpha: alpha), width: 5.5)
        }

        let sun = CGMutablePath()
        sun.move(to: CGPoint(x: 199, y: 376))
        sun.addArc(center: center, radius: 102, startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
        sun.addLine(to: CGPoint(x: 403, y: 376))
        sun.closeSubpath()
        fill(sun, in: ctx, colors: [0xfac885, 0xf0a674], from: CGPoint(x: 0, y: 260), to: CGPoint(x: 0, y: 380))

        let horizon = CGMutablePath()
        horizon.move(to: CGPoint(x: 56, y: 378))
        horizon.addLine(to: CGPoint(x: 545, y: 378))
        stroke(horizon, in: ctx, color: exploreColor(0xf2b47c), width: 7)

        let font = NSFont.systemFont(ofSize: 100, weight: .heavy)
        let title = CGMutablePath()
        title.addPath(textPath("DAILY", font: font, in: CGRect(x: 149, y: 408, width: 304, height: 66)))
        title.addPath(textPath("JAMS", font: font, in: CGRect(x: 145, y: 488, width: 312, height: 66)))
        fill(title, in: ctx, colors: [0xfbc47f, 0xee5468], from: CGPoint(x: 0, y: 408), to: CGPoint(x: 0, y: 556))
    }

    private static func drawFreshReleases(in ctx: CGContext) {
        drawBackdrop(in: ctx, from: 0x684b2e, to: 0x24262c)

        let leftCenter = CGPoint(x: 204, y: 401)
        let rightCenter = CGPoint(x: 394, y: 401)

        func beam(_ center: CGPoint) -> CGPath {
            let path = CGMutablePath()
            path.move(to: center)
            path.addArc(center: center, radius: 188, startAngle: radians(225), endAngle: radians(315), clockwise: false)
            path.closeSubpath()
            return path
        }

        fill(beam(leftCenter), in: ctx, colors: [0xe2a33b, 0x9a7234],
             from: CGPoint(x: 70, y: 260), to: CGPoint(x: 260, y: 400), alpha: 0.9)
        fill(beam(rightCenter), in: ctx, colors: [0xefc56e, 0x8f6b37],
             from: CGPoint(x: 525, y: 260), to: CGPoint(x: 340, y: 400), alpha: 0.75)

        let sail = CGMutablePath()
        sail.move(to: CGPoint(x: 205, y: 362))
        sail.addLine(to: CGPoint(x: 205, y: 139))
        sail.addCurve(to: CGPoint(x: 410, y: 362), control1: CGPoint(x: 328, y: 139), control2: CGPoint(x: 410, y: 239))
        sail.closeSubpath()
        fill(sail, in: ctx, colors: [0xa8763c, 0xf0ad48],
             from: CGPoint(x: 205, y: 140), to: CGPoint(x: 400, y: 360), alpha: 0.7)

        let overlap = CGMutablePath()
        overlap.move(to: CGPoint(x: 299, y: 306))
        overlap.addLine(to: CGPoint(x: 337, y: 268))
        overlap.addArc(center: leftCenter, radius: 188, startAngle: radians(315), endAngle: radians(300.4), clockwise: true)
        overlap.addArc(center: rightCenter, radius: 188, startAngle: radians(239.6), endAngle: radians(225), clockwise: true)
        overlap.closeSubpath()
        ctx.addPath(overlap)
        ctx.setFillColor(exploreColor(0xf8ca63, alpha: 0.6))
        ctx.fillPath()

        let font = NSFont.systemFont(ofSize: 100, weight: .bold, width: .expanded)
        let title = CGMutablePath()
        title.addPath(textPath("FRESH", font: font, in: CGRect(x: 150, y: 428, width: 300, height: 55)))
        title.addPath(textPath("RELEASES", font: font, in: CGRect(x: 56, y: 498, width: 489, height: 55)))
        fill(title, in: ctx, colors: [0xfbe16a, 0xec8a2c], from: CGPoint(x: 0, y: 428), to: CGPoint(x: 0, y: 555))
    }

    private static func drawOnRepeat(in ctx: CGContext) {
        drawBackdrop(in: ctx, from: 0x3f2f4a, to: 0x261b2c)

        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

        let loop = CGMutablePath()
        loop.move(to: point(277, 257))
        loop.addCurve(to: point(181, 192), control1: point(248, 226), control2: point(222, 192))
        loop.addCurve(to: point(84, 282), control1: point(128, 192), control2: point(84, 232))
        loop.addCurve(to: point(181, 372), control1: point(84, 332), control2: point(128, 372))
        loop.addCurve(to: point(302, 281), control1: point(225, 372), control2: point(255, 338))
        loop.addCurve(to: point(424, 192), control1: point(349, 224), control2: point(378, 192))
        loop.addCurve(to: point(517, 282), control1: point(476, 192), control2: point(517, 232))
        loop.addCurve(to: point(424, 372), control1: point(517, 332), control2: point(476, 372))
        loop.addCurve(to: point(353, 339), control1: point(398, 372), control2: point(375, 362))
        loop.move(to: point(321, 307))
        loop.addLine(to: point(338, 324))
        fill(stroked(loop, width: 9), in: ctx, colors: [0xf8ceb0, 0xa97473], from: point(0, 190), to: point(0, 375))

        ctx.setFillColor(exploreColor(0xf6c6a0))
        ctx.fillEllipse(in: CGRect(x: 335, y: 319, width: 34, height: 34))

        // The "T" of "REPEAT" is the stem and the top swash.
        let stem = CGMutablePath()
        stem.move(to: point(431, 490))
        stem.addLine(to: point(431, 535))

        let swashes = CGMutablePath()
        swashes.move(to: point(397, 494))
        swashes.addCurve(to: point(457, 489), control1: point(416, 478), control2: point(439, 485))
        swashes.addCurve(to: point(494, 480), control1: point(475, 493), control2: point(486, 489))
        swashes.move(to: point(168, 533))
        swashes.addCurve(to: point(240, 560), control1: point(180, 560), control2: point(207, 574))

        let font = NSFont.systemFont(ofSize: 100, weight: .bold)
        // Filled one by one: in a single path, opposite windings could punch holes where they overlap.
        let pieces = [
            textPath("ON", font: font, in: CGRect(x: 234, y: 399, width: 129, height: 59)),
            textPath("REPEA", font: font, in: CGRect(x: 129, y: 482, width: 273, height: 58)),
            stroked(stem, width: 11),
            stroked(swashes, width: 10)
        ]
        for piece in pieces {
            fill(piece, in: ctx, colors: [0xf7b09b, 0xcf84b6, 0x8b47dc], locations: [0, 0.45, 1],
                 from: point(150, 400), to: point(320, 565))
        }
    }

    private static func drawWeeklyExploration(in ctx: CGContext) {
        drawBackdrop(in: ctx, from: 0x222446, to: 0x1a1c39)

        let center = CGPoint(x: 301, y: 224)
        let rings = CGMutablePath()
        let arcs: [(radius: CGFloat, start: CGFloat, end: CGFloat)] = [
            (153, -28, 122), (153, 148, 302), (118, 180, 270), (118, 0, 90)
        ]
        for arc in arcs {
            let start = radians(arc.start)
            rings.move(to: CGPoint(x: center.x + arc.radius * cos(start), y: center.y + arc.radius * sin(start)))
            rings.addArc(center: center, radius: arc.radius, startAngle: start, endAngle: radians(arc.end), clockwise: false)
        }

        let star = CGMutablePath()
        star.move(to: CGPoint(x: 301, y: 141))
        star.addQuadCurve(to: CGPoint(x: 383, y: 224), control: CGPoint(x: 312, y: 213))
        star.addQuadCurve(to: CGPoint(x: 301, y: 307), control: CGPoint(x: 312, y: 235))
        star.addQuadCurve(to: CGPoint(x: 219, y: 224), control: CGPoint(x: 290, y: 235))
        star.addQuadCurve(to: CGPoint(x: 301, y: 141), control: CGPoint(x: 290, y: 213))
        star.closeSubpath()
        rings.addPath(star)

        let gold: [UInt32] = [0xf8e08a, 0xc9a857]
        let goldStart = CGPoint(x: 0, y: 70)
        let goldEnd = CGPoint(x: 0, y: 380)
        fill(stroked(rings, width: 5.5), in: ctx, colors: gold, from: goldStart, to: goldEnd)

        let dots = CGMutablePath()
        dots.addEllipse(in: CGRect(x: 395, y: 102, width: 28, height: 28))
        dots.addEllipse(in: CGRect(x: 179, y: 318, width: 28, height: 28))
        fill(dots, in: ctx, colors: gold, from: goldStart, to: goldEnd)

        let font = NSFont.systemFont(ofSize: 100, weight: .bold)
        let title = CGMutablePath()
        title.addPath(textPath("WEEKLY", font: font, in: CGRect(x: 158, y: 431, width: 287, height: 47)))
        title.addPath(textPath("EXPLORATION", font: font, in: CGRect(x: 56, y: 502, width: 488, height: 47)))
        fill(title, in: ctx, colors: [0xf6e183, 0xe8975f], from: CGPoint(x: 0, y: 430), to: CGPoint(x: 0, y: 550))
    }

    private static func drawWeeklyJams(in ctx: CGContext) {
        drawBackdrop(in: ctx, from: 0x457060, to: 0x29473c)

        let waveColors: [UInt32] = [0xf4c29c, 0xdbab97, 0xbd9391, 0x9d7c89, 0x7e677f]
        for (index, color) in waveColors.enumerated() {
            let shift = CGFloat(index) * 37
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y + shift) }

            let wave = CGMutablePath()
            wave.move(to: point(-10, 185))
            wave.addCurve(to: point(170, 241), control1: point(50, 200), control2: point(100, 241))
            wave.addCurve(to: point(425, 138), control1: point(260, 241), control2: point(335, 138))
            wave.addCurve(to: point(610, 194), control1: point(500, 138), control2: point(545, 185))
            stroke(wave, in: ctx, color: exploreColor(color), width: 5)
        }

        let descriptor = NSFont.systemFont(ofSize: 100, weight: .semibold).fontDescriptor.withDesign(.serif)
        let font = descriptor.flatMap { NSFont(descriptor: $0, size: 100) }
            ?? NSFont.systemFont(ofSize: 100, weight: .semibold)
        let title = CGMutablePath()
        title.addPath(textPath("WEEKLY", font: font, in: CGRect(x: 92, y: 397, width: 414, height: 69)))
        title.addPath(textPath("JAMS", font: font, in: CGRect(x: 162, y: 483, width: 275, height: 70)))

        ctx.setLineJoin(.round)
        stroke(title, in: ctx, color: exploreColor(0x3d2440), width: 12)

        let inkColors: [UInt32] = [0xf8d684, 0xe9a76c, 0xc4685f]
        let inkStart = CGPoint(x: 0, y: 396)
        let inkEnd = CGPoint(x: 0, y: 552)
        fill(title, in: ctx, colors: inkColors, locations: [0, 0.45, 1], from: inkStart, to: inkEnd)
        // Thickens the letters by the same gradient.
        fill(stroked(title, width: 3), in: ctx, colors: inkColors, locations: [0, 0.45, 1], from: inkStart, to: inkEnd)
    }

    // MARK: Drawing Helpers

    private static func radians(_ degrees: CGFloat) -> CGFloat {
        degrees * .pi / 180
    }

    private static func exploreColor(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(
            red: CGFloat((hex >> 16) & 0xff) / 255,
            green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255,
            alpha: alpha
        )
    }

    private static func drawBackdrop(in ctx: CGContext, from start: UInt32, to end: UInt32) {
        let side = CGFloat(exploreCoverSize)
        let square = CGPath(rect: CGRect(x: 0, y: 0, width: side, height: side), transform: nil)
        fill(square, in: ctx, colors: [start, end], from: .zero, to: CGPoint(x: side, y: side))
    }

    private static func stroke(_ path: CGPath, in ctx: CGContext, color: CGColor, width: CGFloat) {
        ctx.addPath(path)
        ctx.setStrokeColor(color)
        ctx.setLineWidth(width)
        ctx.setLineCap(.round)
        ctx.strokePath()
    }

    /// The outline of a round-capped stroke, so a gradient can fill it. Each subpath is
    /// normalized, which keeps crossings solid under the winding rule.
    private static func stroked(_ path: CGPath, width: CGFloat) -> CGPath {
        path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
            .normalized(using: .winding)
    }

    private static func fill(
        _ path: CGPath,
        in ctx: CGContext,
        colors: [UInt32],
        locations: [CGFloat]? = nil,
        from start: CGPoint,
        to end: CGPoint,
        alpha: CGFloat = 1
    ) {
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors.map { exploreColor($0) } as CFArray,
            locations: locations
        ) else { return }

        ctx.saveGState()
        ctx.setAlpha(alpha)
        ctx.addPath(path)
        ctx.clip()
        ctx.drawLinearGradient(
            gradient,
            start: start,
            end: end,
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        ctx.restoreGState()
    }

    /// Glyph outlines of `text`, stretched so their ink exactly fills `rect`.
    private static func textPath(_ text: String, font: NSFont, in rect: CGRect) -> CGPath {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        let outlines = CGMutablePath()

        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)

            // The run's font, which differs from `font` if Core Text had to substitute.
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let runFont = attributes[kCTFontAttributeName as String] as? NSFont ?? font

            for (glyph, position) in zip(glyphs, positions) {
                guard let outline = CTFontCreatePathForGlyph(runFont as CTFont, glyph, nil) else { continue }
                outlines.addPath(outline, transform: CGAffineTransform(translationX: position.x, y: position.y))
            }
        }

        let ink = outlines.boundingBoxOfPath
        guard !ink.isNull, ink.width > 0, ink.height > 0 else { return outlines }

        // Glyphs are y-up and the canvas is y-down, hence the negative vertical scale.
        let scaleX = rect.width / ink.width
        let scaleY = rect.height / ink.height
        var transform = CGAffineTransform(
            a: scaleX,
            b: 0,
            c: 0,
            d: -scaleY,
            tx: rect.minX - ink.minX * scaleX,
            ty: rect.maxY + ink.minY * scaleY
        )
        return outlines.copy(using: &transform) ?? outlines
    }
}
