import AppKit
import SwiftUI

/// Calls `action` when ⌫ or Forward Delete (fn+⌫) is pressed in a focused track list,
/// passing whether ⌘ was held. Place it as the list's `.background`.
///
/// A local key monitor is used because SwiftUI's `Table` is `NSTableView`-backed and does
/// not reliably pass these keys on to `onKeyPress`. Typing in a text field is left alone.
struct DeleteKeyHandler: NSViewRepresentable {
    /// For lists that are not backed by a table: whether the list has keyboard focus.
    /// Nil means that the `NSTableView` behind this view must be the first responder.
    var isFocused: Bool?
    let action: (_ isCommandPressed: Bool) -> Void

    func makeNSView(context: Context) -> MonitorView {
        MonitorView()
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.isFocused = isFocused
        view.action = action
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.removeMonitor()
    }

    final class MonitorView: NSView {
        var isFocused: Bool?
        var action: ((Bool) -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.shouldHandle(event) else { return event }
                self.action?(event.modifierFlags.contains(.command))
                return nil
            }
        }

        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit { removeMonitor() }

        private func shouldHandle(_ event: NSEvent) -> Bool {
            let deleteKeyCode: UInt16 = 51
            let forwardDeleteKeyCode: UInt16 = 117
            guard event.keyCode == deleteKeyCode || event.keyCode == forwardDeleteKeyCode,
                  event.modifierFlags.intersection([.option, .control, .shift]).isEmpty,
                  let window, event.window === window, window.isKeyWindow,
                  window.attachedSheet == nil,
                  !isHiddenOrHasHiddenAncestor,
                  !(window.firstResponder is NSTextView) else { return false }

            if let isFocused { return isFocused }

            // The focused view must be a table occupying this view's area.
            var candidate = window.firstResponder as? NSView
            while let view = candidate, !(view is NSTableView) {
                candidate = view.superview
            }
            guard let table = candidate else { return false }
            let overlap = table.convert(table.bounds, to: nil).intersection(convert(bounds, to: nil))
            return !overlap.isNull && overlap.width > 0 && overlap.height > 0
        }
    }
}
