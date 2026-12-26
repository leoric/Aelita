//
// Dragging files from Finder into the main window.
//
// The play queue takes a drop at the pointed-at position. On the Home tab, the empty part of
// the sidebar opens the files like "Open With". Everything else is grayed out.
//

import Combine
import SwiftUI

/// Where things are on screen (global coordinates) and where the drag is.
final class FileDropState: ObservableObject {
    static let shared = FileDropState()

    enum Target: Equatable {
        case queue(index: Int)
        case open
    }

    /// Pointer position while acceptable files are dragged over the window.
    @Published var location: CGPoint?

    // Not published: only read while `location` changes.
    var windowOrigin: CGPoint = .zero
    var sidebarFrame: CGRect = .zero
    var sidebarItemsBottom: CGFloat = 0
    var queueFrame: CGRect?
    var queueRows: [UUID: CGRect] = [:]
    /// The Home / Library / Playlists buttons in the toolbar.
    weak var tabs: NSView?
    var tabCount = 3
    /// The Home button's center, from the content's leading edge.
    var homeX: CGFloat?

    /// The Home button in window coordinates: the first of the equally wide tabs.
    var homeButton: NSRect? {
        guard let tabs, tabs.window != nil else { return nil }
        let width = (tabs.bounds.width - 8) / CGFloat(tabCount)
        let button = NSRect(x: 4, y: 4, width: width - 1, height: tabs.bounds.height - 8)
        return tabs.convert(button, to: nil)
    }

    func locateHome(in content: NSView) {
        homeX = homeButton.map { content.convert(NSPoint(x: $0.midX, y: $0.midY), from: nil).x }
    }

    /// The empty area under the sidebar items. Keeps a usable height when many are pinned.
    var openZone: CGRect {
        let top = max(sidebarFrame.minY, min(sidebarItemsBottom, sidebarFrame.maxY - 160))
        return CGRect(
            x: sidebarFrame.minX, y: top,
            width: sidebarFrame.width, height: sidebarFrame.maxY - top
        ).insetBy(dx: 8, dy: 8)
    }

    func target(at point: CGPoint, isHome: Bool, queue: [Track]) -> Target? {
        if let queueFrame, queueFrame.contains(point) {
            return .queue(index: insertion(at: point, queue: queue).index)
        }
        return isHome && openZone.contains(point) ? .open : nil
    }

    /// The queue position a drop at `point` inserts before, and the height to mark it at.
    func insertion(at point: CGPoint, queue: [Track]) -> (index: Int, lineY: CGFloat?) {
        guard let queueFrame else { return (queue.count, nil) }
        var last: (index: Int, frame: CGRect)?
        for (index, track) in queue.enumerated() {
            guard let frame = queueRows[track.id], frame.intersects(queueFrame) else { continue }
            if point.y < frame.midY { return (index, frame.minY) }
            last = (index, frame)
        }
        guard let last else { return (queue.count, nil) }
        return (last.index + 1, last.frame.maxY)
    }

    /// The dragged files, if any of them is something the player can open.
    static func files(on pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        return urls.filter { url in
            let ext = url.pathExtension.lowercased()
            return AudioFormat.isSupported(ext)
                || PlaylistManager.playlistFileExtensions.contains(ext)
                || (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        }
    }
}

/// One AppKit drop target above the window's content, so that no view underneath can
/// take a file drag away from it. Clicks pass through.
struct FileDropCatcher: NSViewRepresentable {
    let isHome: Bool
    let playlistManager: PlaylistManager
    let showHome: () -> Void

    func makeNSView(context: Context) -> FileDropView {
        let view = FileDropView()
        view.registerForDraggedTypes([.fileURL])
        return view
    }

    func updateNSView(_ view: FileDropView, context: Context) {
        view.isHome = isHome
        view.playlistManager = playlistManager
        view.showHome = showHome
        // The window is not known yet on the first update.
        DispatchQueue.main.async { view.installTitleBarTarget() }
    }

    static func dismantleNSView(_ view: FileDropView, coordinator: ()) {
        view.titleBarTarget.removeFromSuperview()
    }
}

/// Lies over the title bar and toolbar: dims them, and switches to Home when files are held
/// over the tabs. It never accepts a drop, so the pointer shows no "+".
final class TitleBarDropView: NSView {
    var showHome: () -> Void = {}
    var isHome = true {
        didSet { needsDisplay = true }
    }
    weak var content: NSView?
    private var hasFiles = false
    private var subscription: AnyCancellable?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
        // Publishes before the value changes; drawing happens after.
        subscription = FileDropState.shared.$location.sink { [weak self] _ in
            self?.needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard FileDropState.shared.location != nil else { return }
        let shade = NSBezierPath(rect: bounds)
        if !isHome, let home = FileDropState.shared.homeButton {
            let button = convert(home, from: nil)
            shade.append(NSBezierPath(roundedRect: button, xRadius: button.height / 2, yRadius: button.height / 2))
            shade.windingRule = .evenOdd
        }
        NSColor.gray.withAlphaComponent(0.45).setFill()
        shade.fill()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func track(_ drag: NSDraggingInfo) -> NSDragOperation {
        guard hasFiles else { return [] }
        if let content { FileDropState.shared.locateHome(in: content) }
        // Outside every drop zone: everything dims, nothing is highlighted.
        FileDropState.shared.location = CGPoint(x: -1, y: -1)
        if let tabs = FileDropState.shared.tabs, tabs.window === window,
           tabs.convert(tabs.bounds, to: nil).contains(drag.draggingLocation) {
            showHome()
        }
        return []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        hasFiles = !FileDropState.files(on: sender.draggingPasteboard).isEmpty
        return track(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        track(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        FileDropState.shared.location = nil
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        FileDropState.shared.location = nil
    }
}

/// Marks where the tabs are, for `TitleBarDropView`.
struct FileDropTabsAnchor: NSViewRepresentable {
    let count: Int

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        FileDropState.shared.tabs = view
        FileDropState.shared.tabCount = count
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        FileDropState.shared.tabs = view
        FileDropState.shared.tabCount = count
    }
}

final class FileDropView: NSView {
    var isHome = false
    var playlistManager: PlaylistManager?
    var showHome: () -> Void = {}
    let titleBarTarget = TitleBarDropView(frame: .zero)
    private var files: [URL] = []
    private var state: FileDropState { .shared }

    // Top-left origin, like SwiftUI.
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The toolbar is outside the SwiftUI content, so its target goes in the window's frame view.
    func installTitleBarTarget() {
        titleBarTarget.showHome = showHome
        titleBarTarget.isHome = isHome
        titleBarTarget.content = self
        state.locateHome(in: self)
        guard let window, let frameView = window.contentView?.superview else { return }
        let height = window.frame.height - window.contentLayoutRect.maxY
        titleBarTarget.frame = NSRect(
            x: 0,
            y: frameView.isFlipped ? 0 : frameView.bounds.height - height,
            width: frameView.bounds.width,
            height: height
        )
        titleBarTarget.autoresizingMask = [.width, frameView.isFlipped ? .maxYMargin : .minYMargin]
        if frameView.subviews.last !== titleBarTarget {
            frameView.addSubview(titleBarTarget)
        }
    }

    private func location(of drag: NSDraggingInfo) -> CGPoint {
        let local = convert(drag.draggingLocation, from: nil)
        return CGPoint(x: state.windowOrigin.x + local.x, y: state.windowOrigin.y + local.y)
    }

    private func target(of drag: NSDraggingInfo) -> FileDropState.Target? {
        state.target(at: location(of: drag), isHome: isHome, queue: playlistManager?.currentQueue ?? [])
    }

    private func track(_ drag: NSDraggingInfo) -> NSDragOperation {
        guard !files.isEmpty else { return [] }
        state.location = location(of: drag)
        return target(of: drag) == nil ? [] : .copy
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        installTitleBarTarget()
        files = FileDropState.files(on: sender.draggingPasteboard)
        return track(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        track(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        state.location = nil
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        state.location = nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let target = target(of: sender)
        state.location = nil
        guard let target, let manager = playlistManager, !files.isEmpty else { return false }

        let dropped = files
        switch target {
        case .open:
            Task { await manager.openFiles(dropped) }
        case .queue(let index):
            // Remembered by entry, in case the queue moves on while the files are read.
            let queue = manager.currentQueue
            let following = queue.indices.contains(index) ? queue[index].id : nil
            Task { await manager.insertFiles(dropped, before: following) }
        }
        return true
    }
}

/// Grays out everything that does not take the drop and points at what does.
struct FileDropOverlay: View {
    let isHome: Bool
    @ObservedObject private var state = FileDropState.shared
    @EnvironmentObject var playlistManager: PlaylistManager

    var body: some View {
        GeometryReader { proxy in
            if let location = state.location {
                content(location: location, origin: proxy.frame(in: .global).origin, size: proxy.size)
            }
        }
        .allowsHitTesting(false)
    }

    private func content(location: CGPoint, origin: CGPoint, size: CGSize) -> some View {
        func local(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: -origin.x, dy: -origin.y) }

        let queue = state.queueFrame.map(local)
        let zone = isHome ? local(state.openZone) : nil
        var shade = Path(CGRect(origin: .zero, size: size))
        if let queue { shade.addRect(queue) }
        if let zone { shade.addRoundedRect(in: zone, cornerSize: CGSize(width: 10, height: 10)) }

        let pointer = CGPoint(x: location.x - origin.x, y: location.y - origin.y)

        return ZStack(alignment: .topLeading) {
            shade.fill(Color.gray.opacity(0.45), style: FillStyle(eoFill: true))

            if let zone {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.accentColor.opacity(zone.contains(pointer) ? 0.14 : 0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(Color.accentColor.opacity(0.8), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                    )
                    .overlay(
                        Text("Drop to play")
                            .font(.system(size: 14, weight: .medium, design: .rounded))
                            .foregroundColor(.accentColor)
                    )
                    .frame(width: zone.width, height: zone.height)
                    .offset(x: zone.minX, y: zone.minY)

                DropArrow()
                    .offset(x: zone.maxX + 14, y: zone.midY - DropArrow.size.height / 2)
            } else if !(queue?.contains(pointer) ?? false) {
                Text(queue == nil
                    ? "Drag onto Home to play these files"
                    : "Drop on the Play Queue to add, or drag onto Home to play")
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .frame(width: queue?.minX ?? size.width)
                    .position(x: (queue?.minX ?? size.width) / 2, y: size.height / 2 + 70)
            }

            // Up to the Home button: the way to the sidebar drop zone.
            if !isHome, let homeX = state.homeX {
                DropArrow()
                    .scaleEffect(0.75)
                    .rotationEffect(.degrees(90))
                    .position(x: homeX, y: 80)
            }

            if let queue {
                DropArrow()
                    .scaleEffect(x: -1)
                    .offset(x: queue.minX - DropArrow.size.width - 14, y: queue.midY - DropArrow.size.height / 2)
            }

            if let queue, queue.contains(pointer) {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 2)
                    .frame(width: queue.width - 4, height: queue.height - 4)
                    .offset(x: queue.minX + 2, y: queue.minY + 2)

                if let lineY = state.insertion(at: location, queue: playlistManager.currentQueue).lineY {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: queue.width - 16, height: 3)
                        .offset(x: queue.minX + 8, y: lineY - origin.y - 1.5)
                }
            }
        }
    }
}

/// A slim curve swooping into a drop zone (leftwards unless mirrored), fading in from its tail.
private struct DropArrow: View {
    static let size = CGSize(width: 190, height: 80)
    @State private var nudged = false

    var body: some View {
        Curve()
            .stroke(
                LinearGradient(
                    colors: [.accentColor, .accentColor.opacity(0)],
                    startPoint: .leading,
                    endPoint: .trailing
                ),
                style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)
            )
            .frame(width: Self.size.width, height: Self.size.height)
            .shadow(color: .accentColor.opacity(0.35), radius: 4)
            .offset(x: nudged ? 0 : 10)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) {
                    nudged = true
                }
            }
    }

    private struct Curve: Shape {
        func path(in rect: CGRect) -> Path {
            let tip = CGPoint(x: rect.minX, y: rect.midY)
            let control = CGPoint(x: rect.width * 0.4, y: rect.maxY)
            var path = Path()
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addQuadCurve(to: tip, control: control)

            // An open head, aligned with the curve's direction at the tip.
            let back = atan2(control.y - tip.y, control.x - tip.x)
            for side in [-0.5, 0.5] {
                path.move(to: tip)
                path.addLine(to: CGPoint(x: tip.x + 16 * cos(back + side), y: tip.y + 16 * sin(back + side)))
            }
            return path
        }
    }
}

extension View {
    /// Makes the view, the main window's content, accept files. Kept out of `ContentView.body`
    /// to spare the type checker.
    ///
    /// `excludedTrailing` leaves that strip to the views below: the Track Info panel takes
    /// image drops for cover art.
    func fileDropTarget(
        isHome: Bool,
        playlistManager: PlaylistManager,
        excludedTrailing: CGFloat,
        showHome: @escaping () -> Void
    ) -> some View {
        overlay {
            FileDropCatcher(isHome: isHome, playlistManager: playlistManager, showHome: showHome)
                .padding(.trailing, excludedTrailing)
                .allowsHitTesting(false)
        }
        .overlay { FileDropOverlay(isHome: isHome) }
        .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: {
            FileDropState.shared.windowOrigin = $0
        }
    }
}

extension EnvironmentValues {
    /// Set on the main window's queue and Home sidebar, whose positions the drop needs.
    @Entry var reportsFileDropFrames = false
}
