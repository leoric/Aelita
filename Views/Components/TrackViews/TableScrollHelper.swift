import AppKit
import SwiftUI

/// Scrolls the selected row of the SwiftUI `Table` it is placed behind into view.
///
/// SwiftUI's `Table` has no scroll-to API, but on macOS it is an `NSTableView`, and SwiftUI
/// applies the selection to it. So rather than mapping a track to a row index (which section
/// headers would throw off), this finds that table and scrolls to whatever row it has selected.
/// Bump `trigger` after changing the selection. If the table can't be found, nothing happens.
struct TableScrollHelper: NSViewRepresentable {
    let trigger: Int
    var isAnimated = true

    func makeNSView(context: Context) -> NSView {
        PassthroughView()
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard context.coordinator.lastTrigger != trigger else { return }
        context.coordinator.lastTrigger = trigger
        // SwiftUI pushes the new selection into the table a moment later.
        Self.scrollSelectedRowIntoView(from: view, animated: isAnimated, attemptsLeft: 5)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(lastTrigger: trigger)
    }

    final class Coordinator {
        var lastTrigger: Int

        init(lastTrigger: Int) {
            self.lastTrigger = lastTrigger
        }
    }

    private final class PassthroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    // MARK: - Scrolling

    private static func scrollSelectedRowIntoView(
        from helper: NSView,
        animated: Bool,
        attemptsLeft: Int
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak helper] in
            guard let helper, let table = tableBehind(helper) else { return }

            let row = table.selectedRow
            guard row >= 0 else {
                if attemptsLeft > 0 {
                    scrollSelectedRowIntoView(from: helper, animated: animated, attemptsLeft: attemptsLeft - 1)
                }
                return
            }
            center(row: row, in: table, animated: animated)
        }
    }

    /// The table whose scroll view overlaps the helper the most (the helper is the table's
    /// background, so they occupy the same area).
    fileprivate static func tableBehind(_ helper: NSView) -> NSTableView? {
        guard let root = helper.window?.contentView else { return nil }
        let helperRect = helper.convert(helper.bounds, to: nil)

        var best: (table: NSTableView, area: CGFloat)?
        for table in tableViews(in: root) {
            let container = table.enclosingScrollView ?? table
            let overlap = container.convert(container.bounds, to: nil).intersection(helperRect)
            guard !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            if area > (best?.area ?? 0) {
                best = (table, area)
            }
        }
        return best?.table
    }

    fileprivate static func tableViews(in view: NSView) -> [NSTableView] {
        var found: [NSTableView] = []
        if let table = view as? NSTableView { found.append(table) }
        for subview in view.subviews {
            found.append(contentsOf: tableViews(in: subview))
        }
        return found
    }

    /// Centers the row unless it is already fully on screen.
    private static func center(row: Int, in table: NSTableView, animated: Bool) {
        guard let scrollView = table.enclosingScrollView else {
            table.scrollRowToVisible(row)
            return
        }

        let rowRect = table.rect(ofRow: row)
        if table.visibleRect.contains(rowRect) { return }

        let clip = scrollView.contentView
        let insets = clip.contentInsets
        let visibleHeight = clip.bounds.height - insets.top - insets.bottom
        let minY = -insets.top
        let maxY = max(minY, table.bounds.height - clip.bounds.height + insets.bottom)
        let targetY = min(max(rowRect.midY - visibleHeight / 2 - insets.top, minY), maxY)

        let target = NSPoint(x: clip.bounds.origin.x, y: targetY)
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                clip.animator().setBoundsOrigin(target)
            }
        } else {
            clip.setBoundsOrigin(target)
        }
        scrollView.reflectScrolledClipView(clip)
    }
}

/// Gives the `Table` it is placed behind one fixed row height.
///
/// SwiftUI's tables measure rows automatically, so AppKit keeps estimated heights and has to
/// rework them for every row it moves in a re-sort. All rows of an ungrouped track list are
/// the same height, so the height of one is measured and then used for all of them.
struct FixedRowHeightHelper: NSViewRepresentable {
    let isEnabled: Bool
    /// The height the rows are laid out for; a change means measuring again.
    let layoutHeight: CGFloat

    func makeNSView(context: Context) -> NSView {
        PassthroughView()
    }

    func updateNSView(_ view: NSView, context: Context) {
        let isEnabled = isEnabled
        let coordinator = context.coordinator
        let needsMeasuring = coordinator.layoutHeight != layoutHeight
        coordinator.layoutHeight = layoutHeight

        if needsMeasuring { coordinator.rowHeight = nil }
        Self.apply(to: view, coordinator: coordinator, isEnabled: isEnabled, restoreFirst: needsMeasuring)
    }

    private static func apply(
        to view: NSView,
        coordinator: Coordinator,
        isEnabled: Bool,
        restoreFirst: Bool
    ) {
        // The table is created and updated after the SwiftUI update that gets us here.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak view] in
            guard let view, let table = TableScrollHelper.tableBehind(view) else { return }

            if !isEnabled || restoreFirst {
                if !table.usesAutomaticRowHeights {
                    table.usesAutomaticRowHeights = true
                    table.reloadData()
                }
                // Come back to measure once the rows have been laid out again.
                if isEnabled {
                    apply(to: view, coordinator: coordinator, isEnabled: true, restoreFirst: false)
                }
                return
            }

            if coordinator.rowHeight == nil, table.numberOfRows > 0 {
                coordinator.rowHeight = table.rect(ofRow: 0).height - table.intercellSpacing.height
            }
            guard let rowHeight = coordinator.rowHeight, table.usesAutomaticRowHeights else { return }
            table.usesAutomaticRowHeights = false
            table.rowHeight = rowHeight
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var layoutHeight: CGFloat?
        var rowHeight: CGFloat?
    }

    private final class PassthroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Where each playlist's table was left, for as long as the app runs. Switching tabs or
/// playlists destroys the table, and with it its scroll position and selection.
@MainActor
enum TablePositionMemory {
    struct ScrollPosition {
        /// The topmost visible row, and how far into it the view starts. Unlike a distance
        /// from the top of the list, this holds while row heights are still being settled.
        let row: Int
        let offset: CGFloat
    }

    static var scrollPositions: [UUID: ScrollPosition] = [:]
    /// Database ids of the selected tracks.
    static var selections: [UUID: Set<Int64>] = [:]

    static func forgetAll() {
        scrollPositions = [:]
        selections = [:]
    }
}

/// Records the scroll position of the playlist `Table` it is placed behind, and restores it
/// when the table is created again.
///
/// When `advanceCount` goes up, a table on screen has its position recorded anew, and a
/// hidden one (Home's tables stay alive) goes back to its head.
struct TableScrollPositionKeeper: NSViewRepresentable {
    let playlistID: UUID?
    let rowCount: Int
    let shouldRestore: @MainActor () -> Bool
    let isOnScreen: Bool
    let advanceCount: Int

    func makeNSView(context: Context) -> NSView {
        PassthroughView()
    }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.rowCount = rowCount
        coordinator.isOnScreen = isOnScreen
        if coordinator.advanceCount != advanceCount {
            coordinator.advanceCount = advanceCount
            coordinator.playbackAdvanced()
        }
        guard rowCount > 0, !coordinator.hasStarted else { return }
        coordinator.hasStarted = true
        coordinator.start(from: view, shouldRestore: shouldRestore, attemptsLeft: 40)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(playlistID: playlistID)
    }

    @MainActor
    final class Coordinator: NSObject {
        let playlistID: UUID?
        var rowCount = 0
        var isOnScreen = true
        var advanceCount = 0
        var hasStarted = false
        private var userHasScrolled = false
        private weak var table: NSTableView?

        init(playlistID: UUID?) {
            self.playlistID = playlistID
        }

        /// Waits for the table to have its rows, scrolls it, then starts recording.
        func start(from helper: NSView, shouldRestore: @escaping @MainActor () -> Bool, attemptsLeft: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak helper] in
                guard let self, let helper else { return }
                // Album headers are rows too, in the grouped lists that aren't playlists.
                guard let table = Self.table(
                    behind: helper,
                    rowCount: self.rowCount,
                    allowsMore: self.playlistID == nil
                ) else {
                    if attemptsLeft > 0 {
                        self.start(from: helper, shouldRestore: shouldRestore, attemptsLeft: attemptsLeft - 1)
                    }
                    return
                }

                guard let playlistID = self.playlistID,
                      let position = TablePositionMemory.scrollPositions[playlistID],
                      shouldRestore()
                else {
                    self.record(table)
                    return
                }

                Logger.info("Playlist table: restoring row \(position.row) of \(table.numberOfRows)")
                self.watchForUserScroll(table)
                self.restore(position, in: table, passesLeft: 6)
            }
        }

        /// The table may still be laying out, and `FixedRowHeightHelper` changes the row
        /// heights after that, so the position is set several times over about a second,
        /// unless the user starts scrolling.
        private func restore(
            _ position: TablePositionMemory.ScrollPosition,
            in table: NSTableView,
            passesLeft: Int
        ) {
            guard !userHasScrolled, passesLeft > 0 else {
                record(table)
                return
            }
            Self.scroll(table, to: position)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak table] in
                guard let self, let table else { return }
                self.restore(position, in: table, passesLeft: passesLeft - 1)
            }
        }

        private func watchForUserScroll(_ table: NSTableView) {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(userDidStartScrolling),
                name: NSScrollView.willStartLiveScrollNotification,
                object: table.enclosingScrollView
            )
        }

        @objc
        private func userDidStartScrolling() {
            userHasScrolled = true
        }

        private func record(_ table: NSTableView) {
            guard let clip = table.enclosingScrollView?.contentView else { return }
            self.table = table
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(didScroll),
                name: NSView.boundsDidChangeNotification,
                object: clip
            )
        }

        func playbackAdvanced() {
            guard isOnScreen else {
                // Not while SwiftUI is updating views.
                DispatchQueue.main.async { [weak self] in
                    guard let table = self?.table else { return }
                    Self.scroll(table, to: .init(row: 0, offset: 0))
                }
                return
            }
            didScroll()
        }

        @objc
        private func didScroll() {
            guard isOnScreen, let playlistID, let table, table.window != nil,
                  let clip = table.enclosingScrollView?.contentView
            else { return }

            let top = clip.bounds.minY + clip.contentInsets.top
            // No row while the list is empty or bouncing past its top.
            let row = table.row(at: NSPoint(x: table.bounds.midX, y: top))
            guard row >= 0 else { return }
            TablePositionMemory.scrollPositions[playlistID] = .init(
                row: row,
                offset: top - table.rect(ofRow: row).minY
            )
        }

        private static func scroll(_ table: NSTableView, to position: TablePositionMemory.ScrollPosition) {
            guard position.row < table.numberOfRows,
                  let scrollView = table.enclosingScrollView
            else { return }

            let clip = scrollView.contentView
            let y = table.rect(ofRow: position.row).minY + position.offset - clip.contentInsets.top
            clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: y))
            scrollView.reflectScrolledClipView(clip)
        }

        /// The nearest table in the view hierarchy that overlaps the helper and has the
        /// expected rows. Home's views stay in the window while other tabs are shown, so
        /// overlap alone could pick a hidden table.
        private static func table(behind helper: NSView, rowCount: Int, allowsMore: Bool) -> NSTableView? {
            guard helper.window != nil else { return nil }
            let helperRect = helper.convert(helper.bounds, to: nil)

            var ancestor = helper.superview
            while let view = ancestor {
                let match = TableScrollHelper.tableViews(in: view).first { table in
                    let container = table.enclosingScrollView ?? table
                    return (table.numberOfRows == rowCount || (allowsMore && table.numberOfRows > rowCount))
                        && container.convert(container.bounds, to: nil).intersects(helperRect)
                }
                if let match { return match }
                ancestor = view.superview
            }
            return nil
        }
    }

    private final class PassthroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
