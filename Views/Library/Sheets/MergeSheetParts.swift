import SwiftUI

// Pieces shared by the manual merge sheet and the automated album merge sheet, so the two
// look and behave the same.

/// The rounded search field above the candidate list.
struct MergeSearchBox: View {
    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack {
            Image(systemName: Icons.magnifyingGlass)
                .foregroundColor(.secondary)

            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .clearsOnEscape($text)

            if !text.isEmpty {
                Button(action: { text = "" }, label: {
                    Image(systemName: Icons.xmarkCircleFill)
                        .foregroundColor(.secondary)
                })
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3), lineWidth: 1))
    }
}

/// A checkbox row for one merge candidate: name, optional subtitle and song count.
struct MergeCandidateRow: View {
    let candidate: MergeCandidate
    let isSelected: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Toggle(isOn: Binding(get: { isSelected }, set: { _ in onToggle() })) {
                EmptyView()
            }
            .toggleStyle(.checkbox)

            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.name)
                    .font(.body)
                    .lineLimit(1)

                if let subtitle = candidate.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            Text(HelperUtils.songCount(candidate.trackCount))
                .font(.caption)
                .foregroundColor(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
    }
}

/// Centered icon and message for an empty or fully filtered list.
struct MergeEmptyState: View {
    let message: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: Icons.magnifyingGlass)
                .font(.system(size: 32))
                .foregroundColor(.gray)
            Text(message)
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

/// The ticked rows of a merge sheet.
struct MergeSelection<ID: Hashable> {
    private(set) var ids: Set<ID>

    init(_ ids: Set<ID> = []) {
        self.ids = ids
    }

    var isEmpty: Bool { ids.isEmpty }
    var count: Int { ids.count }

    func contains(_ id: ID) -> Bool {
        ids.contains(id)
    }

    /// True when there is at least one row and all of them are ticked.
    func containsAll(_ rows: [ID]) -> Bool {
        !rows.isEmpty && rows.allSatisfy(ids.contains)
    }

    mutating func toggle(_ id: ID) {
        if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
    }

    /// Ticks or unticks the listed rows and leaves every other row as it was.
    mutating func set(_ isSelected: Bool, for rows: [ID]) {
        if isSelected { ids.formUnion(rows) } else { ids.subtract(rows) }
    }
}
