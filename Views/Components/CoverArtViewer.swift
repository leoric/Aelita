import AppKit
import UniformTypeIdentifiers

/// The picture shown when a cover in Track Info or immersive mode is clicked. The library keeps covers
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

/// Adds cover art to tracks that have none, from the cover file in their folder.
@MainActor
enum CoverArtSetter {
    /// The cover file chosen for one folder, with the tracks it is for.
    struct Target {
        let file: URL
        let tracks: [FullTrack]
    }

    /// The tracks are grouped by folder: tracks that share a folder get one cover, read once,
    /// and each further folder is handled on its own. A folder uses the one cover file it
    /// holds, or asks when it holds none or several.
    static func chooseTargets(for tracks: [FullTrack]) -> [Target] {
        var folders: [URL] = []
        var tracksByFolder: [URL: [FullTrack]] = [:]
        for track in tracks where track.url.isFileURL && track.trackId != nil {
            let folder = track.url.deletingLastPathComponent()
            if tracksByFolder[folder] == nil { folders.append(folder) }
            tracksByFolder[folder, default: []].append(track)
        }

        var targets: [Target] = []
        for folder in folders {
            guard let group = tracksByFolder[folder], let file = coverFile(in: folder) else { continue }
            targets.append(Target(file: file, tracks: group))
        }
        return targets
    }

    /// Saves the chosen covers, shows them in the player and reports failures. Returns the
    /// saved cover of each track in a folder that was read, or nothing if nothing was saved.
    static func save(_ targets: [Target], libraryManager: LibraryManager) async -> [Int64: Data] {
        var coveredAlbums = Set<Int64>()
        var covers: [Int64: Data] = [:]
        var anySaved = false
        var anyUnreadable = false
        var anyUnsaved = false

        for target in targets {
            guard let stored = await loadCoverData(from: target.file) else {
                anyUnreadable = true
                continue
            }

            // One write per album; a track without an album gets its own. An album that spans
            // several folders keeps the cover of the first one.
            var writes: [(trackId: Int64, albumId: Int64?)] = []
            for covered in target.tracks {
                guard let trackId = covered.trackId else { continue }
                covers[trackId] = stored
                if let albumId = covered.albumId, !coveredAlbums.insert(albumId).inserted { continue }
                writes.append((trackId, covered.albumId))
            }

            for write in writes {
                do {
                    try await libraryManager.databaseManager.setTrackCover(
                        trackId: write.trackId,
                        albumId: write.albumId,
                        data: stored
                    )
                    anySaved = true
                    AppCoordinator.shared?.playbackManager.installCover(
                        stored,
                        trackId: write.trackId,
                        albumId: write.albumId
                    )
                } catch {
                    Logger.error("Failed to set cover for track \(write.trackId): \(error)")
                    anyUnsaved = true
                }
            }
        }

        if anyUnreadable {
            NotificationManager.shared.addMessage(.error, String(localized: "Couldn't read that image"))
        }
        if anyUnsaved {
            NotificationManager.shared.addMessage(.error, String(localized: "Couldn't save cover art"))
        }
        guard anySaved else { return [:] }

        // The write covers whole albums, including tracks that weren't selected.
        do {
            let added = try libraryManager.databaseManager.artworkReferences(
                trackIds: Set(covers.keys), albumIds: coveredAlbums
            )
            TrackArtworkCache.shared.addCovers(added)
            NotificationCenter.default.post(name: .trackCoversAdded, object: Set(added.keys))
        } catch {
            Logger.error("Failed to look up the new covers: \(error)")
        }

        NotificationCenter.default.post(name: .libraryDataDidChange, object: nil)
        return covers
    }

    /// The folder's one cover file, or the file picked when there is none or several;
    /// nil when the picker is cancelled, which skips just that folder.
    private static func coverFile(in folder: URL) -> URL? {
        let candidates = AlbumArtFormat.coverFiles(in: folder)
        if candidates.count == 1 { return candidates[0] }

        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        panel.directoryURL = folder
        panel.message = folder.lastPathComponent
        panel.prompt = String(localized: "Choose")
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    /// The file's bytes, recompressed the way scanned folder covers are; nil if unreadable.
    private static func loadCoverData(from file: URL) async -> Data? {
        guard let data = await ArtworkImageLoader.readFile(
            from: file,
            maxBytes: Int64(AlbumArtFormat.maxArtworkSize)
        ) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            ImageUtils.compressImage(from: data, source: file.path)
        }.value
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
