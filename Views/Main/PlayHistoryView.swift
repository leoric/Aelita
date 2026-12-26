import SwiftUI

/// The playback history side panel: listens grouped by day, newest first.
struct PlayHistoryView: View {
    let onClose: () -> Void

    @EnvironmentObject var libraryManager: LibraryManager
    @EnvironmentObject var playlistManager: PlaylistManager

    @State private var entries: [PlayHistoryEntry] = []
    @State private var searchText = ""
    /// Nil until the first load opens the newest day.
    @State private var expandedDays: Set<Date>?
    @State private var hoveredID: Int64?
    @State private var showingClearConfirmation = false

    private struct Day: Identifiable {
        let id: Date
        var entries: [PlayHistoryEntry]
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            SearchInputField(text: $searchText, placeholder: String(localized: "Search history..."), fontSize: 11)
                .padding(8)

            if days.isEmpty {
                Text(query.isEmpty ? "Nothing played yet" : "No matches")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .playHistoryDidChange).receive(on: DispatchQueue.main)) { _ in
            Task { await load() }
        }
        .alert("Clear Playback History", isPresented: $showingClearConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Clear", role: .destructive) {
                libraryManager.databaseManager.clearPlayHistory()
            }
        } message: {
            Text("Are you sure you want to delete the whole playback history?")
        }
    }

    private var header: some View {
        ListHeader(opaque: true) {
            Button(action: onClose) {
                Image(systemName: Icons.xmarkCircleFill)
                    .font(.system(size: 16))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)

            Text("Playback History")
                .headerTitleStyle()

            Spacer()

            if !entries.isEmpty {
                Button {
                    showingClearConfirmation = true
                } label: {
                    Image(systemName: Icons.trash)
                        .font(.system(size: 14))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear Playback History")
            }
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(days) { day in
                    dayHeader(day.id)
                    if isExpanded(day.id) {
                        ForEach(day.entries) { row($0) }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
    }

    private func dayHeader(_ day: Date) -> some View {
        Button {
            var expanded = expandedDays ?? []
            if expanded.remove(day) == nil { expanded.insert(day) }
            expandedDays = expanded
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isExpanded(day) ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 10)
                Text(title(for: day))
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
            }
            .foregroundColor(.secondary)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func row(_ entry: PlayHistoryEntry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.system(size: 13))
                    .lineLimit(1)
                Text(entry.artist)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                if entry.isUnfinished {
                    progressLine(entry.progress)
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(entry.playedAt.formatted(date: .omitted, time: .shortened))
                .font(.system(size: 11).monospacedDigit())
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 5)
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(hoveredID == entry.id ? Color.secondary.opacity(0.12) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hoveredID = $0 ? entry.id : nil }
        .onTapGesture(count: 2) {
            play(entry, at: entry.isUnfinished ? entry.position : 0)
        }
        .contextMenu {
            if entry.isUnfinished {
                Button("Resume") { play(entry, at: entry.position) }
            }
            Button("Play from Start") { play(entry, at: 0) }
            Button("Play Next") { withTrack(entry) { playlistManager.playNext($0) } }
            Button("Add to Queue") { withTrack(entry) { playlistManager.addToQueue($0) } }
        }
    }

    private func progressLine(_ progress: Double) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: geometry.size.width * progress)
            }
        }
        .frame(height: 2)
    }

    // MARK: - Data

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var days: [Day] {
        let calendar = Calendar.current
        var result: [Day] = []

        for entry in entries {
            if !query.isEmpty,
               ![entry.title, entry.artist, entry.album].contains(where: { $0.localizedCaseInsensitiveContains(query) }) {
                continue
            }

            let day = calendar.startOfDay(for: entry.playedAt)
            if result.last?.id == day {
                result[result.count - 1].entries.append(entry)
            } else {
                result.append(Day(id: day, entries: [entry]))
            }
        }
        return result
    }

    /// Every day with a match is open while searching.
    private func isExpanded(_ day: Date) -> Bool {
        !query.isEmpty || expandedDays?.contains(day) == true
    }

    private func title(for day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return String(localized: "Today") }
        if Calendar.current.isDateInYesterday(day) { return String(localized: "Yesterday") }
        return day.formatted(date: .abbreviated, time: .omitted)
    }

    private func load() async {
        entries = await libraryManager.databaseManager.playHistory()
        if expandedDays == nil, let newest = entries.first {
            expandedDays = [Calendar.current.startOfDay(for: newest.playedAt)]
        }
    }

    // MARK: - Playback

    private func play(_ entry: PlayHistoryEntry, at position: Double) {
        withTrack(entry) { playlistManager.playFromHistory($0, at: position) }
    }

    /// Beeps when the track is no longer in the library.
    private func withTrack(_ entry: PlayHistoryEntry, _ action: (Track) -> Void) {
        guard let track = libraryManager.databaseManager.track(for: entry) else {
            NSSound.beep()
            return
        }
        action(track)
    }
}
