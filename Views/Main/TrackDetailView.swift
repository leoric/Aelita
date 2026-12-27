import AppKit
import SwiftUI

struct TrackDetailView: View {
    /// The tracks shown. More than one turns the panel into a batch editor.
    let tracks: [Track]
    let onClose: () -> Void
    
    init(track: Track, onClose: @escaping () -> Void) {
        self.tracks = [track]
        self.onClose = onClose
    }
    
    init(tracks: [Track], onClose: @escaping () -> Void) {
        self.tracks = tracks
        self.onClose = onClose
    }
    
    /// The track the artwork and gradient come from.
    private var track: Track { tracks[0] }
    
    @State private var fullTrack: FullTrack?
    @State private var fullTracks: [FullTrack] = []
    /// Kept apart from `fullTrack`, whose equality is by identity only: changing just its
    /// trim would not redraw the panel.
    @State private var trim = TrackTrim()
    @State private var editorGeneration = UUID()
    @State private var isLoading = true
    @State private var gradientColors: [Color] = []
    @State private var gradientTask: Task<Void, Never>?
    @State private var isSettingCover = false
    @State private var fullSizeCoverTask: Task<Void, Never>?

    /// Width of the cover art, in points (doubles on a 2x display).
    private static let artworkWidth: CGFloat = 300
    /// Space left and right of every pane below the cover art; the panes fill the rest of the
    /// panel's width.
    private static let contentMargin: CGFloat = 15

    @AppStorage("useArtworkColors")
    private var useArtworkColors = true

    /// Settings > Appearance > "Show in player next to track": which of loved / star rating
    /// the player bar shows, and so which one the Details list offers.
    @AppStorage("playerRatingDisplay")
    private var playerRatingDisplay: PlayerRatingDisplay = .loved

    @EnvironmentObject var libraryManager: LibraryManager
    @EnvironmentObject var playlistManager: PlaylistManager
    @Environment(\.colorScheme)
    var colorScheme

    var body: some View {
        ZStack {
            // Background gradient layer
            if !gradientColors.isEmpty {
                LinearGradient(
                    colors: gradientColors + [.clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .overlay(FocusStableMaterial())
                .animation(
                    .easeInOut(duration: AnimationDuration.standardDuration),
                    value: gradientColors
                )
                .transition(.opacity)
            }

            if tracks.allSatisfy(\.isExternal) {
                ExternalStripes(tint: gradientColors.first ?? .accentColor)
            }

            VStack(spacing: 0) {
                // Show loading or content based on state
                if let external = tracks.first, tracks.allSatisfy(\.isExternal) {
                    externalTrackSection(external)
                } else if isLoading && fullTrack == nil {
                    // Loading state
                    VStack {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .scaleEffect(0.8)
                        Text("Loading track details...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.top, 8)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let fullTrack = fullTrack {
                    ScrollView {
                        VStack(spacing: 16) {
                            // Album artwork
                            artworkSection(for: artworkTrack(fallback: fullTrack))

                            if fullTracks.count > 1 {
                                selectionSummary
                            } else if !canEditTags {
                                // Editable tracks show these values in the tag fields below.
                                trackInfoSection(for: fullTrack)
                            }

                            if canEditTags {
                                TrackTagEditor(
                                    tracks: tracks,
                                    fullTracks: fullTracks,
                                    durationControl: fullTracks.count <= 1 ? trimControl : nil,
                                    onApplied: reloadAfterEdit
                                )
                                .id(editorGeneration)
                            }

                            if fullTracks.count <= 1 {
                                let statistics = statisticsItems(for: fullTrack)
                                if !statistics.isEmpty {
                                    metadataSection(title: nil, items: statistics)
                                }

                                // Combined Track Information section
                                let items = trackInformationItems(for: fullTrack)
                                if !items.isEmpty {
                                    metadataSection(title: nil, items: items)
                                }

                                // Collapsible File Details section
                                FileDetailsSection(fullTrack: fullTrack)
                            } else {
                                // Loved and rating are the details that apply to a whole
                                // selection; changing them changes every selected track.
                                metadataSection(title: nil, items: engagementItems)
                            }
                        }
                        .padding(.horizontal, Self.contentMargin)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                    }
                } else {
                    VStack(spacing: 16) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 48))
                            .foregroundColor(.secondary)
                        Text("Unable to load track details")
                            .font(.headline)
                        Text("The track information could not be retrieved.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .overlay(alignment: .topLeading) {
            closeButton
        }
        .onAppear {
            if fullTrack == nil {
                loadFullTrack()
            }
            updateGradientColors()
        }
        // Compared by database id: a tag edit swaps a track's list identity without changing
        // which track this is, and the panel must not reload (and flash) for that.
        .onChange(of: tracks.map { $0.trackId.map(String.init) ?? $0.url.path }) { oldIds, newIds in
            if oldIds != newIds {
                isLoading = true
                fullTrack = nil
                fullTracks = []
                loadFullTrack()
                updateGradientColors()
            }
        }
        .onChange(of: colorScheme) {
            updateGradientColors()
        }
        .onChange(of: useArtworkColors) {
            updateGradientColors()
        }
        // The panel holds its own copy of the tracks, so it follows loved changes made
        // here or anywhere else (player, table, menus) through this notification.
        .onReceive(NotificationCenter.default.publisher(for: .trackFavoriteStatusChanged)) { notification in
            guard let updated = notification.userInfo?["track"] as? Track,
                  let trackId = updated.trackId else { return }
            applyLoved(updated.isFavorite, toTrackId: trackId)
        }
        // Likewise for ratings.
        .onReceive(NotificationCenter.default.publisher(for: .trackRatingChanged)) { notification in
            guard let updated = notification.userInfo?["track"] as? Track,
                  let trackId = updated.trackId else { return }
            applyRating(updated.rating, toTrackId: trackId)
        }
        // A tag edit is shown before it is saved: patch the panel's own copies, then rebuild
        // the fields from them.
        .onReceive(NotificationCenter.default.publisher(for: .trackTagsEdited)) { notification in
            guard let edit = notification.userInfo?["edit"] as? TagEdit,
                  let trackIds = notification.userInfo?["trackIds"] as? [Int64] else { return }
            applyTagEdit(edit, toTrackIds: Set(trackIds))
        }
        // A finished play changes the listening history shown in the statistics panel.
        .onReceive(NotificationCenter.default.publisher(for: .trackPlayCountUpdated)) { notification in
            guard let trackId = notification.userInfo?["trackId"] as? Int64,
                  let playCount = notification.userInfo?["playCount"] as? Int else { return }
            applyPlayStats(playCount: playCount,
                           lastPlayed: notification.userInfo?["lastPlayed"] as? Date,
                           toTrackId: trackId)
        }
        // After an undo or a failed edit the database is the truth again.
        .onReceive(NotificationCenter.default.publisher(for: .trackTagsReloadNeeded)) { _ in
            loadFullTrack()
        }
        .onDisappear {
            gradientTask?.cancel()
            fullSizeCoverTask?.cancel()
            CoverArtViewer.shared.dismiss()
        }
    }

    private func applyTagEdit(_ edit: TagEdit, toTrackIds trackIds: Set<Int64>) {
        var changed = false
        for index in fullTracks.indices {
            guard let id = fullTracks[index].trackId, trackIds.contains(id) else { continue }
            fullTracks[index] = fullTracks[index].applying(edit)
            changed = true
        }
        if let current = fullTrack, let id = current.trackId, trackIds.contains(id) {
            fullTrack = current.applying(edit)
        }
        if changed {
            editorGeneration = UUID()
        }
    }

    private func updateGradientColors() {
        gradientTask?.cancel()
        gradientTask = ArtworkGradient.resolve(
            id: track.id,
            artworkData: track.isExternal ? track.artworkData : track.albumArtworkData,
            enabled: useArtworkColors,
            isDark: colorScheme == .dark,
            animation: .easeOut(duration: AnimationDuration.mediumDuration)
        ) { gradientColors = $0 }
    }

    // MARK: - Load Full Track
    
    private func loadFullTrack() {
        let ids = tracks.compactMap(\.trackId)
        let order = Dictionary(ids.enumerated().map { ($1, $0) }) { first, _ in first }

        Task {
            do {
                var loaded = try await libraryManager.databaseManager.getFullTracks(trackIds: ids)
                loaded.sort { (order[$0.trackId ?? -1] ?? 0) < (order[$1.trackId ?? -1] ?? 0) }
                if !loaded.isEmpty {
                    libraryManager.databaseManager.populateAlbumArtworkForFullTrack(&loaded[0])
                }

                await MainActor.run {
                    self.fullTracks = loaded
                    self.fullTrack = loaded.first
                    self.trim = loaded.first?.trim ?? TrackTrim()
                    // Rebuild the tag fields from what was just loaded.
                    self.editorGeneration = UUID()
                    self.isLoading = false
                }
            } catch {
                Logger.error("Failed to load full track: \(error)")
                await MainActor.run {
                    self.isLoading = false
                }
            }
        }
    }

    /// Nothing to do: an edit is shown through `.trackTagsEdited` before it is saved, and an
    /// undo or a failure through `.trackTagsReloadNeeded` once the database is right again.
    /// Reading the database here would show the old values.
    private func reloadAfterEdit() {}

    /// The editable Loved heart or Rating stars, whichever the player setting selects.
    private var engagementItems: [(label: String, value: String)] {
        switch playerRatingDisplay {
        case .loved: return [(String(localized: "Loved"), DetailControl.loved)]
        case .rating: return [(String(localized: "Rating"), DetailControl.rating)]
        }
    }

    /// Whether the shown tracks are all loved, none, or a mix.
    private var lovedState: SelectionState {
        let flags = Set(fullTracks.map(\.isFavorite))
        if flags == [true] { return .on }
        if flags.isEmpty || flags == [false] { return .off }
        return .mixed
    }

    /// The rating the shown tracks share (0 when unrated) or, when they differ, their
    /// average rounded up. Unrated tracks count as 0.
    private var ratingSummary: (value: Int, isMixed: Bool) {
        let ratings = fullTracks.map { $0.rating ?? 0 }
        guard let first = ratings.first else { return (0, false) }
        if ratings.allSatisfy({ $0 == first }) { return (first, false) }
        let average = Double(ratings.reduce(0, +)) / Double(ratings.count)
        return (Int(average.rounded(.up)), true)
    }

    private func applyLoved(_ isLoved: Bool, toTrackId trackId: Int64) {
        if let index = fullTracks.firstIndex(where: { $0.trackId == trackId }) {
            fullTracks[index].isFavorite = isLoved
        }
        if fullTrack?.trackId == trackId {
            fullTrack?.isFavorite = isLoved
        }
    }

    private func applyPlayStats(playCount: Int, lastPlayed: Date?, toTrackId trackId: Int64) {
        if let index = fullTracks.firstIndex(where: { $0.trackId == trackId }) {
            fullTracks[index].playCount = playCount
            fullTracks[index].lastPlayedDate = lastPlayed ?? fullTracks[index].lastPlayedDate
        }
        if fullTrack?.trackId == trackId {
            fullTrack?.playCount = playCount
            fullTrack?.lastPlayedDate = lastPlayed ?? fullTrack?.lastPlayedDate
        }
    }

    private func applyRating(_ rating: Int?, toTrackId trackId: Int64) {
        if let index = fullTracks.firstIndex(where: { $0.trackId == trackId }) {
            fullTracks[index].rating = rating
        }
        if fullTrack?.trackId == trackId {
            fullTrack?.rating = rating
        }
    }

    private var canEditTags: Bool {
        tracks.contains(where: LibraryManager.canEditTags)
    }

    /// Several tracks are selected and they do not share an album, so there is no one cover.
    private var hasMixedArtwork: Bool {
        fullTracks.count > 1 && Set(fullTracks.map(\.album)).count > 1
    }

    /// With several tracks selected the cover is only shown when they share an album.
    private func artworkTrack(fallback: FullTrack) -> FullTrack {
        guard hasMixedArtwork else { return fallback }
        var blank = fallback
        blank.trackArtworkData = nil
        blank.albumArtworkData = nil
        return blank
    }

    private var selectionSummary: some View {
        VStack(spacing: 4) {
            Text("\(fullTracks.count) Tracks")
                .font(.title2)
                .fontWeight(.semibold)
            Text(HelperUtils.formattedShortDuration(fullTracks.reduce(0) { $0 + $1.duration }))
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }

    // MARK: - Close Button

    /// Sits in the panel's top-left corner, over the content. Flush with the corner, so only
    /// its bottom-right corner is rounded; the X is cut out of the fill, as in the old
    /// `xmark.circle.fill` glyph.
    private var closeButton: some View {
        Button(action: onClose) {
            ZStack {
                UnevenRoundedRectangle(bottomTrailingRadius: 12, style: .continuous)
                    .fill(.secondary)
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .offset(x: -1, y: -1)
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Files Outside the Library

    /// Read-only: there is no library record to show or edit.
    private func externalTrackSection(_ track: Track) -> some View {
        ScrollView {
            VStack(spacing: 14) {
                externalArtwork(track)
                NotInLibraryBadge()
                Text(track.title)
                    .font(.title2.weight(.semibold))
                Text(track.displayArtist)
                Text(track.displayAlbum)
                    .foregroundColor(.secondary)
                Text(HelperUtils.formattedShortDuration(track.duration))
                    .monospacedDigit()
                Text("Favorites, playlists, play counts and tag editing need the file to be in your library.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(track.url.path)
                    .font(.caption)
                    .textSelection(.enabled)
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([track.url])
                }
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, Self.contentMargin)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private func externalArtwork(_ track: Track) -> some View {
        if let data = track.artworkData, let image = NSImage(data: data) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: Self.artworkWidth, height: Self.artworkWidth)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .shadow(color: .black.opacity(0.2), radius: 10, x: 0, y: 5)
                .contentShape(RoundedRectangle(cornerRadius: 12))
                .onTapGesture { showFullSizeCover(data, trackURL: track.url) }
                .pointerStyle(.link)
                .help("Click to view full size")
                .accessibilityAddTraits(.isButton)
        } else {
            MissingArtworkPlaceholder(.elsewhere, iconFillsFrame: true) {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.gray.opacity(0.2))
                    .overlay(
                        Image(systemName: Icons.musicNote)
                            .font(.system(size: 60))
                            .foregroundColor(.secondary)
                    )
            }
            .frame(width: Self.artworkWidth, height: Self.artworkWidth)
        }
    }

    // MARK: - Artwork Section

    private func artworkSection(for fullTrack: FullTrack) -> some View {
        ZStack {
            if let artworkData = fullTrack.artworkData,
               let nsImage = NSImage(data: artworkData) {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: Self.artworkWidth, height: Self.artworkWidth)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.2), radius: 10, x: 0, y: 5)
                    .contentShape(RoundedRectangle(cornerRadius: 12))
                    .onTapGesture { showFullSizeCover(artworkData, trackURL: fullTrack.url) }
                    .pointerStyle(.link)
                    .help("Click to view full size")
                    .accessibilityAddTraits(.isButton)
                    .id(fullTrack.id)
            } else if hasMixedArtwork {
                // The selection's covers differ, so the app icon stands in for all of them,
                // whatever the missing-artwork settings say.
                AppIconImage(fillsFrame: true)
                    .frame(width: Self.artworkWidth, height: Self.artworkWidth)
                    .id("mixed-artwork")
                    .contentShape(RoundedRectangle(cornerRadius: 12))
                    .onTapGesture(count: 2) { chooseCover() }
                    .help("Double-click to add cover art")
            } else {
                MissingArtworkPlaceholder(.elsewhere, iconFillsFrame: true) {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.gray.opacity(0.2))
                        .overlay(
                            Image(systemName: Icons.musicNote)
                                .font(.system(size: 60))
                                .foregroundColor(.secondary)
                        )
                }
                .frame(width: Self.artworkWidth, height: Self.artworkWidth)
                .id("placeholder-\(fullTrack.id)")
                .contentShape(RoundedRectangle(cornerRadius: 12))
                .onTapGesture(count: 2) { chooseCover() }
                .help("Double-click to add cover art")
            }
        }
    }

    // MARK: - Cover Art

    private func showFullSizeCover(_ data: Data, trackURL: URL) {
        // Taken at click time: reading the file can take a moment on a slow drive.
        guard let window = NSApp.keyWindow else { return }
        fullSizeCoverTask?.cancel()
        fullSizeCoverTask = Task {
            guard let image = await FullSizeCoverLoader.load(shown: data, trackURL: trackURL),
                  !Task.isCancelled else { return }
            CoverArtViewer.shared.show(image, over: window)
        }
    }

    /// The cover file chosen for one folder, with the tracks it is for.
    private struct CoverTarget {
        let file: URL
        let tracks: [FullTrack]
    }

    /// Double-click on an empty cover. The selected tracks are grouped by folder: tracks that
    /// share a folder get one cover, read once, and each further folder is handled on its own.
    /// A folder uses the one cover file it holds, or asks when it holds none or several.
    private func chooseCover() {
        guard !isSettingCover else { return }

        var folders: [URL] = []
        var tracksByFolder: [URL: [FullTrack]] = [:]
        for track in fullTracks where track.url.isFileURL && track.trackId != nil {
            let folder = track.url.deletingLastPathComponent()
            if tracksByFolder[folder] == nil { folders.append(folder) }
            tracksByFolder[folder, default: []].append(track)
        }

        var targets: [CoverTarget] = []
        for folder in folders {
            guard let group = tracksByFolder[folder], let file = coverFile(in: folder) else { continue }
            targets.append(CoverTarget(file: file, tracks: group))
        }
        guard !targets.isEmpty else { return }

        let shownIds = Set(fullTracks.compactMap(\.trackId))
        isSettingCover = true
        Task { await setCovers(targets, shownIds: shownIds) }
    }

    /// The folder's one cover file, or the file picked when there is none or several;
    /// nil when the picker is cancelled, which skips just that folder.
    private func coverFile(in folder: URL) -> URL? {
        let candidates = AlbumArtFormat.coverFiles(in: folder)
        if candidates.count == 1 { return candidates[0] }

        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        panel.directoryURL = folder
        panel.message = folder.lastPathComponent
        panel.prompt = String(localized: "Choose")
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    /// The file's bytes, recompressed the way scanned folder covers are; nil if unreadable.
    private static func loadCoverData(from file: URL) async -> Data? {
        guard let data = await ArtworkImageLoader.readFile(
            from: file,
            maxBytes: Int64(AlbumArtFormat.maxArtworkSize)
        ) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            ImageUtils.compressImage(from: data, source: file.path)
        }.value
    }

    private func setCovers(_ targets: [CoverTarget], shownIds: Set<Int64>) async {
        defer { isSettingCover = false }

        let firstTrackId = track.trackId
        var coveredAlbums = Set<Int64>()
        var firstTrackCover: Data?
        var anySaved = false
        var anyUnreadable = false
        var anyUnsaved = false

        for target in targets {
            guard let stored = await Self.loadCoverData(from: target.file) else {
                anyUnreadable = true
                continue
            }

            // One write per album; a track without an album gets its own. An album that spans
            // several folders keeps the cover of the first one.
            var writes: [(trackId: Int64, albumId: Int64?)] = []
            for covered in target.tracks {
                guard let trackId = covered.trackId else { continue }
                if let albumId = covered.albumId, !coveredAlbums.insert(albumId).inserted { continue }
                writes.append((trackId, covered.albumId))
            }

            for write in writes {
                do {
                    try await libraryManager.databaseManager.setTrackCover(
                        trackId: write.trackId,
                        albumId: write.albumId,
                        data: stored
                    )
                    anySaved = true
                } catch {
                    Logger.error("Failed to set cover for track \(write.trackId): \(error)")
                    anyUnsaved = true
                }
            }

            if let firstTrackId, target.tracks.contains(where: { $0.trackId == firstTrackId }) {
                firstTrackCover = stored
            }
        }

        if anyUnreadable {
            NotificationManager.shared.addMessage(.error, String(localized: "Couldn't read that image"))
        }
        if anyUnsaved {
            NotificationManager.shared.addMessage(.error, String(localized: "Couldn't save cover art"))
        }
        guard anySaved else { return }

        // Only if the panel still shows these tracks.
        guard Set(fullTracks.compactMap(\.trackId)) == shownIds else { return }
        loadFullTrack()
        if let firstTrackCover {
            gradientTask?.cancel()
            gradientTask = ArtworkGradient.resolve(
                id: track.id,
                artworkData: firstTrackCover,
                enabled: useArtworkColors,
                isDark: colorScheme == .dark,
                animation: .easeOut(duration: AnimationDuration.mediumDuration)
            ) { gradientColors = $0 }
        }
        NotificationCenter.default.post(name: .libraryDataDidChange, object: nil)
    }

    // MARK: - Track Info Section

    private func trackInfoSection(for fullTrack: FullTrack) -> some View {
        VStack(spacing: 8) {
            Text(fullTrack.title)
                .font(.title2)
                .fontWeight(.semibold)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .textSelection(.enabled)

            Text(LibraryFilterType.artists.localizedDisplay(fullTrack.artist))
                .font(.title3)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .textSelection(.enabled)

            if !fullTrack.album.isEmpty && fullTrack.album != "Unknown Album" {
                Text(fullTrack.album)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            
            if fullTrack.isLossless {
                LosslessLabel()
            }
        }
    }

    // MARK: - Metadata Section Builder

    /// A value of the Details list: plain text, or one of the editable controls.
    @ViewBuilder
    private func detailValue(_ item: (label: String, value: String)) -> some View {
        switch item.value {
        case DetailControl.loved:
            let state = lovedState
            TrackLovedButton(state: state) {
                // Only a fully loved selection is unloved; off or mixed loves them all.
                playlistManager.toggleFavorite(for: tracks, setTo: state != .on)
            }
        case DetailControl.rating:
            let summary = ratingSummary
            TrackRatingControl(rating: summary.value, isMixed: summary.isMixed) { newRating in
                playlistManager.setRating(newRating, for: tracks)
            }
        case DetailControl.duration:
            trimControl
        default:
            Text(item.value)
                .font(.system(size: 13))
                .foregroundColor(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }

    /// The duration, double-clicked to set start and stop times.
    private var trimControl: AnyView? {
        guard let shown = fullTrack, let trackId = shown.trackId else { return nil }
        return AnyView(
            TrimDurationControl(duration: shown.duration, trim: trim) { updated in
                setTrim(updated, trackId: trackId)
            }
            .id(trackId)
        )
    }

    private func setTrim(_ trim: TrackTrim, trackId: Int64) {
        guard fullTrack?.trackId == trackId, self.trim != trim else { return }
        self.trim = trim

        let fileSync = libraryManager.databaseManager.fileSync
        Task {
            do {
                try await fileSync.setTrim(trim, trackId: trackId)
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .trackTrimChanged, object: nil, userInfo: ["trackId": trackId]
                    )
                }
            } catch {
                Logger.error("Failed to save trim times: \(error)")
                await MainActor.run {
                    NotificationManager.shared.addMessage(
                        .error, String(localized: "Could not save the start and stop times")
                    )
                    loadFullTrack()
                }
            }
        }
    }

    /// A pane of label/value rows, with a heading above it when `title` is given.
    private func metadataSection(title: String?, items: [(label: String, value: String)]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                Text(title)
                    .font(.headline)
                    .foregroundColor(.primary)
            }

            VStack(spacing: 8) {
                ForEach(items, id: \.label) { item in
                    HStack(alignment: .top, spacing: 12) {
                        Text(item.label)
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                            .frame(width: 120, alignment: .trailing)

                        detailValue(item)
                    }
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(.thinMaterial)
            )
        }
    }

    // MARK: - Combined Metadata

    private func trackInformationItems(for fullTrack: FullTrack) -> [(label: String, value: String)] {
        var items: [(label: String, value: String)] = []

        appendBasicTrackInfo(fullTrack, to: &items)
        appendExtendedTrackInfo(fullTrack.extendedMetadata, to: &items)
        appendPlaybackTrackInfo(fullTrack, to: &items)

        if canEditTags {
            // These are editable in the Tags section above.
            let editable: Set<String> = [
                String(localized: "Album"), String(localized: "Album Artist"),
                String(localized: "Track"), String(localized: "Disc"),
                String(localized: "Genre"), String(localized: "Year"),
                String(localized: "Composer"), String(localized: "Compilation"),
                String(localized: "Duration")
            ]
            items.removeAll { editable.contains($0.label) }
        }

        return items
    }

    private func appendBasicTrackInfo(_ fullTrack: FullTrack, to items: inout [(label: String, value: String)]) {
        if !fullTrack.album.isEmpty && fullTrack.album != "Unknown Album" {
            items.append((String(localized: "Album"), fullTrack.album))
        }

        if let albumArtist = fullTrack.albumArtist, !albumArtist.isEmpty {
            items.append((String(localized: "Album Artist"), albumArtist))
        }

        items.append((String(localized: "Duration"), DetailControl.duration))

        if let trackNumber = fullTrack.trackNumber {
            var trackStr = "\(trackNumber)"
            if let totalTracks = fullTrack.totalTracks {
                trackStr = String(localized: "\(trackNumber) of \(totalTracks)")
            }
            items.append((String(localized: "Track"), trackStr))
        }

        if let discNumber = fullTrack.discNumber {
            var discStr = "\(discNumber)"
            if let totalDiscs = fullTrack.totalDiscs {
                discStr = String(localized: "\(discNumber) of \(totalDiscs)")
            }
            items.append((String(localized: "Disc"), discStr))
        }

        if !fullTrack.genre.isEmpty && fullTrack.genre != "Unknown Genre" {
            items.append((String(localized: "Genre"), fullTrack.genre))
        }

        if !fullTrack.year.isEmpty && fullTrack.year != "Unknown Year" {
            items.append((String(localized: "Year"), fullTrack.year))
        }

        if !fullTrack.composer.isEmpty && fullTrack.composer != "Unknown Composer" {
            items.append((String(localized: "Composer"), fullTrack.composer))
        }

        if let originalDate = fullTrack.originalReleaseDate, !originalDate.isEmpty {
            items.append((String(localized: "Original Release"), formatDate(originalDate)))
        }
    }

    private func appendExtendedTrackInfo(_ extendedMetadata: ExtendedMetadata?, to items: inout [(label: String, value: String)]) {
        guard let ext = extendedMetadata else { return }

        if let conductor = ext.conductor, !conductor.isEmpty {
            items.append((String(localized: "Conductor"), conductor))
        }

        if let producer = ext.producer, !producer.isEmpty {
            items.append((String(localized: "Producer"), producer))
        }

        if let label = ext.label, !label.isEmpty {
            items.append((String(localized: "Label"), label))
        }

        if let publisher = ext.publisher, !publisher.isEmpty {
            items.append((String(localized: "Publisher"), publisher))
        }

        if let isrc = ext.isrc, !isrc.isEmpty {
            items.append((String(localized: "ISRC"), isrc))
        }
    }

    private func appendPlaybackTrackInfo(_ fullTrack: FullTrack, to items: inout [(label: String, value: String)]) {
        if let bpm = fullTrack.bpm, bpm > 0 {
            items.append((String(localized: "BPM"), "\(bpm)"))
        }

        if fullTrack.compilation {
            items.append((String(localized: "Compilation"), String(localized: "Yes")))
        }
    }

    /// Listening history, shown in its own panel. The library doesn't record skips, so
    /// there is nothing to show for those.
    private func statisticsItems(for fullTrack: FullTrack) -> [(label: String, value: String)] {
        var items: [(label: String, value: String)] = engagementItems

        if fullTrack.playCount > 0 {
            items.append((String(localized: "Play Count"), "\(fullTrack.playCount)"))
        }

        if let lastPlayed = fullTrack.lastPlayedDate {
            items.append((String(localized: "Last Played"), formatDate(lastPlayed)))
        }

        return items
    }

    // MARK: - Helper Methods

    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private func formatDate(_ dateString: String) -> String {
        if let date = parseDateString(dateString) {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            return formatter.string(from: date)
        }
        
        return dateString
    }

    private func parseDateString(_ dateString: String) -> Date? {
        let iso8601Formatter = ISO8601DateFormatter()
        if let date = iso8601Formatter.date(from: dateString) {
            return date
        }
        
        let dateFormatter = DateFormatter()
        
        let formats = ["yyyy-MM-dd", "yyyy-MM", "yyyy"]
        for format in formats {
            dateFormatter.dateFormat = format
            if let date = dateFormatter.date(from: dateString) {
                return date
            }
        }
        
        return nil
    }
}

/// Values of the Details list that are drawn as controls instead of text.
private enum DetailControl {
    static let loved = "\u{1}loved"
    static let rating = "\u{1}rating"
    static let duration = "\u{1}duration"
}

// MARK: - Duration and Trim

/// The duration as it will play, in italics when trimmed. Double-clicking swaps it for the
/// start and stop time fields. Return or leaving them saves, Escape cancels, and an empty
/// field removes that time.
private struct TrimDurationControl: View {
    let duration: Double
    let trim: TrackTrim
    let onCommit: (TrackTrim) -> Void

    private enum Field {
        case start, stop
    }

    @State private var isEditing = false
    @State private var startText = ""
    @State private var stopText = ""
    @FocusState private var focus: Field?

    private var length: Int {
        Int((HelperUtils.sanitizedDuration(duration) * 1000).rounded())
    }

    private var startShown: String { TrackTrim.displayText(trim.startMs ?? 0) }
    private var stopShown: String { TrackTrim.displayText(trim.endMs ?? length) }

    /// The trim the fields stand for, or nil while they can't be used.
    private var entered: TrackTrim? {
        func value(_ text: String, unset: Int) -> Int? {
            let text = text.trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? unset : TrackTrim.milliseconds(fromInput: text)
        }
        // Stored durations can be a little short, so allow up to a second past the end.
        let limit = length > 0 ? length + 1000 : Int.max
        let unsetStop = length > 0 ? length : Int.max
        guard let start = value(startText, unset: 0), let stop = value(stopText, unset: unsetStop),
              start < stop, start < limit, stop <= limit || stop == Int.max else { return nil }
        // A stop at or past the end is the default, so nothing is stored for it.
        return TrackTrim(startMs: start, endMs: stop < unsetStop ? stop : nil)
    }

    var body: some View {
        Group {
            if isEditing {
                VStack(spacing: 6) {
                    field(String(localized: "Start"), text: $startText, id: .start)
                    field(String(localized: "Stop"), text: $stopText, id: .stop)
                }
                .onAppear { DispatchQueue.main.async { focus = .start } }
            } else {
                HStack(spacing: 4) {
                    Text(HelperUtils.formattedShortDuration(trim.playDuration(of: duration)))
                        .italic(!trim.isEmpty)
                    if !trim.isEmpty {
                        Text(verbatim: "(\(HelperUtils.formattedShortDuration(duration)))")
                            .foregroundColor(.secondary)
                    }
                }
                .font(.system(size: 13))
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2, perform: beginEditing)
                .help(tooltip)
            }
        }
        .onChange(of: focus) {
            // Checked a turn later: focus can be empty for a moment between the two fields.
            DispatchQueue.main.async {
                guard isEditing, focus == nil else { return }
                commit()
                // Leaving with unusable input discards it.
                isEditing = false
            }
        }
    }

    private var tooltip: String {
        guard !trim.isEmpty else { return String(localized: "Double-click to set start and stop times") }
        return trim.summary(of: duration)
    }

    private func field(_ label: String, text: Binding<String>, id: Field) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .frame(width: 36, alignment: .leading)
            TextField("[mm:]ss[.ms]", text: text)
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: id)
                .onSubmit(commit)
                .onExitCommand { isEditing = false }
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color.red, lineWidth: entered == nil ? 1 : 0)
                )
        }
    }

    private func beginEditing() {
        startText = startShown
        stopText = stopShown
        isEditing = true
    }

    private func commit() {
        guard isEditing, let updated = entered else { return }
        isEditing = false
        // Untouched fields save nothing, even if a stored time lies outside the track.
        guard startText != startShown || stopText != stopShown else { return }
        onCommit(updated)
    }
}

// MARK: - File Details Section View

private struct FileDetailsSection: View {
    let fullTrack: FullTrack
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Collapsible header
            Button(action: {
                withAnimation(.easeInOut(duration: AnimationDuration.mediumDuration)) {
                    isExpanded.toggle()
                }
            }, label: {
                HStack {
                    Image(systemName: Icons.chevronRight)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .font(.system(size: 12))

                    Text("File Details")
                        .font(.headline)

                    Spacer()
                }
                .contentShape(Rectangle())
            })
            .buttonStyle(.plain)

            // Expandable content
            if isExpanded {
                VStack(spacing: 8) {
                    ForEach(fileDetailsItems, id: \.label) { item in
                        HStack(alignment: .top, spacing: 12) {
                            Text(item.label)
                                .font(.system(size: 13))
                                .foregroundColor(.secondary)
                                .frame(width: 120, alignment: .trailing)

                            Text(item.value)
                                .font(.system(size: 13))
                                .foregroundColor(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.thinMaterial)
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var fileDetailsItems: [(label: String, value: String)] {
        var items: [(label: String, value: String)] = []

        // File format, plus the codec only when it differs (e.g. "M4A / ALAC"); a codec that
        // merely repeats the extension ("MP3 / MP3") adds nothing.
        let format = fullTrack.format.uppercased()
        var formatValue = format
        if let codec = fullTrack.codecDisplay, codec.caseInsensitiveCompare(format) != .orderedSame {
            formatValue = format.isEmpty ? codec : "\(format) / \(codec)"
        }
        if !formatValue.isEmpty {
            items.append((String(localized: "Format / Codec"), formatValue))
        }

        // Audio properties

        if let bitrate = fullTrack.bitrateDisplay {
            items.append((String(localized: "Bitrate"), bitrate))
        }

        if let sampleRate = fullTrack.sampleRateDisplay {
            items.append((String(localized: "Sample Rate"), sampleRate))
        }

        if let bitDepth = fullTrack.bitDepth, bitDepth > 0 {
            items.append((String(localized: "Bit Depth"), String(localized: "\(bitDepth)-bit")))
        }

        if let channels = fullTrack.channelsDisplay {
            items.append((String(localized: "Channels"), channels))
        }

        // File info
        if let fileSize = fullTrack.fileSize, fileSize > 0 {
            items.append((String(localized: "File Size"), formatFileSize(fileSize)))
        }

        // File path
        items.append((String(localized: "File Path"), fullTrack.url.path))

        // Dates
        if let dateAdded = fullTrack.dateAdded {
            items.append((String(localized: "Date Added"), formatDate(dateAdded)))
        }

        if let dateModified = fullTrack.dateModified {
            items.append((String(localized: "Date Modified"), formatDate(dateModified)))
        }

        // Media Type
        if let mediaType = fullTrack.mediaType, !mediaType.isEmpty {
            items.append((String(localized: "Media Type"), mediaType))
        }

        return items
    }

    private func formatFileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

#Preview {
    let sampleTrack = {
        var track = Track(url: URL(fileURLWithPath: "/sample.mp3"))
        track.title = "Sample Song"
        track.artist = "Sample Artist"
        track.album = "Sample Album"
        track.duration = 245.0
        track.genre = "Electronic"
        track.year = "2024"
        track.trackNumber = 5
        return track
    }()

    TrackDetailView(track: sampleTrack) {}
        .frame(width: 350, height: 700)
        .environmentObject(LibraryManager())
}
