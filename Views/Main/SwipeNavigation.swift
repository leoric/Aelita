//
// Back and forward by swiping on the trackpad, as in a browser.
//

import AppKit

/// Follows System Settings > Trackpad > More Gestures > "Swipe between pages". Two-finger
/// swipes arrive as scroll events and three-finger swipes as swipe events.
@MainActor
final class SwipeNavigation {
    private var monitor: Any?
    /// Set from the start of a scroll gesture until its direction is known.
    private var isUndecided = false

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .swipe]) { [weak self] event in
            guard let self, self.handle(event) else { return event }
            return nil
        }
    }

    /// Whether the event was used for navigation.
    private func handle(_ event: NSEvent) -> Bool {
        guard let window = WindowManager.shared.mainWindow,
              event.window === window,
              window.attachedSheet == nil,
              !WindowManager.shared.isImmersiveActive else { return false }

        if event.type == .swipe {
            guard event.deltaX != 0 else { return false }
            navigate(back: event.deltaX > 0)
            return true
        }
        return handleScroll(event, in: window)
    }

    private func handleScroll(_ event: NSEvent, in window: NSWindow) -> Bool {
        if event.phase == .began { isUndecided = true }
        guard isUndecided, event.phase == .began || event.phase == .changed else { return false }

        let x = event.scrollingDeltaX
        let y = event.scrollingDeltaY
        guard x != 0 || y != 0 else { return false }
        isUndecided = false

        let history = NavigationHistory.shared
        let back = x > 0
        guard NSEvent.isSwipeTrackingFromScrollEventsEnabled,
              abs(x) > abs(y),
              back ? history.canGoBack : history.canGoForward,
              !Self.canScroll(under: event.locationInWindow, in: window, towardsLeadingEdge: back)
        else { return false }

        // Positive amounts go back, negative ones forward.
        event.trackSwipeEvent(
            options: .lockDirection,
            dampenAmountThresholdMin: history.canGoForward ? -1 : 0,
            max: history.canGoBack ? 1 : 0
        ) { [weak self] amount, phase, _, _ in
            // Ended means the swipe went far enough; a short one is cancelled.
            if phase == .ended {
                self?.navigate(back: amount > 0)
            }
        }
        return true
    }

    private func navigate(back: Bool) {
        let history = NavigationHistory.shared
        history.go(to: history.index + (back ? -1 : 1))
    }

    /// Horizontal scrolling comes first: a swipe only navigates once a carousel or wide
    /// table under the pointer has reached its edge.
    private static func canScroll(under point: NSPoint, in window: NSWindow, towardsLeadingEdge: Bool) -> Bool {
        guard let content = window.contentView else { return false }
        var view = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
        while let current = view {
            if let scrollView = current as? NSScrollView,
               canScroll(scrollView, towardsLeadingEdge: towardsLeadingEdge) {
                return true
            }
            view = current.superview
        }
        return false
    }

    static func canScroll(_ scrollView: NSScrollView, towardsLeadingEdge: Bool) -> Bool {
        guard let document = scrollView.documentView else { return false }
        let visible = scrollView.contentView.bounds
        let insets = scrollView.contentView.contentInsets
        return towardsLeadingEdge
            ? visible.minX > document.frame.minX - insets.left + 0.5
            : visible.maxX < document.frame.maxX + insets.right - 0.5
    }
}
