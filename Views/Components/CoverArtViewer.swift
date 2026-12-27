import AppKit

/// The picture shown when a cover in Track Info is clicked. The library keeps covers
/// downscaled, so the original is read back from the track's file or its folder.
enum FullSizeCoverLoader {
    /// The largest original of the `shown` cover, or the shown cover itself when no
    /// original is found. Nil when not even that can be decoded.
    static func load(shown: Data, trackURL: URL) async -> CGImage? {
        guard let stored = decode(shown) else { return nil }
        guard trackURL.isFileURL, let reference = signature(of: stored) else { return stored }

        var originals = await CrescendoMetadataReader.embeddedArtwork(from: trackURL)
        for file in AlbumArtFormat.coverFiles(in: trackURL.deletingLastPathComponent()) {
            if let data = await ArtworkImageLoader.readFile(
                from: file,
                maxBytes: Int64(AlbumArtFormat.maxArtworkSize)
            ) {
                originals.append(data)
            }
        }

        var best = stored
        for data in originals {
            guard let image = decode(data),
                  image.width * image.height > best.width * best.height,
                  isSamePicture(image, stored, reference: reference) else { continue }
            best = image
        }
        return best
    }

    private static func decode(_ data: Data) -> CGImage? {
        let limit = AlbumArtFormat.maxArtworkPixelDimension
        guard data.count <= AlbumArtFormat.maxArtworkSize,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width <= limit, height <= limit else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// The stored cover is a recompressed copy, so bytes can't be compared. A file may also
    /// hold a different picture (back cover, another track's art), which must not be shown.
    private static func isSamePicture(_ image: CGImage, _ stored: CGImage, reference: [UInt8]) -> Bool {
        let aspect = Double(image.width) / Double(image.height)
        let storedAspect = Double(stored.width) / Double(stored.height)
        guard abs(aspect - storedAspect) < 0.02 * storedAspect,
              let candidate = signature(of: image) else { return false }
        let difference = zip(candidate, reference).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return difference / reference.count < 8
    }

    /// The image reduced to 32×32 pixels.
    private static func signature(of image: CGImage) -> [UInt8]? {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: side,
                height: side,
                bitsPerComponent: 8,
                bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? pixels : nil
    }
}

/// A dimmed panel over the player window with the cover in the middle. The panel never
/// becomes key, so the player keeps focus and its playback shortcuts keep working.
@MainActor
final class CoverArtViewer: NSObject {
    static let shared = CoverArtViewer()

    private static let escapeKeyCode: UInt16 = 53

    private var panel: NSPanel?
    private var monitor: Any?

    func show(_ image: CGImage, over parent: NSWindow) {
        dismiss()
        guard parent.isVisible, let screen = parent.screen else { return }

        let panel = NSPanel(
            contentRect: screen.visibleFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.fullScreenAuxiliary]
        let view = CoverArtView(image: image, scale: screen.backingScaleFactor)
        view.onDismiss = { [weak self] in self?.dismiss() }
        panel.contentView = view

        parent.addChildWindow(panel, ordered: .above)
        panel.setFrame(screen.visibleFrame, display: true)
        self.panel = panel

        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self, let panel = self.panel else { return event }
            if event.type == .keyDown {
                guard event.keyCode == Self.escapeKeyCode else { return event }
            } else if event.window === panel {
                return event
            }
            self.dismiss()
            return nil
        }

        let center = NotificationCenter.default
        for name in [NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification] {
            center.addObserver(self, selector: #selector(dismiss), name: name, object: parent)
        }
        center.addObserver(
            self,
            selector: #selector(dismiss),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
    }

    @objc
    func dismiss() {
        NotificationCenter.default.removeObserver(self)
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        self.panel = nil
    }
}

private final class CoverArtView: NSView {
    private static let margin: CGFloat = 40

    private let image: CGImage
    private let scale: CGFloat
    var onDismiss: (() -> Void)?

    /// - Parameter scale: The screen's pixels per point.
    init(image: CGImage, scale: CGFloat) {
        self.image = image
        self.scale = scale
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(String(localized: "Cover art"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// One image pixel per screen pixel at most: shrunk to fit, never enlarged.
    private var imageRect: CGRect {
        let size = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        let fit = min(
            1,
            (bounds.width - Self.margin * 2) / size.width,
            (bounds.height - Self.margin * 2) / size.height
        )
        let width = size.width * fit
        let height = size.height * fit
        return backingAlignedRect(
            CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height),
            options: .alignAllEdgesNearest
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.75).setFill()
        bounds.fill()
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.interpolationQuality = .high
        context.draw(image, in: imageRect)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if !imageRect.contains(convert(event.locationInWindow, from: nil)) {
            onDismiss?()
        }
    }
}
