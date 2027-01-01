// swiftlint:disable file_length
import SwiftUI

struct TrackTableView: View {
    let tracks: [Track]
    let playlistID: UUID?
    let entityID: UUID?
    let playbackTargetID: UUID?
    let grouping: TrackGrouping
    let fallbackSortOrder: [KeyPathComparator<Track>]
    let usesGlobalSortOrder: Bool
    // Queue source recorded when playing from this table (non-playlist tables); folder detail
    // views pass .folder so row playback keeps folder context, matching the header Play/Shuffle.
    let queueSource: PlaylistManager.QueueSource
    let onPlayTrack: (Track) -> Void
    let contextMenuItems: ([Track], PlaybackManager) -> [ContextMenuItem]
    @Binding var sortOrder: [KeyPathComparator<Track>]
    @Binding var tableRowSize: TableRowSize
    
    @EnvironmentObject var playbackManager: PlaybackManager
    @EnvironmentObject var playlistManager: PlaylistManager
    @Environment(\.isInActiveTab)
    private var isInActiveTab
    
    @State private var selection: Set<Track.ID> = []
    @State private var sortedTracks: [Track] = []
    /// Set when this table was opened to show the playing track.
    @State private var revealsOnAppear = false
    /// Times playback moved on while "Selection follows playback" was on.
    @State private var advanceCount = 0
    @AppStorage("selectionFollowsPlayback")
    private var selectionFollowsPlayback = false
    /// Set around a programmatic selection change (following playback, or carrying the
    /// selection over to reloaded rows) so it doesn't steal keyboard focus.
    @State private var selectionChangeIsFromPlayback = false
    /// Set when a remembered selection is put back, which is not the user selecting it.
    @State private var selectionChangeIsRestore = false
    /// Set when `tracks` was reloaded while rows were selected, so the next `sortedTracks`
    /// update re-points the selection at the fresh rows. Keeps every other update free of it.
    @State private var needsSelectionCarryOver = false
    /// Bumped to scroll the selected row into view (see `TableScrollHelper`).
    @State private var scrollToSelectionToken = 0
    /// Off after a re-sort: redrawing the rows for every frame of a scroll is costly.
    @State private var animatesScrollToSelection = true
    @State private var artistTrackSections: [ArtistTrackSection] = []
    @State private var trackFavorites: [Int64: Bool] = [:]
    /// Ratings keyed by track ID (0 = unrated). Like `trackFavorites`, this is read directly
    /// by the cell closures: mutating a row inside `sortedTracks` keeps its identity, so
    /// the Table doesn't redraw that row's cells on its own.
    @State private var trackRatings: [Int64: Int] = [:]
    /// Statistics of tracks played since `tracks` was loaded, keyed by track ID and read by
    /// the cell closures like `trackRatings`, so a play doesn't change a row's identity.
    @State private var trackPlayStats: [Int64: (playCount: Int, lastPlayed: Date?)] = [:]
    @State private var sortGeneration = 0
    @State private var artistGroupingGeneration = 0
    @FocusState private var isTableFocused: Bool

    @AppStorage("groupArtistTracksByAlbum")
    private var groupsArtistTracksByAlbum = true

    @AppStorage("artistAlbumGroupsAscending")
    private var artistAlbumGroupsAscending = true

    @AppStorage("artistAlbumGroupSortField")
    private var artistAlbumGroupSortField: ArtistAlbumGroupSortField = .albumName
    
    @State private var isCustomSort: Bool = false
    @State private var hasInitializedCustomization = false
    @State private var columnCustomization: TableColumnCustomization<Track> = {
        TrackTableColumnOrderMigration.runOnce()
        if let data = UserDefaults.standard.data(forKey: "trackTableColumnCustomizationData"),
           !data.isEmpty,
           let decoded = try? JSONDecoder().decode(TableColumnCustomization<Track>.self, from: data) {
            return decoded
        }
        return TableColumnCustomization<Track>()
    }()
    
    @AppStorage("trackTableColumnCustomizationData")
    private var columnCustomizationData = Data()

    // Two-line playlist rows ("Settings > Appearance") fold Rating, Album and Year into the
    // Title, Artist and Duration columns. They get their own column layout so the one-line
    // layout's saved columns are left alone.
    @AppStorage("playlistTwoLineRows")
    private var playlistTwoLineRows = false

    @AppStorage("trackTableTwoLineColumnCustomizationData")
    private var twoLineColumnCustomizationData = Data()

    @State private var twoLineColumnCustomization: TableColumnCustomization<Track> = {
        TrackTableColumnOrderMigration.runOnce()
        if let data = UserDefaults.standard.data(forKey: "trackTableTwoLineColumnCustomizationData"),
           !data.isEmpty,
           let decoded = try? JSONDecoder().decode(TableColumnCustomization<Track>.self, from: data) {
            return decoded
        }
        return TableColumnCustomization<Track>()
    }()
    
    private static let trackFont = Font.system(size: 13, weight: .regular)
    private static let currentTrackFont = Font.system(size: 13, weight: .medium)
    private static let currentTrackTitleFont = Font.system(size: 13, weight: .bold)
    private static let secondLineFont = Font.system(size: 11, weight: .regular)
    private static let largeListThreshold = 500

    // MARK: - Two-line rows

    /// Playlists only: the tables that have a `playlistID` (Playlists tab, and a playlist
    /// shown on Home).
    private var twoLineLayout: Bool {
        playlistID != nil && playlistTwoLineRows
    }

    private var effectiveRowHeight: CGFloat {
        // Two lines of text need more than the compact row's 28 points.
        twoLineLayout ? max(tableRowSize.rowHeight, 40) : tableRowSize.rowHeight
    }

    private var activeColumnCustomization: Binding<TableColumnCustomization<Track>> {
        guard twoLineLayout else { return $columnCustomization }
        return Binding(
            get: { twoLineColumnCustomization },
            set: { newValue in
                twoLineColumnCustomization = newValue
                if let data = try? JSONEncoder().encode(newValue) {
                    twoLineColumnCustomizationData = data
                }
            }
        )
    }

    /// In two-line rows the Artist column also holds the album and sorts four ways
    /// (see `ArtistAlbumSortState`); the table is shown a placeholder sort for its header.
    private var tableSortOrder: Binding<[KeyPathComparator<Track>]> {
        Binding(
            get: { twoLineLayout ? ArtistAlbumSortState.tableSortOrder(for: sortOrder) : sortOrder },
            set: { newValue in applyHeaderSort(newValue) }
        )
    }

    private func applyHeaderSort(_ newValue: [KeyPathComparator<Track>]) {
        let shown = twoLineLayout ? ArtistAlbumSortState.tableSortOrder(for: sortOrder) : sortOrder
        guard newValue != shown else { return }

        let chosen = twoLineLayout
            ? ArtistAlbumSortState.sortOrder(fromTable: newValue, current: sortOrder)
            : newValue
        guard let primary = chosen.first else { return }

        var previous = isCustomSort ? [] : sortOrder
        // Artist / Album is one column: stepping through its states replaces its own level.
        if twoLineLayout, chosen != newValue, ArtistAlbumSortState(sortOrder: sortOrder) != nil {
            previous = Array(previous.dropFirst())
        }
        sortOrder = TrackSortHistory.adding(primary, after: previous)
    }

    private var artistColumnTitle: String {
        guard twoLineLayout else { return String(localized: "Artist") }
        // Name the field the column is sorted by first.
        let albumFirst = ArtistAlbumSortState(sortOrder: sortOrder)?.isAlbum ?? false
        return albumFirst
            ? String(localized: "Album / Artist")
            : String(localized: "Artist / Album")
    }

    private var artistColumnKey: KeyPath<Track, String> {
        twoLineLayout ? \Track.sortableArtistAlbumColumn : \Track.artist
    }

    /// The rating control under the title exists in two-line rows only.
    private func titleRatingAction(for track: Track) -> ((Int?) -> Void)? {
        guard twoLineLayout else { return nil }
        return { newRating in
            playlistManager.setRating(newRating, for: track)
        }
    }

    @ViewBuilder
    private func artistCell(_ track: Track) -> some View {
        let font = isCurrentTrack(track) ? Self.currentTrackFont : Self.trackFont
        if twoLineLayout {
            VStack(alignment: .leading, spacing: 2) {
                Text(track.displayArtist)
                    .font(font)
                    .lineLimit(1)
                Text(track.displayAlbum)
                    .font(Self.secondLineFont)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(track.displayArtist)
                .font(font)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func durationCell(_ track: Track) -> some View {
        let font = isCurrentTrack(track) ? Self.currentTrackFont : Self.trackFont
        if twoLineLayout {
            VStack(alignment: .leading, spacing: 2) {
                Text(HelperUtils.formattedDuration(track.duration))
                    .font(font)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
                if !track.year.isEmpty, track.year != LibraryFilterType.years.unknownPlaceholder {
                    Text(track.year)
                        .font(Self.secondLineFont)
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(HelperUtils.formattedDuration(track.duration))
                .font(font)
                .foregroundColor(.secondary)
                .monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    var body: some View {
        // The long modifier chain lives in `trackTable`; the selection-follow modifiers are
        // kept out of it because one more modifier there exceeds the type checker's limits.
        trackTable
            .background(TableScrollHelper(
                trigger: scrollToSelectionToken,
                isAnimated: animatesScrollToSelection
            ))
            .background(FixedRowHeightHelper(
                isEnabled: effectiveGrouping == .none && sortedTracks.count > Self.largeListThreshold,
                layoutHeight: effectiveRowHeight
            ))
            .background(positionKeeper)
            // Edit > Delete. The keys themselves are taken by the handler below.
            .onDeleteCommand { handleDelete(isCommandPressed: false) }
            .background(DeleteKeyHandler(action: handleDelete))
            .onReceive(NotificationCenter.default.publisher(for: .tracksRemovedFromLibrary)) { notification in
                handleTracksRemoved(notification)
            }
            .modifier(FollowPlaybackTriggers(
                isEnabled: selectionFollowsPlayback,
                rowCount: sortedTracks.count,
                follow: followPlayback,
                advanced: handlePlaybackAdvanced,
                rowsArrived: completePendingReveal
            ))
            .onReceive(NotificationCenter.default.publisher(for: .trackPlayCountUpdated)) { notification in
                handleTrackPlayStatsUpdated(notification)
            }
            .onDisappear {
                // Don't leave this table's selection behind for Cmd+I.
                NotificationCenter.default.post(
                    name: .trackSelectionChanged,
                    object: nil,
                    userInfo: ["tracks": [Track]()]
                )
            }
    }

    private var positionKeeper: TableScrollPositionKeeper {
        TableScrollPositionKeeper(
            playlistID: playlistID,
            rowCount: sortedTracks.count,
            shouldRestore: { !revealsOnAppear },
            isOnScreen: isInActiveTab,
            advanceCount: advanceCount
        )
    }

    // The table's modifiers are split in two, or the type checker gives up on the chain.
    private var observedTable: some View {
        tableView
            .focused($isTableFocused)
            .contextMenu(forSelectionType: Track.ID.self) { selectedIDs in
                let selectedTracks = displayedTracks.filter { selectedIDs.contains($0.id) }
                if !selectedTracks.isEmpty {
                    ForEach(contextMenuItems(selectedTracks, playbackManager), id: \.id) { item in
                        contextMenuItem(item)
                    }
                }
            } primaryAction: { selectedIDs in
                if let trackID = selectedIDs.first,
                   let track = tracks.first(where: { $0.id == trackID }) {
                    handleDoubleTap(on: track)
                }
            }
            .onChange(of: columnCustomization) { _, newValue in
                if hasInitializedCustomization {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.saveColumnCustomization(newValue)
                    }
                }
            }
            .onChange(of: sortOrder) { oldValue, newValue in
                if oldValue != newValue {
                    // Table column header click overrides custom sort
                    if isCustomSort {
                        isCustomSort = false
                    }

                    if let playlistID = playlistID {
                        PlaylistSortManager.shared.setSortOrder(newValue, for: playlistID)
                    }

                    performBackgroundSort(with: newValue, followsSelection: true)

                    if usesGlobalSortOrder {
                        saveSortOrderToUserDefaults(newValue, key: "trackTableSortOrder")

                        NotificationCenter.default.post(
                            name: .trackTableSortChanged,
                            object: nil,
                            userInfo: ["sortOrder": newValue, "fromTable": true]
                        )
                    }
                }
            }
            .onChange(of: tracks) { _, newTracks in
                if !selection.isEmpty { needsSelectionCarryOver = true }
                guard !newTracks.isEmpty else {
                    sortGeneration += 1
                    sortedTracks = []
                    trackFavorites = [:]
                    trackRatings = [:]
                    trackPlayStats = [:]
                    return
                }

                // Re-sync custom sort state for the current playlist
                if let playlistID = playlistID {
                    isCustomSort = PlaylistSortManager.shared.getSortField(for: playlistID) == .custom
                }

                if isCustomSort {
                    sortGeneration += 1
                    sortedTracks = newTracks
                } else {
                    performBackgroundSort(with: sortOrder)
                }

                trackFavorites = Dictionary(uniqueKeysWithValues:
                    newTracks.compactMap { track in
                        guard let trackId = track.trackId else { return nil }
                        return (trackId, track.isFavorite)
                    }
                )
                trackRatings = Dictionary(uniqueKeysWithValues:
                    newTracks.compactMap { track in
                        guard let trackId = track.trackId else { return nil }
                        return (trackId, track.rating ?? 0)
                    }
                )
                trackPlayStats = [:]
            }
            .onChange(of: selection) { oldValue, newValue in
                handleSelectionChange(from: oldValue, to: newValue)
            }
            .onChange(of: sortedTracks) { oldRows, newRows in
                handleRowsChange(from: oldRows, to: newRows)
            }
            .onChange(of: fallbackSortOrder) {
                rebuildArtistTrackSections()
            }
            .onChange(of: artistAlbumGroupSortField) {
                rebuildArtistTrackSections()
            }
            .onChange(of: artistAlbumGroupsAscending) {
                rebuildArtistTrackSections()
            }
            .onAppear(perform: handleAppear)
    }

    private var trackTable: some View {
        observedTable
            .onReceive(NotificationCenter.default.publisher(for: .playEntityTracks)) { notification in
                handlePlayEntityNotification(notification)
            }
            .onReceive(NotificationCenter.default.publisher(for: .playPlaylistTracks)) { notification in
                handlePlayPlaylistNotification(notification)
            }
            .onReceive(NotificationCenter.default.publisher(for: .playVisibleTrackTable)) { notification in
                handlePlayVisibleTracksNotification(notification)
            }
            .onReceive(NotificationCenter.default.publisher(for: .trackTableSortChanged)) { notification in
                handleSortChangedNotification(notification)
            }
            .onReceive(NotificationCenter.default.publisher(for: .trackTableRowSizeChanged)) { notification in
                handleRowSizeChangedNotification(notification)
            }
            .onReceive(NotificationCenter.default.publisher(for: .trackFavoriteStatusChanged)) { notification in
                handleTrackFavoriteStatusChanged(notification)
            }
            .onReceive(NotificationCenter.default.publisher(for: .trackRatingChanged)) { notification in
                handleTrackRatingChanged(notification)
            }
            .onReceive(NotificationCenter.default.publisher(for: .tracksReplaced)) { notification in
                handleTracksReplaced(notification)
            }
            .onReceive(NotificationCenter.default.publisher(for: .createPlaylistFromSelection)) { _ in
                if isInActiveTab, !selection.isEmpty {
                    let selectedTracks = displayedTracks.filter { selection.contains($0.id) }
                    if !selectedTracks.isEmpty {
                        playlistManager.showCreatePlaylistModal(with: selectedTracks)
                    }
                }
            }
    }
    
    /// The Path column's lookup, only built while that column is shown, so that nothing is
    /// computed for it otherwise.
    private var folderPathLookup: FolderPathLookup? {
        guard activeColumnCustomization.wrappedValue[visibility: "folderPath"] == .visible else { return nil }
        return FolderPathLookup(folders: AppCoordinator.shared?.libraryManager.folders ?? [])
    }

    @ViewBuilder
    private var tableView: some View {
        let pathLookup = folderPathLookup
        Table(
            of: Track.self,
            selection: $selection,
            sortOrder: tableSortOrder,
            columnCustomization: activeColumnCustomization
        ) {
            Group {
                // Track Number
                TableColumn("#", value: \.sortableTrackNumber) { track in
                    Text(track.trackNumber.map(String.init) ?? "")
                        .font(isCurrentTrack(track) ? Self.currentTrackFont : Self.trackFont)
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .width(min: 20)
                .customizationID("trackNumber")
                .defaultVisibility(.hidden)
                
                // Favorite
                TableColumn("\u{2665}\u{FE0E}", value: \.sortableIsFavorite) { track in
                    FavoriteButtonCell(
                        track: track,
                        isFavorite: isFavorite(track)
                    )
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .width(15)
                .customizationID("favorite")
                .defaultVisibility(.hidden)

                // Rating
                TableColumn("Rating", value: \.sortableRating) { track in
                    RatingStarsCell(rating: displayedRating(track)) { newRating in
                        playlistManager.setRating(newRating, for: track)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .width(min: 70, ideal: 80)
                .customizationID("rating")
                .defaultVisibility(.hidden)
                
                // Disc Number
                TableColumn("Disc", value: \.sortableDiscNumber) { track in
                    Text(track.discNumber.map(String.init) ?? "")
                        .font(isCurrentTrack(track) ? Self.currentTrackFont : Self.trackFont)
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .width(min: 20)
                .customizationID("discNumber")
                .defaultVisibility(.hidden)
            }
            
            Group {
                // Title
                TableColumn("Title", value: \.title) { track in
                    TrackTitleCell(
                        tableRowSize: tableRowSize,
                        track: track,
                        isCurrentTrack: isCurrentTrack(track),
                        isPlaying: isPlaying(track),
                        isSelected: selection.contains(track.id),
                        handlePlayTrack: handlePlayTrack,
                        handleTogglePlayPause: { playbackManager.togglePlayPause() },
                        rating: displayedRating(track),
                        onRate: titleRatingAction(for: track)
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .width(min: 200)
                .customizationID("title")
                .defaultVisibility(.visible)
                
                // Artist
                TableColumn(artistColumnTitle, value: artistColumnKey) { track in
                    artistCell(track)
                }
                .width(min: 100)
                .customizationID("artist")
                .defaultVisibility(.visible)
                
                // Album Artist
                TableColumn("Album Artist", value: \.sortableAlbumArtist) { track in
                    Text(track.albumArtist ?? "")
                        .font(isCurrentTrack(track) ? Self.currentTrackFont : Self.trackFont)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .width(min: 100)
                .customizationID("albumArtist")
                .defaultVisibility(.hidden)

                // Album
                TableColumn("Album", value: \.album) { track in
                    Text(track.displayAlbum)
                        .font(isCurrentTrack(track) ? Self.currentTrackFont : Self.trackFont)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .width(min: 100)
                .customizationID("album")
                .defaultVisibility(twoLineLayout ? .hidden : .visible)
                
                // Genre
                TableColumn("Genre", value: \.genre) { track in
                    Text(track.displayGenre)
                        .font(isCurrentTrack(track) ? Self.currentTrackFont : Self.trackFont)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .width(min: 80)
                .customizationID("genre")
                .defaultVisibility(.hidden)
                
                // Year
                TableColumn("Year", value: \.year) { track in
                    Text(track.displayYear)
                        .font(isCurrentTrack(track) ? Self.currentTrackFont : Self.trackFont)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .width(min: 40)
                .customizationID("year")
                .defaultVisibility(twoLineLayout ? .hidden : .visible)
                
                // Composer
                TableColumn("Composer", value: \.tableComposer) { track in
                    Text(track.tableComposer)
                        .font(isCurrentTrack(track) ? Self.currentTrackFont : Self.trackFont)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .width(min: 100)
                .customizationID("composer")
                .defaultVisibility(.hidden)
            }
            
            Group {
                // Folder (the file's path without the file name)
                TableColumn("Path", value: \.folderPath) { track in
                    Text(pathLookup?.display(directory: track.folderPath, folderId: track.folderId) ?? AttributedString())
                        .font(isCurrentTrack(track) ? Self.currentTrackFont : Self.trackFont)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .width(min: 200)
                .customizationID("folderPath")
                .defaultVisibility(.hidden)

                // Filename
                TableColumn("Filename", value: \.filename) { track in
                    Text(track.filename)
                        .font(isCurrentTrack(track) ? Self.currentTrackFont : Self.trackFont)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .width(min: 200)
                .customizationID("filename")
                .defaultVisibility(.hidden)
                
                // Date Added
                TableColumn("Date Added", value: \.sortableDateAdded) { track in
                    Text(track.dateAdded.map(formatDate) ?? "")
                        .font(isCurrentTrack(track) ? Self.currentTrackFont : Self.trackFont)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .width(min: 100)
                .customizationID("dateAdded")
                .defaultVisibility(.hidden)

                // Last Played
                TableColumn("Last Played", value: \.sortableLastPlayedDate) { track in
                    Text(displayedLastPlayed(track).map(formatLastPlayed) ?? "")
                        .font(isCurrentTrack(track) ? Self.currentTrackFont : Self.trackFont)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .width(min: 100)
                .customizationID("lastPlayedDate")
                .defaultVisibility(.hidden)

                // Play Count
                TableColumn("Plays", value: \.playCount) { track in
                    Text(displayedPlayCount(track) > 0 ? String(displayedPlayCount(track)) : "")
                        .font(isCurrentTrack(track) ? Self.currentTrackFont : Self.trackFont)
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .width(min: 40)
                .customizationID("playCount")
                .defaultVisibility(.hidden)
                
                // Duration
                TableColumn("Duration", value: \.duration) { track in
                    durationCell(track)
                }
                .width(min: 40)
                .customizationID("duration")
                .defaultVisibility(.visible)
            }
        } rows: {
            if effectiveGrouping == .albumAndDisc {
                ForEach(artistTrackSections) { section in
                    Section {
                        ForEach(section.tracks) { track in
                            TableRow(track)
                        }
                    } header: {
                        VStack(alignment: .leading, spacing: 6) {
                            if let albumName = section.albumName,
                               let albumTracks = section.albumTracks {
                                HStack(spacing: 6) {
                                    Button {
                                        playAlbum(albumTracks)
                                    } label: {
                                        Image(systemName: "play.circle")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(.tint)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Play \(albumName)")
                                    .accessibilityLabel("Play \(albumName)")

                                    Text(albumName)
                                        .font(.system(size: 14, weight: .semibold))
                                }
                            }
                            if let discNumber = section.discNumber {
                                Text("Disc \(discNumber)")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else if showsDiscGroups {
                ForEach(discGroups) { group in
                    Section {
                        ForEach(group.tracks) { track in
                            TableRow(track)
                        }
                    } header: {
                        Text("Disc \(group.number)")
                            .font(.system(size: 14, weight: .semibold))
                    }
                }
            } else {
                ForEach(sortedTracks) { track in
                    TableRow(track)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, effectiveRowHeight)
        .overlay {
            // A long list is still being sorted.
            if sortedTracks.isEmpty && !tracks.isEmpty {
                ProgressView()
            }
        }
    }

    private var showsDiscGroups: Bool {
        effectiveGrouping == .disc && discGroups.count > 1
    }

    private var discGroups: [DiscGroup] {
        Dictionary(grouping: sortedTracks, by: \.normalizedDiscNumber)
            .map { DiscGroup(number: $0.key, tracks: $0.value) }
            .sorted { isDiscSortDescending ? $0.number > $1.number : $0.number < $1.number }
    }

    private var displayedTracks: [Track] {
        if effectiveGrouping == .albumAndDisc {
            return artistTrackSections.flatMap(\.tracks)
        }
        return showsDiscGroups ? discGroups.flatMap(\.tracks) : sortedTracks
    }

    private var effectiveGrouping: TrackGrouping {
        if grouping == .albumAndDisc && !groupsArtistTracksByAlbum {
            return .none
        }
        return grouping
    }

    private var isDiscSortDescending: Bool {
        TrackSortField.detect(from: sortOrder) == .discNumber
            && !TrackSortField.isAscending(from: sortOrder)
    }
    
    // MARK: - Helper Methods
    
    private func handleAppear() {
        revealsOnAppear = playlistID != nil && playlistManager.pendingRevealPlaylistID == playlistID
        initializeSortedTracks()
        rebuildArtistTrackSections()
        hasInitializedCustomization = true
    }

    private func handleRowsChange(from oldRows: [Track], to newRows: [Track]) {
        if needsSelectionCarryOver {
            needsSelectionCarryOver = false
            carrySelectionOver(from: oldRows, to: newRows)
        }
        if oldRows.isEmpty {
            restoreSelection(in: newRows)
        }
        rebuildArtistTrackSections()
    }

    private func initializeSortedTracks() {
        // Check for custom sort on playlists (position-based order from DB)
        if let playlistID = playlistID,
           PlaylistSortManager.shared.getSortField(for: playlistID) == .custom {
            isCustomSort = true
            sortedTracks = tracks
            return
        }

        // Entities and playlists keep their own sort order; other tables follow the global one.
        var order = sortOrder
        if usesGlobalSortOrder && entityID == nil && playlistID == nil {
            order = TrackSortPreferences.loadGlobal()
            sortOrder = order
        }

        // Sorting a long list takes long enough to stall the UI.
        if tracks.count > Self.largeListThreshold {
            isCustomSort = false
            performBackgroundSort(with: order)
        } else {
            sortedTracks = tracks.sorted(using: order)
        }
    }
    
    private func handlePlayTrack(_ track: Track) {
        playlistManager.playTrack(track, fromTracks: displayedTracks)
        
        if let playlistID = playlistID,
           let playlist = playlistManager.playlists.first(where: { $0.id == playlistID }) {
            playlistManager.currentPlaylist = playlist
            playlistManager.currentQueueSource = .playlist
        } else {
            playlistManager.currentQueueSource = queueSource
        }
    }

    // MARK: - Sorting Helpers
    
    private func performBackgroundSort(
        with newSortOrder: [KeyPathComparator<Track>],
        followsSelection: Bool = false
    ) {
        sortGeneration += 1
        let generation = sortGeneration

        if isCustomSort {
            sortedTracks = tracks
            if followsSelection { scrollToSelection() }
            return
        }

        let initialTracks = tracks

        Task.detached(priority: .userInitiated) {
            let sorted = initialTracks.sorted(using: newSortOrder)
            await MainActor.run {
                guard generation == self.sortGeneration else { return }
                self.sortedTracks = sorted
                if followsSelection { self.scrollToSelection() }
            }
        }
    }

    /// Keeps the selected row on screen after a re-sort has moved it.
    private func scrollToSelection() {
        guard !selection.isEmpty else { return }
        animatesScrollToSelection = false
        scrollToSelectionToken += 1
    }

    private func saveSortOrderToUserDefaults(_ sortOrder: [KeyPathComparator<Track>], key: String = "trackTableSortOrder") {
        TrackSortPreferences.save(sortOrder, key: key)
    }
    
    // MARK: - Column Customization Persistence

    private func saveColumnCustomization(_ newValue: TableColumnCustomization<Track>) {
        do {
            let data = try JSONEncoder().encode(newValue)
            columnCustomizationData = data
        } catch {
            Logger.warning("Failed to encode TableColumnCustomization: \(error)")
        }
    }
    
    // MARK: - Notification Handlers
        
    private func handlePlayEntityNotification(_ notification: Notification) {
        guard !sortedTracks.isEmpty,
              let notificationEntityId = notification.userInfo?["entityId"] as? String,
              entityID?.uuidString == notificationEntityId else { return }
        
        let shuffle = notification.userInfo?["shuffle"] as? Bool ?? false
        playlistManager.isShuffleEnabled = shuffle
        
        var tracksForPlayback = displayedTracks
        if shuffle {
            tracksForPlayback.shuffle()
        }
        
        if let firstTrack = tracksForPlayback.first {
            playlistManager.playTrack(firstTrack, fromTracks: tracksForPlayback)
            playlistManager.currentQueueSource = queueSource
        }
    }
    
    private func handlePlayPlaylistNotification(_ notification: Notification) {
        guard let notificationPlaylistID = notification.userInfo?["playlistID"] as? UUID,
              notificationPlaylistID == playlistID,
              !sortedTracks.isEmpty,
              let playlist = playlistManager.playlists.first(where: { $0.id == playlistID }) else { return }
        
        let shuffle = notification.userInfo?["shuffle"] as? Bool ?? false
        playlistManager.isShuffleEnabled = shuffle
        
        var tracksForPlayback = sortedTracks
        if shuffle {
            tracksForPlayback.shuffle()
        }
        
        if let firstTrack = tracksForPlayback.first {
            playlistManager.playTrack(firstTrack, fromTracks: tracksForPlayback)
            playlistManager.currentPlaylist = playlist
            playlistManager.currentQueueSource = .playlist
        }
    }

    private func handleSortChangedNotification(_ notification: Notification) {
        guard usesGlobalSortOrder || playlistID != nil else { return }

        // Handle custom sort flag from dropdown
        if let customSort = notification.userInfo?["isCustomSort"] as? Bool {
            isCustomSort = customSort
            if customSort {
                sortGeneration += 1
                sortedTracks = tracks
                scrollToSelection()
                return
            }
        }

        if let newSortOrder = notification.userInfo?["sortOrder"] as? [KeyPathComparator<Track>] {
            sortOrder = newSortOrder

            if let userDefaultsKey = notification.userInfo?["userDefaultsKey"] as? String {
                saveSortOrderToUserDefaults(newSortOrder, key: userDefaultsKey)
            } else {
                saveSortOrderToUserDefaults(newSortOrder)
            }
        }
    }

    private func handleRowSizeChangedNotification(_ notification: Notification) {
        if let newRowSize = notification.userInfo?["rowSize"] as? TableRowSize {
            tableRowSize = newRowSize
        }
    }
    
    private func handleTrackFavoriteStatusChanged(_ notification: Notification) {
        guard let updatedTrack = notification.userInfo?["track"] as? Track,
              let trackId = updatedTrack.trackId else { return }
        
        trackFavorites[trackId] = updatedTrack.isFavorite
        
        guard let index = sortedTracks.firstIndex(where: { $0.trackId == trackId }) else { return }
        sortGeneration += 1
        
        // Check if we're sorted by favorites
        let isSortedByFavorites = !isCustomSort && TrackSortHistory.uses(.favorite, in: sortOrder)
        
        if isSortedByFavorites {
            // Create new array to ensure SwiftUI Table updates as
            // in-place mutation + sort doesn't trigger proper view refresh on macOS 14/15
            var updatedTracks = sortedTracks
            updatedTracks[index].isFavorite = updatedTrack.isFavorite
            sortedTracks = updatedTracks.sorted(using: sortOrder)
        } else {
            sortedTracks[index].isFavorite = updatedTrack.isFavorite
        }
        rebuildArtistTrackSections()
    }
}

private extension TrackTableView {
    /// Tracks were swapped for updated copies (a tag edit): show them right away, in place,
    /// and carry the selection over to their new identities. The re-sort that follows
    /// the change of `tracks` then puts them where they belong.
    func handleTracksReplaced(_ notification: Notification) {
        guard let replacements = notification.userInfo?["tracks"] as? [Track],
              let identityMap = notification.userInfo?["identityMap"] as? [UUID: UUID] else { return }

        let newById = Dictionary(replacements.compactMap { track in track.trackId.map { ($0, track) } }) { _, last in last }
        var updated = sortedTracks
        var didChange = false
        for index in updated.indices {
            guard let trackId = updated[index].trackId, let new = newById[trackId] else { continue }
            updated[index] = new
            didChange = true
        }
        if didChange {
            sortedTracks = updated
            rebuildArtistTrackSections()
        }

        let carried = Set(selection.map { identityMap[$0] ?? $0 })
        if carried != selection {
            selectionChangeIsFromPlayback = true
            selection = carried
        }
    }

    /// Removes the selection from an editable playlist. Elsewhere, or with ⌘, asks to
    /// delete it from the library.
    func handleDelete(isCommandPressed: Bool) {
        let selected = displayedTracks.filter { selection.contains($0.id) }
        guard isInActiveTab, !selected.isEmpty else { return }

        if !isCommandPressed,
           let playlist = playlistManager.playlists.first(where: { $0.id == playlistID }),
           playlist.type == .regular, playlist.isContentEditable {
            PlaylistRemoval.request(selected, from: playlist, using: playlistManager)
        } else {
            TrackDeletion.request(selected)
        }
    }

    func handleTracksRemoved(_ notification: Notification) {
        guard let ids = notification.userInfo?["trackIds"] as? Set<Int64> else { return }
        let removedRows = Set(sortedTracks.filter { $0.trackId.map(ids.contains) ?? false }.map(\.id))
        guard !removedRows.isEmpty else { return }
        // Invalidates a background sort still holding the old rows.
        sortGeneration += 1
        sortedTracks.removeAll { removedRows.contains($0.id) }
        if !selection.isDisjoint(with: removedRows) {
            selectionChangeIsFromPlayback = true
            selection.subtract(removedRows)
        }
        rebuildArtistTrackSections()
    }

    /// A finished play changed the track's play count and last-played date; the rows are
    /// copies made before it, so patch them to match the database.
    func handleTrackPlayStatsUpdated(_ notification: Notification) {
        guard let trackId = notification.userInfo?["trackId"] as? Int64,
              let playCount = notification.userInfo?["playCount"] as? Int,
              sortedTracks.contains(where: { $0.trackId == trackId }) else { return }
        let lastPlayed = notification.userInfo?["lastPlayed"] as? Date

        // Rows keep their identity: replacing it makes the Table remove and insert the row.
        // The cells redraw because they read `trackPlayStats`.
        trackPlayStats[trackId] = (playCount, lastPlayed)
        let patched = sortedTracks.map { track -> Track in
            guard track.trackId == trackId else { return track }
            var copy = track
            copy.playCount = playCount
            copy.lastPlayedDate = lastPlayed ?? track.lastPlayedDate
            return copy
        }

        sortGeneration += 1
        let isSortedByPlayStats = TrackSortHistory.uses(.playCount, in: sortOrder)
            || TrackSortHistory.uses(.lastPlayedDate, in: sortOrder)
        if !isCustomSort && isSortedByPlayStats {
            sortedTracks = patched.sorted(using: sortOrder)
        } else {
            sortedTracks = patched
        }
        rebuildArtistTrackSections()
    }

    func handleTrackRatingChanged(_ notification: Notification) {
        guard let updatedTrack = notification.userInfo?["track"] as? Track,
              let trackId = updatedTrack.trackId,
              let index = sortedTracks.firstIndex(where: { $0.trackId == trackId }) else { return }

        trackRatings[trackId] = updatedTrack.rating ?? 0
        sortGeneration += 1

        if !isCustomSort && TrackSortHistory.uses(.rating, in: sortOrder) {
            // New array so the Table refreshes after the re-sort (see the favorites handler).
            var updatedTracks = sortedTracks
            updatedTracks[index].rating = updatedTrack.rating
            sortedTracks = updatedTracks.sorted(using: sortOrder)
        } else {
            sortedTracks[index].rating = updatedTrack.rating
        }
        rebuildArtistTrackSections()
    }

    func rebuildArtistTrackSections() {
        artistGroupingGeneration += 1
        let generation = artistGroupingGeneration

        guard grouping == .albumAndDisc else {
            artistTrackSections = []
            return
        }

        let tracks = sortedTracks
        let usesDefaultOrdering = sortOrder == Track.artistSortOrder
        let fallbackSortOrder = fallbackSortOrder
        let albumSortField = artistAlbumGroupSortField
        let albumsAscending = artistAlbumGroupsAscending
        let discsAscending = !isDiscSortDescending

        Task.detached(priority: .userInitiated) {
            let groups = ArtistTrackGrouper.groups(
                from: tracks,
                usesDefaultOrdering: usesDefaultOrdering,
                fallbackSortOrder: fallbackSortOrder,
                albumSortField: albumSortField,
                albumsAscending: albumsAscending,
                discsAscending: discsAscending
            )
            let sections = ArtistTrackGrouper.sections(from: groups)
            await MainActor.run {
                guard generation == self.artistGroupingGeneration else { return }
                self.artistTrackSections = sections
            }
        }
    }

    @ViewBuilder
    func contextMenuItem(_ item: ContextMenuItem) -> some View {
        ContextMenuItemView(item: item)
    }

    func handlePlayVisibleTracksNotification(_ notification: Notification) {
        guard let targetID = notification.userInfo?["targetID"] as? UUID,
              targetID == playbackTargetID,
              let firstTrack = displayedTracks.first else { return }
        playlistManager.isShuffleEnabled = false
        playlistManager.currentQueueSource = queueSource
        playlistManager.playTrack(firstTrack, fromTracks: displayedTracks)
    }

    func handleDoubleTap(on track: Track) {
        if isCurrentTrack(track) {
            playbackManager.togglePlayPause()
        } else {
            handlePlayTrack(track)
        }
    }

    static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    func formatDate(_ date: Date) -> String {
        Self.dateFormatter.string(from: date)
    }

    static let lastPlayedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    func formatLastPlayed(_ date: Date) -> String {
        Self.lastPlayedFormatter.string(from: date)
    }

    func playAlbum(_ albumTracks: [Track]) {
        guard let firstTrack = albumTracks.first else { return }
        playlistManager.isShuffleEnabled = false
        playlistManager.currentQueueSource = queueSource
        playlistManager.playTrack(firstTrack, fromTracks: albumTracks)
    }

    private func handleSelectionChange(from oldValue: Set<Track.ID>, to newValue: Set<Track.ID>) {
        guard oldValue != newValue else { return }
        let fromPlayback = selectionChangeIsFromPlayback
        selectionChangeIsFromPlayback = false
        let isRestore = selectionChangeIsRestore
        selectionChangeIsRestore = false
        // A hidden table must not replace what the one on screen has selected.
        if isInActiveTab {
            postSelectionChanged(isRestore: isRestore)
        }
        guard !newValue.isEmpty, !fromPlayback else { return }
        isTableFocused = true
    }

    /// A reload (e.g. a smart playlist re-querying after a play) hands the table fresh copies
    /// of the same tracks, each with a new row identity. Re-point any selected row that no
    /// longer exists at its replacement (matched by database id) so the selection survives;
    /// rows that are really gone are dropped.
    private func carrySelectionOver(from oldRows: [Track], to newRows: [Track]) {
        guard !selection.isEmpty else { return }
        // Only the selected rows are looked up; no map of the whole list is built.
        let wanted = oldRows.compactMap { row -> Int64? in
            selection.contains(row.id) ? row.trackId : nil
        }
        let newIDs: Set<Track.ID> = Set(newRows.lazy.filter { row in
            selection.contains(row.id)
        }.map(\.id))
        guard newIDs.count < selection.count else { return }

        var carried = newIDs
        let wantedSet = Set(wanted)
        if !wantedSet.isEmpty {
            for row in newRows {
                if let trackId = row.trackId, wantedSet.contains(trackId) {
                    carried.insert(row.id)
                }
            }
        }
        if carried != selection {
            selectionChangeIsFromPlayback = true
            selection = carried
        }
    }

    private func postSelectionChanged(isRestore: Bool) {
        let selected = sortedTracks.filter { selection.contains($0.id) }
        NotificationCenter.default.post(
            name: .trackSelectionChanged,
            object: nil,
            userInfo: ["tracks": selected, "isRestore": isRestore]
        )
        if let playlistID {
            TablePositionMemory.selections[playlistID] = Set(selected.compactMap(\.trackId))
        }
    }

    /// Selects again what was selected when this playlist was last on screen.
    private func restoreSelection(in rows: [Track]) {
        // Not when the table was opened to show the playing track.
        guard !revealsOnAppear, selection.isEmpty,
              let playlistID, let saved = TablePositionMemory.selections[playlistID]
        else { return }

        let restored = Set(rows.filter { $0.trackId.map(saved.contains) ?? false }.map(\.id))
        guard !restored.isEmpty else { return }
        selectionChangeIsFromPlayback = true
        selectionChangeIsRestore = true
        selection = restored
    }

    /// "Selection follows playback": select the playing track when it is in this view.
    /// `once` is the explicit one-off action: it works with the setting off, and scrolls to
    /// the row even when it is already selected.
    private func followPlayback(once: Bool) {
        guard once || selectionFollowsPlayback,
              let match = sortedTracks.first(where: { isCurrentTrack($0) })
        else { return }

        if selection != [match.id] {
            selectionChangeIsFromPlayback = true
            selection = [match.id]
        } else if !once {
            return
        }
        animatesScrollToSelection = true
        scrollToSelectionToken += 1
    }

    /// With "Selection follows playback" on, the list on screen selects the new track, or
    /// nothing if it doesn't have it. A hidden list drops its selection.
    private func handlePlaybackAdvanced() {
        guard selectionFollowsPlayback else { return }
        advanceCount += 1
        let match = isInActiveTab ? sortedTracks.first(where: { isCurrentTrack($0) }) : nil

        if match != nil {
            followPlayback(once: false)
        } else if !selection.isEmpty {
            selectionChangeIsFromPlayback = true
            selection = []
        }
        // Also when the selection was already on the new track.
        if isInActiveTab, let playlistID {
            TablePositionMemory.selections[playlistID] = Set([match?.trackId].compactMap { $0 })
        }
    }

    /// Selects the playing track if this table was just opened to show it.
    private func completePendingReveal() {
        guard let playlistID, playlistManager.pendingRevealPlaylistID == playlistID else { return }
        playlistManager.pendingRevealPlaylistID = nil
        // Let the new table lay out first, so that it can be scrolled.
        DispatchQueue.main.async {
            followPlayback(once: true)
        }
    }

    func isCurrentTrack(_ track: Track) -> Bool {
        guard let currentTrack = playbackManager.currentTrack else { return false }
        if let currentId = currentTrack.trackId, let trackId = track.trackId {
            return currentId == trackId
        }
        return currentTrack.url.path == track.url.path
    }

    func isPlaying(_ track: Track) -> Bool {
        isCurrentTrack(track) && playbackManager.isPlaying
    }

    func isFavorite(_ track: Track) -> Bool {
        guard let trackId = track.trackId else { return track.isFavorite }
        return trackFavorites[trackId] ?? track.isFavorite
    }

    func displayedPlayCount(_ track: Track) -> Int {
        track.trackId.flatMap { trackPlayStats[$0]?.playCount } ?? track.playCount
    }

    func displayedLastPlayed(_ track: Track) -> Date? {
        track.trackId.flatMap { trackPlayStats[$0]?.lastPlayed } ?? track.lastPlayedDate
    }

    func displayedRating(_ track: Track) -> Int? {
        guard let trackId = track.trackId, let rating = trackRatings[trackId] else { return track.rating }
        return rating > 0 ? rating : nil
    }
}

// MARK: - Follow Playback

/// Everything that makes a table select the playing track.
private struct FollowPlaybackTriggers: ViewModifier {
    let isEnabled: Bool
    let rowCount: Int
    let follow: (_ once: Bool) -> Void
    let advanced: () -> Void
    let rowsArrived: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .playbackAdvanced)) { _ in
                advanced()
            }
            .onChange(of: isEnabled) { _, enabled in
                if enabled { follow(false) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .selectPlayingTrack)) { _ in
                follow(true)
            }
            .onChange(of: rowCount, initial: true) { _, count in
                if count > 0 { rowsArrived() }
            }
    }
}

// MARK: - Track Artwork Cache

final class TrackArtworkCache: @unchecked Sendable {
    static let shared = TrackArtworkCache()
    private let cache = NSCache<NSString, NSImage>()
    private let loadQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
        queue.qualityOfService = .utility
        return queue
    }()

    private static let pixelSize = Int(ViewDefaults.listArtworkSize * 2)
    private static let bytesPerImage = pixelSize * pixelSize * 4

    /// Covers added since rows were loaded. Lists hold copies of their tracks, so a row
    /// without artwork looks its new cover up here, whichever list it belongs to.
    private var addedCovers: [Int64: ArtworkReference] = [:]
    private let addedCoversLock = NSLock()

    func addCovers(_ covers: [Int64: ArtworkReference]) {
        addedCoversLock.withLock { addedCovers.merge(covers) { _, new in new } }
    }

    private func withAddedCover(_ track: Track) -> Track {
        guard !track.hasArtwork, let id = track.trackId,
              let reference = addedCoversLock.withLock({ addedCovers[id] }) else { return track }
        var covered = track
        covered.artworkReference = reference
        return covered
    }

    init() {
        cache.countLimit = 500
        cache.totalCostLimit = 32 * 1024 * 1024
    }

    func artworkIdentity(for track: Track) -> String {
        let track = withAddedCover(track)
        // One cache entry per stored cover, however many tracks use it.
        if let reference = track.artworkReference {
            return "\(reference.identity)-trackCell"
        }
        let trackIdentity = track.trackId?.description ?? track.url.path
        let fingerprint = track.artworkFingerprint ?? "none"
        return "\(trackIdentity)-\(fingerprint)-trackCell"
    }

    private func cacheKey(for track: Track) -> NSString {
        artworkIdentity(for: track) as NSString
    }

    func getCachedImage(for track: Track) -> NSImage? {
        cache.object(forKey: cacheKey(for: track))
    }

    func loadImage(for track: Track) async -> NSImage? {
        let track = withAddedCover(track)
        let key = cacheKey(for: track)

        if let cached = cache.object(forKey: key) {
            return cached
        }

        return await loadQueue.renderArtwork { [self] in
            // Re-check cache — another operation may have loaded it while queued
            if let cached = cache.object(forKey: key) {
                return cached
            }

            // Decode with NSImage(data:) and resize via CGContext to avoid
            // CGImageSource errors under concurrent load from rapid scrolling
            guard let data = track.loadArtworkData(),
                  let nsImage = NSImage(data: data),
                  let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return nil
            }

            let size = Int(ViewDefaults.listArtworkSize * 2)
            guard let context = CGContext(
                data: nil,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return nil }

            context.interpolationQuality = .high
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

            guard let resizedCG = context.makeImage() else { return nil }

            let result = NSImage(cgImage: resizedCG, size: NSSize(width: size, height: size))
            cache.setObject(result, forKey: key, cost: Self.bytesPerImage)
            return result
        }
    }
}

// MARK: - Title Cell with Artwork & Playback Controls

private struct TrackTitleCell: View {
    let tableRowSize: TableRowSize
    let track: Track
    let isCurrentTrack: Bool
    let isPlaying: Bool
    let isSelected: Bool
    let handlePlayTrack: (Track) -> Void
    let handleTogglePlayPause: () -> Void
    /// Two-line rows only: the star rating shown under the title (`onRate` nil = hidden).
    var rating: Int?
    var onRate: ((Int?) -> Void)?

    @State private var coverRevision = 0
    @State private var artworkImage: NSImage?

    var body: some View {
        HStack(spacing: 8) {
            if tableRowSize == .expanded {
                ZStack {
                    if let image = artworkImage {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: ViewDefaults.listArtworkSize, height: ViewDefaults.listArtworkSize)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    } else {
                        MissingArtworkPlaceholder(.elsewhere) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.gray.opacity(0.2))
                                .overlay(
                                    Image(systemName: Icons.musicNote)
                                        .font(.system(size: 18))
                                        .foregroundColor(.secondary)
                                )
                        }
                        .frame(width: ViewDefaults.listArtworkSize, height: ViewDefaults.listArtworkSize)
                    }

                    if isCurrentTrack || isSelected {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.black.opacity(0.5))
                            .frame(width: ViewDefaults.listArtworkSize, height: ViewDefaults.listArtworkSize)

                        Button(action: handleButtonAction) {
                            Image(systemName: buttonIcon)
                                .font(.system(size: 20))
                                .foregroundColor(.white)
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(width: ViewDefaults.listArtworkSize, height: ViewDefaults.listArtworkSize)
                .animation(.none, value: isSelected)
            } else if tableRowSize == .compact {
                ZStack {
                    Image(systemName: Icons.playFill)
                        .font(.system(size: 14))
                        .foregroundColor(.clear)
                        .frame(width: 20, height: 20)

                    if isSelected || isCurrentTrack {
                        Button(action: handleButtonAction) {
                            Image(systemName: buttonIcon)
                                .font(.system(size: 14))
                                .foregroundColor(.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .animation(.none, value: isSelected)
            }

            // Title text, with the rating beneath it in two-line rows
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.system(size: 13, weight: isCurrentTrack ? .bold : .regular))
                    .lineLimit(1)
                    .animation(.none, value: isSelected)

                if let onRate {
                    RatingStarsCell(rating: rating, onSet: onRate)
                }
            }

            Spacer()
        }
        .onReceive(NotificationCenter.default.publisher(for: .trackCoversAdded)) { notification in
            guard let ids = notification.object as? Set<Int64>,
                  let id = track.trackId, ids.contains(id) else { return }
            coverRevision += 1
        }
        .task(id: "\(TrackArtworkCache.shared.artworkIdentity(for: track))-\(coverRevision)") {
            await loadArtwork()
        }
    }

    // MARK: - Private Helpers

    private func loadArtwork() async {
        // Serve from cache synchronously to avoid flicker on re-render
        if let cached = TrackArtworkCache.shared.getCachedImage(for: track) {
            artworkImage = cached
            return
        }

        artworkImage = nil
        let image = await TrackArtworkCache.shared.loadImage(for: track)

        if !Task.isCancelled {
            artworkImage = image
        }
    }

    private func handleButtonAction() {
        if isCurrentTrack {
            handleTogglePlayPause()
        } else {
            handlePlayTrack(track)
        }
    }

    private var buttonIcon: String {
        if isCurrentTrack && isPlaying {
            return Icons.pauseFill
        } else {
            return Icons.playFill
        }
    }
}

// MARK: - Favorite Button Cell

private struct FavoriteButtonCell: View {
    let track: Track
    let isFavorite: Bool
    
    @EnvironmentObject var playlistManager: PlaylistManager
    
    var body: some View {
        Button(action: {
            playlistManager.toggleFavorite(for: track, currentState: isFavorite)
        }, label: {
            Image(systemName: isFavorite ? Icons.heartFill : Icons.heart)
                .font(.system(size: 13))
                .foregroundColor(isFavorite ? .loved : .secondary)
        })
        .buttonStyle(.plain)
    }
}

// MARK: - Track Extension for Sorting

extension Track {
    static var artistSortOrder: [KeyPathComparator<Track>] {
        [KeyPathComparator(\Track.sortableTrackNumber, order: .forward)]
    }

    static var albumSortOrder: [KeyPathComparator<Track>] {
        [
            KeyPathComparator(\Track.normalizedDiscNumber, order: .forward),
            KeyPathComparator(\Track.sortableTrackNumber, order: .forward)
        ]
    }

    var normalizedDiscNumber: Int {
        max(discNumber ?? 1, 1)
    }

    var sortableTrackNumber: Int {
        trackNumber ?? Int.max
    }
    
    var sortableDiscNumber: Int {
        discNumber ?? Int.max
    }
    
    var sortableDateAdded: Date {
        dateAdded ?? Date.distantPast
    }

    /// An empty composer is shown as empty in the table, not as the "Unknown Composer" placeholder.
    var tableComposer: String {
        composer == LibraryFilterType.composers.unknownPlaceholder ? "" : composer
    }

    var sortableAlbumArtist: String {
        albumArtist ?? ""
    }

    /// The folder the file is in, that is its full path without the file name.
    var folderPath: String {
        (url.path as NSString).deletingLastPathComponent
    }
    
    var sortableIsFavorite: Int {
        isFavorite ? 0 : 1
    }

    /// Unrated tracks sort as 0 stars.
    var sortableRating: Int {
        rating ?? 0
    }
}

/// Row of five clickable stars. Click a star to set that rating; click the star matching
/// the current rating to clear it. Unrated tracks show nothing until the row is hovered.
struct RatingStarsCell: View {
    let rating: Int?
    let onSet: (Int?) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false
    @State private var hoveredStar: Int?

    private var current: Int { rating ?? 0 }

    /// Bright green in light mode (#22C52A, deliberately not pure #00FF00), where yellow
    /// stars wash out on a white background; the usual yellow in dark mode.
    private var filledColor: Color {
        colorScheme == .light ? Color(red: 0.133, green: 0.773, blue: 0.166) : .yellow
    }

    /// Stars to draw as filled: the hover preview while pointing at one, else the rating.
    private var displayed: Int { hoveredStar ?? current }

    var body: some View {
        HStack(spacing: 1) {
            ForEach(1...5, id: \.self) { star in
                Button {
                    onSet(star == current ? nil : star)
                } label: {
                    Image(systemName: star <= displayed ? "star.fill" : "star")
                        .font(.system(size: 10))
                        .foregroundColor(star <= displayed ? filledColor : .secondary.opacity(0.4))
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside {
                        hoveredStar = star
                    } else if hoveredStar == star {
                        hoveredStar = nil
                    }
                }
                .help(star == current
                      ? String(localized: "Clear rating")
                      : String(localized: "\(star) of 5 stars"))
            }
        }
        // Unrated tracks stay visually quiet until hovered; the invisible stars still
        // occupy the row so hovering them reveals the control.
        .opacity(current > 0 || isHovering ? 1 : 0)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }
}

/// Shows a track's folder as "name of the watched folder/path inside it", the name in italics,
/// instead of the path from the root of the filesystem.
private struct FolderPathLookup {
    private struct Root {
        let name: String
        let paths: [String]
    }

    private let rootsById: [Int64: Root]
    /// Longest path first, so that the innermost of nested watched folders is found first.
    private let roots: [Root]

    init(folders: [Folder]) {
        var rootsById: [Int64: Root] = [:]
        var roots: [Root] = []
        for folder in folders {
            var paths = [folder.url.path]
            let standardized = folder.url.standardizedFileURL.path
            if standardized != paths[0] { paths.append(standardized) }
            let root = Root(name: folder.name, paths: paths)
            roots.append(root)
            if let id = folder.id { rootsById[id] = root }
        }
        self.rootsById = rootsById
        self.roots = roots.sorted { ($0.paths.first?.count ?? 0) > ($1.paths.first?.count ?? 0) }
    }

    func display(directory: String, folderId: Int64?) -> AttributedString {
        let root = folderId.flatMap { rootsById[$0] }.flatMap { Self.contains($0, directory) ? $0 : nil }
            ?? roots.first { Self.contains($0, directory) }
        guard let root, let path = root.paths.first(where: { Self.isInside(directory, $0) }) else {
            return AttributedString(directory)
        }

        var name = AttributedString(root.name)
        name.inlinePresentationIntent = .emphasized
        return name + AttributedString(String(directory.dropFirst(path.count)))
    }

    private static func contains(_ root: Root, _ directory: String) -> Bool {
        root.paths.contains { isInside(directory, $0) }
    }

    private static func isInside(_ directory: String, _ root: String) -> Bool {
        directory == root || directory.hasPrefix(root + "/")
    }
}

/// Saved column layouts keep the order the columns had when they were saved, and columns that
/// were added later go at the end. This moves "Album Artist" to just after "Artist" and "Path"
/// to just before "Filename" in a layout saved before those columns had a place, once. The
/// layout is only replaced if SwiftUI can still read the changed data.
enum TrackTableColumnOrderMigration {
    private static let doneKey = "trackTableColumnOrderMigration.albumArtistAndPath"
    private static let dataKeys = ["trackTableColumnCustomizationData", "trackTableTwoLineColumnCustomizationData"]
    private static let idKeys = ["id", "identifier", "columnID", "customizationID"]

    static func runOnce() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        defaults.set(true, forKey: doneKey)

        for key in dataKeys {
            guard let data = defaults.data(forKey: key), !data.isEmpty else { continue }
            if let migrated = migrate(data) {
                defaults.set(migrated, forKey: key)
            } else {
                let preview = String(data: data.prefix(400), encoding: .utf8) ?? "<not text>"
                Logger.info("Column order left as saved for \(key): \(preview)")
            }
        }
    }

    private static func migrate(_ data: Data) -> Data? {
        guard var json = try? JSONSerialization.jsonObject(with: data), reorder(&json),
              let result = try? JSONSerialization.data(withJSONObject: json),
              (try? JSONDecoder().decode(TableColumnCustomization<Track>.self, from: result)) != nil
        else { return nil }
        return result
    }

    /// Finds the list of columns in the saved layout and reorders it; false if there is none.
    private static func reorder(_ node: inout Any) -> Bool {
        if var list = node as? [Any] {
            let ids = list.map(identifier)
            if ids.contains("artist"), ids.contains("album") {
                move("albumArtist", next: "artist", offset: 1, in: &list)
                move("folderPath", next: "filename", offset: 0, in: &list)
                node = list
                return true
            }
            for index in list.indices {
                var element = list[index]
                if reorder(&element) {
                    list[index] = element
                    node = list
                    return true
                }
            }
        } else if var dictionary = node as? [String: Any] {
            for (key, value) in dictionary {
                var child = value
                if reorder(&child) {
                    dictionary[key] = child
                    node = dictionary
                    return true
                }
            }
        }
        return false
    }

    private static func identifier(_ element: Any) -> String? {
        if let string = element as? String { return string }
        guard let dictionary = element as? [String: Any] else { return nil }
        return idKeys.lazy.compactMap { dictionary[$0] as? String }.first
    }

    /// Puts the column next to the anchor column; nothing changes unless both are in the list.
    private static func move(_ id: String, next anchor: String, offset: Int, in list: inout [Any]) {
        guard let from = list.firstIndex(where: { identifier($0) == id }),
              list.contains(where: { identifier($0) == anchor })
        else { return }
        let element = list.remove(at: from)
        guard let anchorIndex = list.firstIndex(where: { identifier($0) == anchor }) else { return }
        list.insert(element, at: anchorIndex + offset)
    }
}
