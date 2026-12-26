import Combine
import SwiftUI

struct TrackLyricsView: View {
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            TrackLyricsContent()
        }
    }

    // MARK: - Header
    private var header: some View {
        ListHeader(opaque: true) {
            HStack(spacing: 12) {
                Button(action: onClose) {
                    Image(systemName: Icons.xmarkCircleFill)
                        .font(.system(size: 16))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)

                Text("Lyrics")
                    .headerTitleStyle()
            }
            Spacer()
        }
    }
}

// MARK: - Lyrics Content (header-less, reusable)

/// The lyrics display (loading / empty / synced scroll) without any header
/// chrome, so it can be hosted inside a custom shell (e.g. the mini player) as
/// well as the main TrackLyricsView. Self-manages loading and line sync.
struct TrackLyricsContent: View {
    /// Font size for lyric lines. Larger hosts (e.g. immersive mode) pass a bigger
    /// value; defaults preserve the compact main-window / mini-player sizing.
    var fontSize: CGFloat = 14
    /// Color for the active (or, for untimed lyrics, every) line.
    var activeColor: Color = .primary
    /// Color for inactive lines.
    var inactiveColor: Color = .secondary

    @EnvironmentObject var libraryManager: LibraryManager
    @EnvironmentObject var playbackManager: PlaybackManager
    @ObservedObject private var lyricsStore = LyricsStore.shared

    @AppStorage("lyricsTextSize")
    private var lyricsTextSize: LyricsTextSize = .standard

    /// The host's base size scaled by the user's lyrics text size preference.
    private var scaledFontSize: CGFloat {
        fontSize * lyricsTextSize.scale
    }

    @State private var lyricLines: [LyricLine] = []
    @State private var isLoading = true
    @State private var fetchFailed = false
    @State private var currentLineIndex: Int = -1
    @State private var hasTimedLyrics: Bool = false
    @State private var isHoveringLyrics = false
    /// Right after a click-to-seek the engine can still report the old position, which
    /// would flash the previous line. The clock is ignored until this time.
    @State private var seekSettlesAt = Date.distantPast

    /// 20 Hz local playhead. The published `currentTime` only ticks twice a second
    /// while lyrics are visible, which left the highlight visibly behind the vocal;
    /// reading the engine's live position on a short timer removes that lag without
    /// republishing progress at 20 Hz (the progress bar keeps its own cadence).
    @State private var lyricClock = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    private var currentTrack: Track? {
        playbackManager.currentTrack
    }

    private var translationFontSize: CGFloat {
        max(11, scaledFontSize * 0.72)
    }

    var body: some View {
        Group {
            if isLoading {
                loadingView
            } else if lyricLines.isEmpty {
                emptyLyricsView
            } else {
                lyricsContent
            }
        }
        .onAppear {
            loadLyricsForCurrentTrack()
            // Keep the progress bar's fine cadence while lyrics are on screen; the
            // lyric rows themselves now use `lyricClock` below.
            playbackManager.setFineProgressSampling(true)
        }
        .onDisappear {
            playbackManager.setFineProgressSampling(false)
        }
        .onChange(of: playbackManager.currentTrack?.id) { _, _ in
            loadLyricsForCurrentTrack()
        }
        // Paused / restored-position updates still arrive here. While playing, the
        // 20 Hz engine clock below is the source of truth; the published value can be
        // up to 500 ms stale and would briefly revert a line that just advanced.
        .onReceive(playbackManager.playbackProgressState.$currentTime) { newTime in
            guard !playbackManager.isPlaying else { return }
            updateCurrentLine(for: newTime)
        }
        // While playing, poll the engine clock at 20 Hz so line changes land on the
        // timestamp instead of waiting for the next 500 ms progress publication.
        .onReceive(lyricClock) { _ in
            guard playbackManager.isPlaying, Date() >= seekSettlesAt else { return }
            updateCurrentLine(for: playbackManager.actualCurrentTime)
        }
        .onChange(of: playbackManager.isPlaying) { _, isPlaying in
            guard !isPlaying else { return }
            updateCurrentLine(for: playbackManager.currentTime)
        }
        .onReceive(lyricsStore.$cached) { lyrics in
            guard let lyrics, currentTrack?.id == lyrics.trackId else { return }
            apply(lyrics)
        }
    }

    // MARK: - Loading View
    private var loadingView: some View {
        VStack(spacing: 12) {
            ForEach([170.0, 130.0, 190.0, 110.0], id: \.self) { width in
                Capsule()
                    .fill(inactiveColor)
                    .frame(width: width * lyricsTextSize.scale, height: 13 * lyricsTextSize.scale)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // A gently pulsing skeleton of lyric lines. PhaseAnimator loops on its own
        // while visible (no extra @State) and restarts each time loading reappears.
        .phaseAnimator(
            [0.3, 0.7],
            content: { view, opacity in
                view.opacity(opacity)
            },
            animation: { _ in .easeInOut(duration: 0.85) }
        )
        .accessibilityLabel("Loading lyrics")
    }

    // MARK: - Empty Lyrics View
    private var emptyLyricsView: some View {
        VStack(spacing: 16) {
            Image(Icons.customLyrics)
                .font(.system(size: 48))
                .foregroundColor(activeColor)

            Text("No Lyrics Available")
                .font(.headline)
                .foregroundColor(activeColor)

            if fetchFailed {
                Button {
                    loadLyricsForCurrentTrack(forceReload: true)
                } label: {
                    Label("Retry", systemImage: Icons.arrowClockwise)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Lyrics Content with Conditional Synced Highlight
    private var lyricsContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Rows carry their own padding (the hover highlight), so less space between.
                VStack(spacing: scaledFontSize * 0.4) {
                    ForEach(Array(lyricLines.enumerated()), id: \.offset) { index, line in
                        LyricLineRow(
                            line: line,
                            isActive: hasTimedLyrics && currentLineIndex == index,
                            isSeekable: hasTimedLyrics
                                && !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                            fontSize: scaledFontSize,
                            translationFontSize: translationFontSize,
                            lineSpacing: 4 * lyricsTextSize.scale,
                            activeColor: activeColor,
                            inactiveColor: inactiveColor
                        ) {
                            seek(to: index)
                        }
                        .id(index)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
                // Timed lines are buttons; selecting text stays for untimed lyrics.
                .if(!hasTimedLyrics) { view in
                    view.textSelection(.enabled)
                }
            }
            .scrollIndicators(.never)
            .onAppear {
                scrollToCurrentLine(proxy)
            }
            .onChange(of: lyricLines.count) { _, _ in
                // The active index is usually set in `apply` after the array lands;
                // hop once so the first frame is already scrolled to the right line.
                DispatchQueue.main.async {
                    scrollToCurrentLine(proxy)
                }
            }
            .onChange(of: currentLineIndex) { _, newIndex in
                guard hasTimedLyrics, newIndex >= 0 else { return }
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    proxy.scrollTo(newIndex, anchor: .center)
                }
            }
            // Zooming reflows every line, which would push the active one off
            // center until the next line change; bring it back right away.
            .onChange(of: lyricsTextSize) { _, _ in
                guard hasTimedLyrics, currentLineIndex >= 0 else { return }
                withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                    proxy.scrollTo(currentLineIndex, anchor: .center)
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            zoomControls
                .opacity(isHoveringLyrics ? 1 : 0)
                .allowsHitTesting(isHoveringLyrics)
                .animation(.easeInOut(duration: AnimationDuration.standardDuration), value: isHoveringLyrics)
        }
        .onHover { isHoveringLyrics = $0 }
    }

    private func seek(to index: Int) {
        guard lyricLines.indices.contains(index) else { return }
        seekSettlesAt = Date().addingTimeInterval(0.3)
        playbackManager.seekTo(time: max(0, lyricLines[index].startTime))
        currentLineIndex = index
    }

    private func scrollToCurrentLine(_ proxy: ScrollViewProxy) {
        guard hasTimedLyrics, currentLineIndex >= 0 else { return }
        proxy.scrollTo(currentLineIndex, anchor: .center)
    }

    // MARK: - Zoom Controls

    /// Text size controls, revealed on hover so they stay out of the way while
    /// reading. The size is stored app-wide, so every lyrics view (main window,
    /// Mini Player, Immersive mode) follows the same zoom level.
    private var zoomControls: some View {
        HStack(spacing: 4) {
            zoomButton(
                to: lyricsTextSize.smaller,
                help: String(localized: "Make Lyrics Smaller"),
                systemImage: Icons.textSizeSmaller
            )

            zoomButton(
                to: lyricsTextSize.larger,
                help: String(localized: "Make Lyrics Larger"),
                systemImage: Icons.textSizeLarger
            )
        }
        .padding(6)
        .floatingControlClusterBackground()
        .padding(12)
    }

    /// A zoom step button; disabled once there's no further size in its direction.
    private func zoomButton(to size: LyricsTextSize?, help: String, systemImage: String) -> some View {
        PanelToolbarButton(
            isActive: false,
            isEnabled: size != nil,
            activeTint: activeColor,
            activeHelp: help,
            inactiveHelp: help,
            action: {
                guard let size else { return }
                lyricsTextSize = size
            },
            label: {
                Image(systemName: systemImage)
                    .font(.system(size: 13))
            }
        )
    }

    // MARK: - Helper Methods

    private func loadLyricsForCurrentTrack(forceReload: Bool = false) {
        guard let track = currentTrack else {
            lyricLines = []
            isLoading = false
            fetchFailed = false
            return
        }

        currentLineIndex = -1
        let loadedTrackId = track.id

        if !forceReload, let cached = LyricsStore.shared.cachedLyrics(for: loadedTrackId) {
            apply(cached)
            return
        }

        isLoading = true
        lyricLines = []
        fetchFailed = false
        hasTimedLyrics = false   // Reset until we know

        Task {
            do {
                // Shared cache + single-flight: concurrent lyrics views (main window,
                // mini player, immersive) for the same track load only once.
                let result = try await LyricsStore.shared.lyrics(
                    for: track,
                    using: libraryManager.databaseManager.dbQueue,
                    databaseManager: libraryManager.databaseManager,
                    forceReload: forceReload
                )

                await MainActor.run {
                    guard currentTrack?.id == loadedTrackId else { return }
                    apply(result)
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    guard currentTrack?.id == loadedTrackId else { return }
                    lyricLines = []
                    hasTimedLyrics = false
                    isLoading = false
                    fetchFailed = true
                }
            }
        }
    }

    private func apply(_ lyrics: LyricsStore.Lyrics) {
        lyricLines = lyrics.lines
        hasTimedLyrics = lyrics.hasTimed
        isLoading = false
        fetchFailed = false
        currentLineIndex = -1
        updateCurrentLine(for: playbackManager.actualCurrentTime)
    }

    /// Determine the current lyric line based on playback time.
    ///
    /// Uses the last line whose start time has passed rather than requiring the
    /// playhead to be inside `startTime..<endTime`. That keeps the current line
    /// highlighted through instrumental gaps and avoids a one-frame flicker to -1
    /// between lines.
    private func updateCurrentLine(for time: TimeInterval) {
        guard hasTimedLyrics, !lyricLines.isEmpty else { return }

        let newIndex = lastLineIndex(at: time)
        if newIndex != currentLineIndex {
            currentLineIndex = newIndex
        }
    }

    private func lastLineIndex(at time: TimeInterval) -> Int {
        var low = 0
        var high = lyricLines.count - 1
        var result = -1

        while low <= high {
            let middle = (low + high) / 2
            if lyricLines[middle].startTime <= time {
                result = middle
                low = middle + 1
            } else {
                high = middle - 1
            }
        }

        return result
    }
}

// MARK: - Lyric Line Row

private struct LyricLineRow: View {
    let line: LyricLine
    let isActive: Bool
    let isSeekable: Bool
    let fontSize: CGFloat
    let translationFontSize: CGFloat
    let lineSpacing: CGFloat
    let activeColor: Color
    let inactiveColor: Color
    let onSeek: () -> Void

    @State private var isHovered = false

    private var displayText: String {
        line.text.isEmpty ? " " : line.text
    }

    private var highlightHover: Bool {
        isSeekable && isHovered
    }

    private var accessibilityText: String {
        guard let translation = line.translation, !translation.isEmpty else {
            return line.text
        }
        return "\(line.text), \(translation)"
    }

    var body: some View {
        if isSeekable {
            Button(action: onSeek) {
                rowContent
                    .background(
                        RoundedRectangle(cornerRadius: fontSize * 0.5, style: .continuous)
                            .fill(highlightHover ? activeColor.opacity(0.08) : .clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .onHover { isHovered = $0 }
            .animation(.easeInOut(duration: 0.15), value: isHovered)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint(String(localized: "Seek to this line"))
            .accessibilityAddTraits(isActive ? .isSelected : [])
        } else {
            rowContent
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityText)
        }
    }

    private var rowContent: some View {
        VStack(spacing: max(2, fontSize * 0.2)) {
            // Crossfade the regular and bold copies in place so changing weight never
            // reflows the row. The translation below stays a single lightweight text.
            ZStack {
                Text(displayText)
                    .font(.system(size: fontSize))
                    .foregroundColor(highlightHover ? activeColor : inactiveColor)
                    .opacity(isActive ? 0.0 : 1.0)
                    .accessibilityHidden(true)

                Text(displayText)
                    .font(.system(size: fontSize, weight: .bold))
                    .foregroundColor(activeColor)
                    .opacity(isActive ? 1.0 : 0.0)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }

            if let translation = line.translation, !translation.isEmpty {
                Text(translation)
                    .font(.system(size: translationFontSize))
                    .foregroundColor(isActive ? activeColor.opacity(0.85) : inactiveColor)
                    .allowsHitTesting(false)
            }
        }
        .multilineTextAlignment(.center)
        .lineSpacing(lineSpacing)
        .animation(.easeOut(duration: 0.12), value: isActive)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, fontSize * 0.75)
        .padding(.vertical, fontSize * 0.25)
    }
}
