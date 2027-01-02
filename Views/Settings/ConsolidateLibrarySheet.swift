import SwiftUI
import UniformTypeIdentifiers

/// Shows what "Consolidate library" is about to do, with the warning that it moves files, and
/// starts it on confirmation.
struct ConsolidateLibrarySheet: View {
    @ObservedObject var libraryManager: LibraryManager
    @Environment(\.dismiss)
    private var dismiss

    @State private var mergeIntoLargest = false
    @State private var preview: LibraryManager.ConsolidationPreview?
    @State private var templateRevision = 0
    @State private var showTemplateEditor = false
    @State private var window: NSWindow?
    /// The widths that show the longest source and destination in full.
    @State private var columnWidths = (source: CGFloat(300), destination: CGFloat(300))
    @State private var didFitWidth = false

    private static let minWidth: CGFloat = 560
    private static let minHeight: CGFloat = 480
    /// The sheet's padding, plus the table's borders and vertical scroller.
    private static let tableInsets: CGFloat = 64

    private var largestFolder: Folder? {
        LibraryManager.consolidationTarget(among: libraryManager.folders)
    }

    private var target: Folder? { mergeIntoLargest ? largestFolder : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Consolidate Library")
                .font(.headline)

            Label {
                Text(
                    """
                    This moves and renames the files in your library folders on disk. Other apps, and \
                    anything else that refers to the current locations of your files, will no longer find \
                    them. Playback is stopped and the queue is emptied while files are moved, then loaded back.
                    """
                )
                .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
            }
            .font(.system(size: 12))

            if let largestFolder {
                folderChoice(largestFolder)
            }

            HStack(alignment: .firstTextBaseline) {
                Text("Pattern")
                    .font(.system(size: 12))
                Text(LibraryManager.filenameTemplateSource)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button("Edit Template…") { showTemplateEditor = true }
            }

            Text("Preview")
                .font(.system(size: 12, weight: .semibold))

            previewContent
                .frame(maxWidth: .infinity, minHeight: 260, maxHeight: .infinity)

            if let logs = ConsolidationJournal.directory?.path {
                Text("Every move is logged in \((logs as NSString).abbreviatingWithTildeInPath), so it can be undone by hand.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Consolidate") {
                    dismiss()
                    let folder = target
                    Task { await libraryManager.consolidateLibrary(into: folder) }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled((preview?.moveCount ?? 0) == 0)
            }
        }
        .padding(20)
        .frame(
            minWidth: Self.minWidth, idealWidth: 700, maxWidth: .infinity,
            minHeight: Self.minHeight, idealHeight: 620, maxHeight: .infinity
        )
        .background(SheetWindowAccessor { window in
            DispatchQueue.main.async { configureWindow(window) }
        })
        .sheet(isPresented: $showTemplateEditor, onDismiss: { templateRevision += 1 }, content: {
            FilenameTemplateSheet()
        })
        // Reloads when the folder choice or the template changes.
        .task(id: "\(mergeIntoLargest)-\(templateRevision)") {
            preview = nil
            let result = await libraryManager.consolidationPreview(into: target)
            guard !Task.isCancelled else { return }
            // Before the table is created, so that it lays out its columns at the final width.
            columnWidths = Self.columnWidths(for: result.rows)
            fitWidth(to: result.rows)
            preview = result
        }
    }

    // MARK: - Window sizing

    /// macOS sheets are not resizable by default.
    private func configureWindow(_ window: NSWindow) {
        self.window = window
        window.styleMask.insert(.resizable)
        window.contentMinSize = NSSize(width: Self.minWidth, height: Self.minHeight)
        window.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // In case the preview was ready before the window was.
        if let preview { fitWidth(to: preview.rows) }
    }

    /// Widens (or narrows) the window to fit the table, up to the width of the screen. Runs
    /// once, so that reloading the preview never undoes a size the user has chosen.
    private func fitWidth(to rows: [LibraryManager.ConsolidationPreview.Row]) {
        guard !didFitWidth, !rows.isEmpty, let window else { return }
        didFitWidth = true

        let widths = Self.columnWidths(for: rows)
        let content = window.contentRect(forFrameRect: window.frame)
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame
        let maxWidth = screen?.width ?? 1440
        let wanted = widths.source + widths.destination + Self.tableInsets
        let width = min(max(wanted, Self.minWidth), maxWidth)

        // When the screen is too narrow, shrink both columns alike so that both stay visible.
        if wanted > width {
            let scale = (width - Self.tableInsets) / (widths.source + widths.destination)
            columnWidths = (widths.source * scale, widths.destination * scale)
        }

        var frame = window.frame
        let delta = width - content.width
        frame.size.width += delta
        frame.origin.x -= delta / 2
        if let screen {
            frame.origin.x = max(screen.minX, min(frame.origin.x, screen.maxX - frame.width))
        }
        window.setFrame(frame, display: true)
    }

    private static func columnWidths(
        for rows: [LibraryManager.ConsolidationPreview.Row]
    ) -> (source: CGFloat, destination: CGFloat) {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]
        func width(_ text: String) -> CGFloat {
            (text as NSString).size(withAttributes: attributes).width
        }
        let cellPadding: CGFloat = 24
        return (
            source: ceil(rows.map { width($0.source) }.max() ?? 0) + cellPadding,
            destination: ceil(rows.map { width($0.destination) }.max() ?? 0) + cellPadding
        )
    }

    /// `text` with the characters that have no counterpart in `other` marked. The background is
    /// coloured, not the glyphs, so that an added space or dot can be seen.
    private static func highlighted(_ text: String, comparedTo other: String, color: Color) -> AttributedString {
        let characters = Array(text)
        // What it takes to turn `other` into `text`: the insertions are what only `text` has.
        let changed = Set(characters.difference(from: Array(other)).insertions.map { change in
            guard case let .insert(offset, _, _) = change else { return -1 }
            return offset
        })

        var result = AttributedString()
        var start = 0
        while start < characters.count {
            let isChanged = changed.contains(start)
            var end = start + 1
            while end < characters.count, changed.contains(end) == isChanged { end += 1 }
            var run = AttributedString(String(characters[start..<end]))
            if isChanged { run.swiftUI.backgroundColor = color.opacity(0.4) }
            result += run
            start = end
        }
        return result
    }

    private func folderChoice(_ largest: Folder) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("You have \(LibraryManager.localFolders(libraryManager.folders).count) library folders.")
                .font(.system(size: 12))
            Picker("", selection: $mergeIntoLargest) {
                Text("Keep each library folder separate").tag(false)
                Text("Move everything into \(largest.url.path) (\(largest.trackCount) tracks, the most)").tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
        }
    }

    @ViewBuilder private var previewContent: some View {
        if let preview {
            if let error = preview.templateError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(summary(preview))
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("Export Full Preview…") { export(preview) }
                            .disabled(preview.allMoves.isEmpty)
                    }

                    if preview.rows.isEmpty {
                        Text("Nothing to move")
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Table(preview.rows) {
                            TableColumn("Source") { row in
                                Text(Self.highlighted(row.source, comparedTo: row.destination, color: .red))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(row.source)
                            }
                            .width(min: 100, ideal: columnWidths.source)
                            TableColumn("Destination") { row in
                                Text(Self.highlighted(row.destination, comparedTo: row.source, color: .green))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(row.destination)
                            }
                            .width(min: 100, ideal: columnWidths.destination)
                        }
                        if preview.hiddenMoveCount > 0 {
                            Text("Showing the first \(preview.moveCount - preview.hiddenMoveCount) of \(preview.moveCount) moves. Export the full preview to see all of them.")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        } else {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Saves every move as a line `current path | new path`.
    private func export(_ preview: LibraryManager.ConsolidationPreview) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "consolidation-preview.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let text = preview.allMoves.map { "\($0.source) | \($0.destination)" }.joined(separator: "\n") + "\n"
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    private func summary(_ preview: LibraryManager.ConsolidationPreview) -> String {
        var parts = [String(localized: "\(preview.moveCount) to move")]
        if preview.alreadyInPlace > 0 { parts.append(String(localized: "\(preview.alreadyInPlace) already in place")) }
        if preview.conflicts > 0 {
            parts.append(String(localized: "\(preview.conflicts) skipped: the new name is taken"))
        }
        if preview.unavailable > 0 { parts.append(String(localized: "\(preview.unavailable) skipped: not found")) }
        if preview.cueFolder > 0 {
            parts.append(String(localized: "\(preview.cueFolder) skipped: the folder has a CUE sheet"))
        }
        if preview.leftAlone > 0 {
            parts.append(String(localized: "\(preview.leftAlone) CUE or server tracks left alone"))
        }
        return parts.joined(separator: " · ")
    }
}
