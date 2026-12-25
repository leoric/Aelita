import SwiftUI

/// Preview for the automated album merge. Mirrors `MergeEntitySheet`, but shows every group of
/// duplicate albums at once: the album a group merges into on top, the albums folded into it
/// below. Everything starts ticked; unticked albums stay as they are.
struct AutoMergeAlbumsSheet: View {
    @EnvironmentObject var libraryManager: LibraryManager
    let request: AutoAlbumMergeRequest

    @State private var searchText: String = ""
    @State private var selection: MergeSelection<Int64>
    @State private var isMerging = false
    @State private var showingConfirmation = false

    init(request: AutoAlbumMergeRequest) {
        self.request = request
        _selection = State(initialValue: Self.initialSelection(for: request.groups))
    }

    // MARK: - Derived state

    /// Everything starts ticked.
    static func initialSelection(for groups: [AlbumAutoMergeGroup]) -> MergeSelection<Int64> {
        MergeSelection(Set(groups.flatMap { $0.members.map(\.album.id) }))
    }

    private var filteredGroups: [AlbumAutoMergeGroup] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return request.groups }
        return request.groups.filter { group in
            ([group.winner] + group.members.map(\.album)).contains {
                $0.title.lowercased().contains(query) || ($0.artistName?.lowercased().contains(query) ?? false)
            }
        }
    }

    private var filteredMemberIds: [Int64] {
        filteredGroups.flatMap { $0.members.map(\.album.id) }
    }

    private var allFilteredSelected: Bool {
        selection.containsAll(filteredMemberIds)
    }

    private var selectedGroupCount: Int {
        request.groups.filter { group in group.members.contains { selection.contains($0.album.id) } }.count
    }

    private var canMerge: Bool {
        !selection.isEmpty && !isMerging
    }

    private var summary: String? {
        guard !selection.isEmpty else { return nil }
        return String(localized: "Merging \(selection.count) albums into \(selectedGroupCount)")
    }

    // MARK: - Body

    var body: some View {
        VStack(spacing: 0) {
            PlaylistEditorHeader(title: String(localized: "Merge Duplicate Albums")) {
                dismiss()
            }
            Divider()
            intro
            Divider()
            controls
            Divider()
            groupList
            Divider()
            PlaylistEditorFooter(
                summary: summary,
                saveTitle: String(localized: "Merge"),
                canSave: canMerge,
                onCancel: { dismiss() },
                onSave: { showingConfirmation = true }
            )
        }
        .frame(width: 640, height: 700)
        .confirmationDialog(
            String(localized: "Merge \(selection.count) albums into \(selectedGroupCount)?"),
            isPresented: $showingConfirmation,
            titleVisibility: .visible
        ) {
            Button(String(localized: "Merge")) { performMerge() }
                .keyboardShortcut(.defaultAction)
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text("Each ticked album will be combined into the album shown above it. It cannot be undone.")
        }
    }

    // MARK: - Intro

    private var intro: some View {
        Text(
            """
            Albums with the same title and artist, or that consist only of compilation tracks, are listed here. \
            Ticked albums are merged into the album above them.
            """
        )
            .font(.subheadline)
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
    }

    // MARK: - Search + Select All

    private var controls: some View {
        VStack(spacing: 8) {
            MergeSearchBox(placeholder: LibraryFilterType.albums.filterPlaceholder, text: $searchText)

            HStack {
                Toggle(isOn: Binding(
                    get: { allFilteredSelected },
                    set: { selection.set($0, for: filteredMemberIds) }
                )) {
                    Text("Select All (\(filteredMemberIds.count))")
                        .font(.subheadline)
                        .fontWeight(.medium)
                }
                .toggleStyle(.checkbox)
                .disabled(filteredMemberIds.isEmpty)

                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: - Group list

    @ViewBuilder private var groupList: some View {
        if request.groups.isEmpty {
            MergeEmptyState(message: String(localized: "No duplicate albums found"))
        } else if filteredGroups.isEmpty {
            MergeEmptyState(message: String(localized: "No matches"))
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(filteredGroups) { group in
                        groupHeader(group)
                        ForEach(group.members) { member in
                            MergeCandidateRow(
                                candidate: candidate(for: member),
                                isSelected: selection.contains(member.id)
                            ) { toggle(member.id) }
                            Divider().padding(.leading, 44)
                        }
                    }
                }
            }
        }
    }

    /// The album the group merges into. It is not selectable: it is what the rest fold into.
    private func groupHeader(_ group: AlbumAutoMergeGroup) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(group.winner.title)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)

                if let artist = group.winner.artistName, !artist.isEmpty {
                    Text(artist)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            Text(HelperUtils.songCount(group.winner.trackCount))
                .font(.caption)
                .foregroundColor(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.08))
    }

    private func candidate(for member: AlbumAutoMergeGroup.Member) -> MergeCandidate {
        let reason: String
        switch member.reason {
        case .sameArtist: reason = String(localized: "Same artist")
        case .compilation: reason = String(localized: "Compilation")
        }
        let subtitle = [member.album.artistName, reason].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return MergeCandidate(
            id: "album:\(member.album.id)",
            name: member.album.title,
            subtitle: subtitle,
            trackCount: member.album.trackCount,
            artistName: nil,
            albumId: member.album.id
        )
    }

    // MARK: - Actions

    private func dismiss() {
        libraryManager.pendingAutoAlbumMerge = nil
    }

    private func toggle(_ albumId: Int64) {
        selection.toggle(albumId)
    }

    private func performMerge() {
        isMerging = true
        Task {
            // Success clears pendingAutoAlbumMerge, dismissing the sheet.
            await libraryManager.performAutoAlbumMerge(request.groups, selectedAlbumIds: selection.ids)
            await MainActor.run { isMerging = false }
        }
    }
}
