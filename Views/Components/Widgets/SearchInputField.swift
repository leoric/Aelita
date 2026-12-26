import SwiftUI
import AppKit

struct SearchInputField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var fontSize: CGFloat
    var shouldFocus: Bool = false
    var onSubmit: (() -> Void)?
    
    init(
        text: Binding<String>,
        placeholder: String = "Search...",
        fontSize: CGFloat = 12,
        shouldFocus: Bool = false,
        onSubmit: (() -> Void)? = nil
    ) {
        self._text = text
        self.placeholder = placeholder
        self.fontSize = fontSize
        self.shouldFocus = shouldFocus
        self.onSubmit = onSubmit
    }
    
    func makeNSView(context: Context) -> NSSearchField {
        let searchField = NSSearchField()
        searchField.placeholderString = placeholder
        searchField.delegate = context.coordinator
        searchField.bezelStyle = .roundedBezel
        searchField.controlSize = fontSize <= 11 ? .mini : .small
        searchField.focusRingType = .default
        searchField.font = .systemFont(ofSize: fontSize)
        searchField.wantsLayer = true
        searchField.layer?.shadowOpacity = 0
        context.coordinator.startClearingOnEscape(searchField)
        
        return searchField
    }
    
    func updateNSView(_ nsView: NSSearchField, context: Context) {
        context.coordinator.parent = self
        nsView.stringValue = text
        nsView.placeholderString = placeholder
        
        if shouldFocus != context.coordinator.lastFocusState {
            context.coordinator.lastFocusState = shouldFocus
            if shouldFocus {
                DispatchQueue.main.async {
                    nsView.window?.makeFirstResponder(nsView)
                }
            }
        }
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: SearchInputField
        private let escapeMonitor = EscapeKeyMonitor()
        var lastFocusState = false
        
        init(_ parent: SearchInputField) {
            self.parent = parent
        }
        
        func startClearingOnEscape(_ searchField: NSSearchField) {
            escapeMonitor.start { [weak self, weak searchField] editor in
                guard let self, let searchField,
                      searchField.currentEditor() === editor,
                      !editor.string.isEmpty else { return false }

                searchField.stringValue = ""
                self.parent.text = ""
                return true
            }
        }
        
        func controlTextDidChange(_ obj: Notification) {
            if let searchField = obj.object as? NSSearchField {
                parent.text = searchField.stringValue
            }
        }
        
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // Handle Enter key to submit, even when the text is unchanged
            if commandSelector == #selector(NSResponder.insertNewline(_:)), let onSubmit = parent.onSubmit {
                onSubmit()
                return true
            }
            // Escape in an empty field clears focus; `escapeMonitor` handles a filled one
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                control.window?.makeFirstResponder(nil)
                return true
            }
            return false
        }
    }
}

// MARK: - Clear on Escape

/// Sees Escape before key equivalents, such as a sheet's Cancel button, can claim it.
final class EscapeKeyMonitor {
    private static let escapeKeyCode: UInt16 = 53
    private var monitor: Any?

    /// `handler` returns true when it used the key press.
    func start(_ handler: @escaping (NSTextView) -> Bool) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == Self.escapeKeyCode,
                  let editor = event.window?.firstResponder as? NSTextView,
                  // Escape belongs to the input method while it is composing.
                  !editor.hasMarkedText(),
                  handler(editor) else { return event }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    deinit {
        stop()
    }
}

private struct ClearOnEscape: ViewModifier {
    @Binding var text: String

    @FocusState private var isFocused: Bool
    @State private var escapeMonitor = EscapeKeyMonitor()

    func body(content: Content) -> some View {
        content
            .focused($isFocused)
            .onChange(of: isFocused) { _, focused in
                guard focused else {
                    escapeMonitor.stop()
                    return
                }
                escapeMonitor.start { editor in
                    guard !text.isEmpty, editor.string == text else { return false }
                    text = ""
                    return true
                }
            }
            .onDisappear {
                escapeMonitor.stop()
            }
    }
}

extension View {
    /// For a SwiftUI `TextField` used as a search or filter box.
    func clearsOnEscape(_ text: Binding<String>) -> some View {
        modifier(ClearOnEscape(text: text))
    }
}

// MARK: - Preview
#Preview {
    @Previewable @State var searchText = ""
    
    VStack(spacing: 20) {
        SearchInputField(
            text: $searchText,
            placeholder: "Search library...",
            fontSize: 12
        )
        .frame(width: 280)
        
        Text("Search text: \(searchText)")
            .foregroundColor(.secondary)
    }
    .padding()
    .frame(width: 400, height: 200)
}
