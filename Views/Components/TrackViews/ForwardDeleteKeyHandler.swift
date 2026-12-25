import AppKit
import SwiftUI

/// Calls `action` when Forward Delete (fn+⌫) is pressed while the `NSTableView` behind
/// this view has keyboard focus. Place it as the table's `.background`.
///
/// A local key monitor is used because SwiftUI's `Table` is `NSTableView`-backed and does
/// not reliably pass this key on to `onKeyPress`. Typing in a text field is left alone.
struct ForwardDeleteKeyHandler: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        MonitorView()
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.action = action
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.removeMonitor()
    }

    final class MonitorView: NSView {
        var action: (() -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.shouldHandle(event) else { return event }
                self.action?()
                return nil
            }
        }

        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit { removeMonitor() }

        private func shouldHandle(_ event: NSEvent) -> Bool {
            let forwardDeleteKeyCode: UInt16 = 117
            guard event.keyCode == forwardDeleteKeyCode,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  let window, event.window === window, window.isKeyWindow,
                  window.attachedSheet == nil,
                  !isHiddenOrHasHiddenAncestor,
                  let responder = window.firstResponder as? NSView,
                  !(responder is NSTextView) else { return false }

            // The focused view must be a table occupying this view's area.
            var candidate: NSView? = responder
            while let view = candidate, !(view is NSTableView) {
                candidate = view.superview
            }
            guard let table = candidate else { return false }
            let overlap = table.convert(table.bounds, to: nil).intersection(convert(bounds, to: nil))
            return !overlap.isNull && overlap.width > 0 && overlap.height > 0
        }
    }
}
