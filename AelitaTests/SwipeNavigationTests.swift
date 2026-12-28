import AppKit
import Testing
@testable import Aelita

@MainActor
struct SwipeNavigationTests {
    private func scrollView(contentWidth: CGFloat, offset: CGFloat = 0) -> NSScrollView {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        scrollView.documentView = NSView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: 100))
        scrollView.contentView.scroll(to: NSPoint(x: offset, y: 0))
        return scrollView
    }

    @Test("content that fits leaves the swipe to navigation", arguments: [true, false])
    func fits(leading: Bool) {
        #expect(!SwipeNavigation.canScroll(scrollView(contentWidth: 200), towardsLeadingEdge: leading))
    }

    @Test("wide content keeps the swipe until it reaches that edge", arguments: [
        (CGFloat(0), false, true),
        (CGFloat(150), true, true),
        (CGFloat(300), true, false)
    ])
    func wide(offset: CGFloat, towardsLeading: Bool, towardsTrailing: Bool) {
        let view = scrollView(contentWidth: 500, offset: offset)
        #expect(SwipeNavigation.canScroll(view, towardsLeadingEdge: true) == towardsLeading)
        #expect(SwipeNavigation.canScroll(view, towardsLeadingEdge: false) == towardsTrailing)
    }
}
