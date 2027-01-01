import AppKit
import SwiftUI

/// A short message that appears under the mouse pointer and fades away by itself. It is its
/// own window, so the panel it was asked from can't clip it.
@MainActor
enum CursorBalloon {
    private static var panel: NSPanel?
    private static var dismissTask: Task<Void, Never>?

    static func show(_ message: String) {
        close()

        let content = NSHostingView(rootView: Balloon(message: message))
        let size = content.fittingSize
        let mouse = NSEvent.mouseLocation
        var origin = NSPoint(x: mouse.x - size.width / 2, y: mouse.y - size.height - 18)

        if let area = NSScreen.screens.first(where: { $0.frame.contains(mouse) })?.visibleFrame {
            origin.x = min(max(origin.x, area.minX), area.maxX - size.width)
            // No room below the pointer: go above it.
            if origin.y < area.minY { origin.y = mouse.y + 12 }
        }

        let window = NSPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .popUpMenu
        window.ignoresMouseEvents = true
        window.contentView = content
        window.alphaValue = 0
        window.orderFrontRegardless()
        panel = window

        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [.announcement: message]
        )

        dismissTask = Task {
            await fade(window, to: 1, duration: 0.15)
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            await fade(window, to: 0, duration: 0.5)
            guard !Task.isCancelled else { return }
            close()
        }
    }

    private static func close() {
        dismissTask?.cancel()
        dismissTask = nil
        panel?.close()
        panel = nil
    }

    private static func fade(_ window: NSPanel, to alpha: CGFloat, duration: TimeInterval) async {
        await NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            window.animator().alphaValue = alpha
        }
    }

    private struct Balloon: View {
        let message: String

        var body: some View {
            Text(message)
                .font(.system(size: 12))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().stroke(.separator))
                .fixedSize()
        }
    }
}
