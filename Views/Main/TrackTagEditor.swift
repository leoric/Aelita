import SwiftUI

enum TagField: CaseIterable, Hashable {
    case title, artist, album, albumArtist, composer, genre, year
    case trackNumber, trackTotal, discNumber, discTotal

    var label: String {
        switch self {
        case .title: return String(localized: "Title")
        case .artist: return String(localized: "Artist")
        case .album: return String(localized: "Album")
        case .albumArtist: return String(localized: "Album Artist")
        case .composer: return String(localized: "Composer")
        case .genre: return String(localized: "Genre")
        case .year: return String(localized: "Year")
        case .trackNumber, .trackTotal: return String(localized: "Track")
        case .discNumber, .discTotal: return String(localized: "Disc")
        }
    }

    var isNumeric: Bool {
        switch self {
        case .trackNumber, .trackTotal, .discNumber, .discTotal: return true
        default: return false
        }
    }

    /// The library's "Unknown X" stand-in for a missing value, shown as an empty field.
    private var unknownPlaceholder: String? {
        switch self {
        case .artist: return LibraryFilterType.artists.unknownPlaceholder
        case .album: return LibraryFilterType.albums.unknownPlaceholder
        case .albumArtist: return LibraryFilterType.albumArtists.unknownPlaceholder
        case .composer: return LibraryFilterType.composers.unknownPlaceholder
        case .genre: return LibraryFilterType.genres.unknownPlaceholder
        case .year: return LibraryFilterType.years.unknownPlaceholder
        default: return nil
        }
    }

    func text(of track: FullTrack) -> String {
        let raw: String
        switch self {
        case .title: raw = track.title
        case .artist: raw = track.artist
        case .album: raw = track.album
        case .albumArtist: raw = track.albumArtist ?? ""
        case .composer: raw = track.composer
        case .genre: raw = track.genre
        case .year: raw = track.year
        case .trackNumber: raw = track.trackNumber.map(String.init) ?? ""
        case .trackTotal: raw = track.totalTracks.map(String.init) ?? ""
        case .discNumber: raw = track.discNumber.map(String.init) ?? ""
        case .discTotal: raw = track.totalDiscs.map(String.init) ?? ""
        }
        return raw == unknownPlaceholder ? "" : raw
    }

    func assign(_ value: String, to edit: inout TagEdit) {
        switch self {
        case .title: edit.title = value
        case .artist: edit.artist = value
        case .album: edit.album = value
        case .albumArtist: edit.albumArtist = value
        case .composer: edit.composer = value
        case .genre: edit.genre = value
        case .year: edit.year = value
        case .trackNumber: edit.trackNumber = value
        case .trackTotal: edit.trackTotal = value
        case .discNumber: edit.discNumber = value
        case .discTotal: edit.discTotal = value
        }
    }
}

enum TagCompilationState {
    case off, on, mixed
}

/// What the tag fields hold and which of them were changed, apart from how they are drawn.
struct TagForm {
    private(set) var values: [TagField: String]
    private let initialValues: [TagField: String]
    let mixedFields: Set<TagField>
    private(set) var touched: Set<TagField> = []
    private let initialCompilation: TagCompilationState
    var compilation: TagCompilationState

    init(fullTracks: [FullTrack]) {
        let supported = fullTracks.filter { TagWriter.supports(url: $0.url) }
        // With nothing editable the fields still show what the tracks hold.
        let editable = supported.isEmpty ? fullTracks : supported
        var initial: [TagField: String] = [:]
        var mixed: Set<TagField> = []
        for field in TagField.allCases {
            let distinct = Set(editable.map { field.text(of: $0) })
            if distinct.count == 1, let only = distinct.first {
                initial[field] = only
            } else {
                initial[field] = ""
                if distinct.count > 1 { mixed.insert(field) }
            }
        }

        let flags = Set(editable.map(\.compilation))
        let state: TagCompilationState = flags == [true] ? .on : (flags == [false] ? .off : .mixed)

        values = initial
        initialValues = initial
        mixedFields = mixed
        initialCompilation = state
        compilation = state
    }

    func trimmed(_ field: TagField) -> String {
        (values[field] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func set(_ newValue: String, for field: TagField) {
        values[field] = newValue
        if newValue == initialValues[field], !mixedFields.contains(field) {
            touched.remove(field)
        } else {
            touched.insert(field)
        }
    }

    mutating func revert() {
        values = initialValues
        touched = []
        compilation = initialCompilation
    }

    /// Touched fields whose value was emptied: written as "remove this tag".
    var clearedFields: [TagField] {
        TagField.allCases.filter { touched.contains($0) && trimmed($0).isEmpty }
    }

    var invalidFields: Set<TagField> {
        Set(TagField.allCases.filter { field in
            guard field.isNumeric, touched.contains(field) else { return false }
            let text = trimmed(field)
            return !text.isEmpty && !(Int(text).map { $0 >= 0 } ?? false)
        })
    }

    var pendingEdit: TagEdit {
        var edit = TagEdit()
        for field in TagField.allCases where touched.contains(field) {
            field.assign(trimmed(field), to: &edit)
        }
        if compilation != initialCompilation, compilation != .mixed {
            edit.compilation = compilation == .on
        }
        return edit
    }

    var isDirty: Bool {
        !touched.isEmpty || compilation != initialCompilation
    }
}

/// Tag fields of the Track Info panel for one or many tracks. Every field is an always-live
/// text field; one where the tracks differ shows "Multiple Values" and, if typed into,
/// overwrites all of them. Nothing is written until Save, and removing a value asks first.
struct TrackTagEditor: View {
    /// The tracks as the panel was opened with, handed to the library for writing.
    let tracks: [Track]
    /// The same tracks, loaded in full, that the fields are filled from.
    let fullTracks: [FullTrack]
    /// Shown above the compilation checkbox; not a tag, so the panel supplies it.
    let durationControl: AnyView?
    let onApplied: () -> Void

    @EnvironmentObject var libraryManager: LibraryManager

    @State private var form: TagForm
    @State private var isSaving = false
    @State private var showClearAlert = false
    @State private var editingField: TagField?
    @State private var valueBeforeEditing = ""
    @FocusState private var focusedField: TagField?

    /// Lets tests reach the view once it is on screen and its state is live.
    var didAppear: ((Self) -> Void)?

    init(
        tracks: [Track],
        fullTracks: [FullTrack],
        durationControl: AnyView? = nil,
        onApplied: @escaping () -> Void
    ) {
        self.tracks = tracks
        self.fullTracks = fullTracks
        self.durationControl = durationControl
        self.onApplied = onApplied

        _form = State(initialValue: TagForm(fullTracks: fullTracks))
    }

    // MARK: - Derived state

    private var editableCount: Int {
        tracks.filter(LibraryManager.canEditTags).count
    }

    private var skippedCount: Int {
        tracks.count - editableCount
    }

    private var values: [TagField: String] { form.values }
    private var touched: Set<TagField> { form.touched }
    private var mixedFields: Set<TagField> { form.mixedFields }
    private var compilation: TagCompilationState { form.compilation }
    private var clearedFields: [TagField] { form.clearedFields }
    private var invalidFields: Set<TagField> { form.invalidFields }
    private var pendingEdit: TagEdit { form.pendingEdit }
    private var isDirty: Bool { form.isDirty }

    private var canSave: Bool {
        !isSaving && invalidFields.isEmpty && !pendingEdit.isEmpty
    }

    // MARK: - Body

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header

            VStack(spacing: 8) {
                textRow(.albumArtist)
                textRow(.composer)
                textRow(.genre)
                textRow(.year, narrow: true)
                pairRow(number: .trackNumber, total: .trackTotal)
                pairRow(number: .discNumber, total: .discTotal)
                if let durationControl {
                    HStack(spacing: 12) {
                        rowLabel(String(localized: "Duration"))
                        durationControl
                            .frame(minHeight: 22)
                    }
                }
                compilationRow
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(.thinMaterial)
            )

            if skippedCount > 0, editableCount > 0 {
                Text("\(skippedCount) tracks in unsupported formats can't be edited and will be skipped.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .disabled(isSaving)
        .onAppear { didAppear?(self) }
        .alert(clearAlertTitle, isPresented: $showClearAlert) {
            Button("Remove", role: .destructive) { commit() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Empty fields remove that tag from the file\(editableCount > 1 ? "s" : "").")
        }
    }

    private var clearAlertTitle: String {
        let names = clearedFields.map(\.label).joined(separator: ", ")
        return editableCount > 1
            ? String(localized: "Remove \(names) from \(editableCount) tracks?")
            : String(localized: "Remove \(names)?")
    }

    // MARK: - Header

    /// Title, artist and album under the cover art: centered, without labels.
    private var header: some View {
        VStack(spacing: 4) {
            textField(.title, alignment: .center, lineLimit: 2)
                .font(.title2.weight(.semibold))
            textField(.artist, color: .secondary, alignment: .center, lineLimit: 2)
                .font(.system(size: 16))
            textField(.album, color: .secondary, alignment: .center, lineLimit: 2)
                .font(.system(size: 14))
        }
    }

    // MARK: - Rows

    private func textRow(_ field: TagField, narrow: Bool = false) -> some View {
        HStack(spacing: 12) {
            rowLabel(field.label)
            textField(field)
                .font(.system(size: 13))
                .frame(maxWidth: narrow ? 90 : .infinity)
            if narrow { Spacer(minLength: 0) }
        }
    }

    private func pairRow(number: TagField, total: TagField) -> some View {
        HStack(spacing: 12) {
            rowLabel(number.label)
            textField(number).font(.system(size: 13)).frame(width: 50)
            Text("of").foregroundColor(.secondary)
            textField(total).font(.system(size: 13)).frame(width: 50)
            Spacer(minLength: 0)
        }
    }

    /// Sits in the label column, beside the compilation checkbox: Revert and Save while
    /// something is edited, otherwise Undo Last Edit.
    @ViewBuilder private var editButtons: some View {
        Group {
            if isDirty {
                HStack(spacing: 4) {
                    Button("Revert", action: revert)
                    Button("Save", action: save)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSave)
                }
            } else if libraryManager.lastTagEdit != nil {
                Button("Undo Last Edit", action: undo)
            }
        }
        .controlSize(.small)
        .fixedSize()
    }

    private var compilationRow: some View {
        HStack(spacing: 12) {
            // The clear view holds the column even with no buttons, and the overlay
            // keeps them from changing the row's height.
            Color.clear
                .frame(width: 100, height: 0)
                .overlay(alignment: .trailing) { editButtons }
            Button(action: cycleCompilation) {
                HStack(spacing: 6) {
                    Image(systemName: compilationIcon)
                        .foregroundColor(compilation == .off ? .secondary : .accentColor)
                    Text("Part of a compilation")
                        .foregroundColor(compilation == .off ? .secondary : .primary)
                }
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
        }
    }

    private var compilationIcon: String {
        switch compilation {
        case .off: return "square"
        case .on: return "checkmark.square.fill"
        case .mixed: return "minus.square.fill"
        }
    }

    private func cycleCompilation() {
        guard editableCount > 0 else { return refuseEdit() }
        form.compilation = compilation == .on ? .off : .on
    }

    private func rowLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundColor(.secondary)
            .frame(width: 100, alignment: .trailing)
    }

    /// Plain text until double-clicked; then a text field until Return, Escape or focus loss.
    /// Editing only changes the form: nothing reaches the files until Save.
    @ViewBuilder
    private func textField(
        _ field: TagField,
        color: Color = .primary,
        alignment: Alignment = .leading,
        lineLimit: Int = 1
    ) -> some View {
        Group {
            if editingField == field {
                TextField("", text: binding(for: field))
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(alignment == .center ? .center : .leading)
                    .focused($focusedField, equals: field)
                    .onSubmit { editingField = nil }
                    .onExitCommand { cancelEditing(field) }
                    .onAppear { DispatchQueue.main.async { focusedField = field } }
            } else {
                displayText(for: field, color: color)
                    .lineLimit(lineLimit)
                    .multilineTextAlignment(alignment == .center ? .center : .leading)
                    .frame(maxWidth: .infinity, minHeight: 22, alignment: alignment)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        if editableCount > 0 { beginEditing(field) } else { refuseEdit() }
                    }
                    .help(String(localized: "Double-click to edit"))
                    .accessibilityIdentifier("tag-\(field)")
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(Color.red, lineWidth: invalidFields.contains(field) ? 1 : 0)
        )
        .onChange(of: focusedField) { _, newValue in
            if newValue == nil { editingField = nil }
        }
    }

    private func displayText(for field: TagField, color: Color) -> some View {
        let text = values[field] ?? ""
        let isPending = touched.contains(field)
        return Group {
            if text.isEmpty {
                Text(mixedFields.contains(field) && !isPending ? String(localized: "Multiple Values") : "—")
                    .foregroundColor(.secondary)
                    .italic(mixedFields.contains(field) && !isPending)
            } else {
                Text(text)
                    .foregroundColor(isPending ? .accentColor : color)
            }
        }
        .truncationMode(.tail)
    }

    /// An edit was asked for and none of the shown tracks can take it.
    private func refuseEdit() {
        let supported = tracks.contains { TagWriter.supports(url: $0.url) }
        CursorBalloon.show(
            supported
                ? String(localized: "This track can't be edited")
                : String(localized: "Format not supported for editing")
        )
    }

    private func beginEditing(_ field: TagField) {
        valueBeforeEditing = values[field] ?? ""
        editingField = field
    }

    private func cancelEditing(_ field: TagField) {
        setValue(valueBeforeEditing, for: field)
        editingField = nil
    }

    private func binding(for field: TagField) -> Binding<String> {
        Binding(
            get: { values[field] ?? "" },
            set: { setValue($0, for: field) }
        )
    }

    private func setValue(_ newValue: String, for field: TagField) {
        form.set(newValue, for: field)
    }

    // MARK: - Actions

    private func revert() {
        form.revert()
    }

    private func save() {
        guard canSave else { return }
        if clearedFields.isEmpty {
            commit()
        } else {
            showClearAlert = true
        }
    }

    private func commit() {
        let edit = pendingEdit
        guard !edit.isEmpty else { return }
        isSaving = true
        Task {
            await libraryManager.applyTagEdit(edit, to: tracks)
            await MainActor.run {
                isSaving = false
                onApplied()
            }
        }
    }

    private func undo() {
        isSaving = true
        Task {
            await libraryManager.undoLastTagEdit()
            await MainActor.run {
                isSaving = false
                onApplied()
            }
        }
    }
}
