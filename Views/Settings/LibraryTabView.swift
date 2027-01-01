import SwiftUI

struct LibraryTabView: View {
    @EnvironmentObject var libraryManager: LibraryManager
    @Environment(\.dismiss)
    var dismiss

    @AppStorage("autoScanInterval")
    private var autoScanInterval: AutoScanInterval = .every60Minutes

    @AppStorage("discoverUpdateInterval")
    private var discoverUpdateInterval: DiscoverUpdateInterval = .weekly

    @AppStorage("discoverTrackCount")
    private var discoverTrackCount: Int = DiscoverConfiguration.freshMusicTrackCount

    @AppStorage(MetadataSyncService.writeKey)
    private var writeStatsToFiles = true

    @AppStorage(MetadataSyncService.policyKey)
    private var conflictPolicy = ConflictPolicy.library

    @AppStorage(ReplayGainGeneration.key)
    private var generateReplayGain = false

    @State private var showReplayGainInfo = false
    @State private var showAutoWriteInfo = false
    @State private var showConflictInfo = false

    @State private var initialDiscoverTrackCount: Int = 0
    @State private var showAutoScanInfo = false
    @State private var showDiscoverIntervalInfo = false
    @State private var showTrackCountInfo = false
    @State private var showRefreshInfo = false
    @State private var showOptimizeInfo = false
    @State private var showConsolidateInfo = false
    @State private var showConsolidateSheet = false
    @State private var showResetInfo = false
    @State private var showMergeAlbumsInfo = false
    @State private var showWriteStatsInfo = false
    @State private var isConfirmingStatsWrite = false
    @State private var showGenerateReplayGainInfo = false
    @State private var showReplayGainSheet = false
    @State private var showFoldersSheet = false
    @State private var stableScanningState = false
    @State private var scanningStateTimer: Timer?
    @State private var alsoResetPreferences = false
    @State private var isCommandKeyPressed = false
    @State private var modifierMonitor: Any?

    private var isLibraryUpdateInProgress: Bool {
        libraryManager.isScanning || stableScanningState || libraryManager.isConsolidating
            || libraryManager.isGeneratingReplayGain
    }

    var body: some View {
        Form {
            Section {
                foldersRow
            }
            Section {
                autoScanRow
                discoverIntervalRow
                trackCountRow
            }
            Section {
                replayGainRow
                autoWriteStatsRow
                conflictPolicyRow
            }
            Section {
                mergeAlbumsRow
                optimizeRow
                refreshRow
            }
            Section {
                consolidateRow
                writeStatsRow
                generateReplayGainRow
            }
            Section {
                resetRow
            }
        }
        .formStyle(.grouped)
        .padding(5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(refreshOverlay)
        .sheet(isPresented: $showConsolidateSheet) {
            ConsolidateLibrarySheet(libraryManager: libraryManager)
        }
        .sheet(isPresented: $showReplayGainSheet) {
            GenerateReplayGainSheet(libraryManager: libraryManager)
        }
        .sheet(isPresented: $showFoldersSheet) {
            LibraryFoldersSheet()
                .environmentObject(libraryManager)
        }
        .onAppear {
            stableScanningState = libraryManager.isScanning
            initialDiscoverTrackCount = discoverTrackCount

            modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
                isCommandKeyPressed = event.modifierFlags.contains(.command)
                return event
            }
        }
        .onDisappear {
            scanningStateTimer?.invalidate()

            if let monitor = modifierMonitor {
                NSEvent.removeMonitor(monitor)
                modifierMonitor = nil
            }

            if discoverTrackCount != initialDiscoverTrackCount {
                libraryManager.refreshDiscoverTracks()
            }
        }
        .onChange(of: libraryManager.isScanning) { _, newValue in
            updateStableScanningState(newValue)
        }
        .onChange(of: discoverUpdateInterval) {
            // Re-arm the expiry timer so a shortened interval takes effect immediately
            // instead of waiting out the old one.
            libraryManager.discoverUpdateIntervalDidChange()
        }
    }

    // MARK: - Discover & Scanning Section Rows

    private var autoScanRow: some View {
        HStack {
            Text("Auto scan library for updates")
            infoButton(
                isPresented: $showAutoScanInfo,
                text: String(localized: "Automatically scan for new music in the library on selected interval")
            )

            Spacer()

            Picker("Refresh added folders for changes", selection: $autoScanInterval) {
                ForEach(AutoScanInterval.allCases, id: \.self) { interval in
                    Text(interval.displayName).tag(interval)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
        }
    }

    private var discoverIntervalRow: some View {
        HStack {
            Text("Refresh Your trends & Never listened to")
            infoButton(
                isPresented: $showDiscoverIntervalInfo,
                text: String(localized: """
                                    Your trends: albums, artists, playlists, genres, years and decades you replay, favouring recent plays, \
                                    mixed with random ones you've never played.
                                    Never listened to: random tracks you've never played.
                                    Both are picked from your library and reshuffled on this schedule.
                                    """)
            )

            Spacer()

            Picker("Refresh Your trends & Never listened to", selection: $discoverUpdateInterval) {
                ForEach(DiscoverUpdateInterval.allCases, id: \.self) { interval in
                    Text(interval.displayName).tag(interval)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
        }
    }

    private var trackCountRow: some View {
        HStack {
            Text("Never listened to: number of tracks")
            infoButton(
                isPresented: $showTrackCountInfo,
                text: String(localized: "How many tracks Discover's Never listened to list shows (1-200). Duplicates are left out.")
            )

            Spacer()

            HStack(spacing: 4) {
                Text("\(discoverTrackCount)")
                    .font(.system(.body, design: .monospaced))
                    .frame(minWidth: 40, alignment: .trailing)
                    .foregroundColor(.primary)
                Stepper("", value: $discoverTrackCount, in: 1...200, step: 1)
                    .labelsHidden()
                    .controlSize(.mini)
            }
        }
    }

    private var replayGainRow: some View {
        Toggle(isOn: $generateReplayGain) {
            HStack(spacing: 4) {
                Text("Write ReplayGain to files *before* playing")
                infoButton(
                    isPresented: $showReplayGainInfo,
                    text: String(localized: """
                                        Measures the next two library tracks in the queue that have no ReplayGain \
                                        track gain, and writes REPLAYGAIN_TRACK_GAIN and REPLAYGAIN_TRACK_PEAK \
                                        (-18 LUFS) and iTunNORM (-16 LUFS) into their files. This changes your music \
                                        files. Existing values are kept. Works with MP3, M4A, FLAC and Opus, mono or \
                                        stereo. A track you start directly, or one reached just before it has to \
                                        play, is left as it is. Values are per track, not per album. To hear the \
                                        effect, turn on volume normalization in General settings.
                                        """)
                )
            }
        }
    }

    private var autoWriteStatsRow: some View {
        Toggle(isOn: $writeStatsToFiles) {
            HStack(spacing: 4) {
                Text("Write statistics to files while playing")
                infoButton(
                    isPresented: $showAutoWriteInfo,
                    text: String(localized: """
                                        Saves changes to rating, favorite, play count, last played, start and stop time \
                                        into your files as they happen, including during library scans.
                                        """)
                )
            }
        }
        .onChange(of: writeStatsToFiles) {
            guard writeStatsToFiles else { return }
            Task { await libraryManager.databaseManager.fileSync.flushPending() }
        }
    }

    private var conflictPolicyRow: some View {
        Picker(selection: $conflictPolicy) {
            Text("Keep the library's value").tag(ConflictPolicy.library)
            Text("Keep the file's value").tag(ConflictPolicy.file)
        } label: {
            HStack(spacing: 4) {
                Text("If both file and library changed")
                infoButton(
                    isPresented: $showConflictInfo,
                    text: String(localized: """
                                        Only about statistics: decides which rating or favorite wins when both changed \
                                        since they were last in sync. Play count increments are combined and the latest played \
                                        date is kept. Title, artist, album and other tags are not affected.
                                        """)
                )
            }
        }
    }

    // MARK: - Maintenance Section Rows

    private var refreshRow: some View {
        HStack {
            Text(String(localized: "Scan library for updates"))
            infoButton(
                isPresented: $showRefreshInfo,
                text: String(localized: "Hold the ⌘ key while clicking Refresh for a forced deep re-scan of all metadata.")
            )

            Spacer()

            Button(action: { libraryManager.refreshLibrary(hardRefresh: isCommandKeyPressed) }, label: {
                Label(
                    isCommandKeyPressed ? String(localized: "Full re-scan") : String(localized: "Refresh"),
                    systemImage: isCommandKeyPressed ? Icons.arrowClockwiseCircle : Icons.arrowClockwise
                )
            })
            .disabled(isLibraryUpdateInProgress)
        }
        .modifier(OutcomeBlink(outcome: libraryManager.lastRefreshOutcome))
    }

    private var foldersRow: some View {
        HStack {
            Text("Library Folders (\(libraryManager.folders.count))")
            Spacer()
            Button("Manage…") { showFoldersSheet = true }
        }
    }

    private var optimizeRow: some View {
        HStack {
            Text(String(localized: "Optimize library database"))
            infoButton(
                isPresented: $showOptimizeInfo,
                // swiftlint:disable:next line_length
                text: String(localized: "Removes unused entries from the library database and compacts it to reclaim space.")
            )

            Spacer()

            Button(action: { libraryManager.optimizeDatabase() }, label: {
                Label("Optimize", systemImage: "sparkles")
            })
            .disabled(isLibraryUpdateInProgress)
        }
        .modifier(OutcomeBlink(outcome: libraryManager.lastOptimizeOutcome))
    }

    private var consolidateRow: some View {
        HStack {
            Text(String(localized: "Consolidate library"))
            infoButton(
                isPresented: $showConsolidateInfo,
                // swiftlint:disable:next line_length
                text: String(localized: "Moves and renames the music files in your library folders to match a filename template. Play counts, ratings and playlists are kept.")
            )

            Spacer()

            Button(action: { showConsolidateSheet = true }, label: {
                Label("Move…", systemImage: "folder.badge.gearshape")
            })
            .disabled(isLibraryUpdateInProgress)
        }
        .modifier(OutcomeBlink(outcome: libraryManager.lastConsolidationOutcome))
    }

    private var mergeAlbumsRow: some View {
        HStack {
            Text(String(localized: "Merge duplicate albums"))
            infoButton(
                isPresented: $showMergeAlbumsInfo,
                // swiftlint:disable:next line_length
                text: String(localized: "Finds albums that share a title and artist, or that only contain compilation tracks, and lets you review them before merging.")
            )

            Spacer()

            Button(action: reviewDuplicateAlbums) {
                Label("Review…", systemImage: Icons.magnifyingGlass)
            }
            .disabled(isLibraryUpdateInProgress)
        }
    }

    private var writeStatsRow: some View {
        HStack {
            Text(String(localized: "Copy statistics from library to files"))
            infoButton(
                isPresented: $showWriteStatsInfo,
                text: String(localized: """
                                    Saves rating, favorite, play count and last played from the library into MP3, FLAC, M4A and Opus files. \
                                    A higher play count or a later last played date in a file is kept, and so is a rating \
                                    or favorite that the library never had.
                                    """)
            )

            Spacer()

            Button(action: { isConfirmingStatsWrite = true }, label: {
                Label("Write…", systemImage: "square.and.arrow.down")
            })
            .disabled(isLibraryUpdateInProgress || libraryManager.isWritingStatistics)
        }
        .modifier(OutcomeBlink(outcome: libraryManager.lastStatisticsWriteOutcome))
        .confirmationDialog("Copy statistics from library to files?", isPresented: $isConfirmingStatsWrite) {
            Button("Copy") { libraryManager.forceWriteStatistics() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Ratings and favorites stored in your files will be replaced by those in the library.")
        }
    }

    private var generateReplayGainRow: some View {
        HStack {
            Text(String(localized: "Generate and write ReplayGain tags"))
            infoButton(
                isPresented: $showGenerateReplayGainInfo,
                text: String(localized: """
                                    Measures your library and writes ReplayGain track and album gain and peak \
                                    (-18 LUFS) and iTunNORM (-16 LUFS, per track) into MP3, M4A, FLAC and Opus \
                                    files, mono or stereo. Albums need all their tracks measured.
                                    """)
            )

            Spacer()

            Button(action: { showReplayGainSheet = true }, label: {
                Label("Generate…", systemImage: "waveform")
            })
            .disabled(isLibraryUpdateInProgress || libraryManager.isWritingStatistics)
        }
        .modifier(OutcomeBlink(outcome: libraryManager.lastReplayGainOutcome))
    }

    private var resetRow: some View {
        HStack {
            Text(String(localized: "Reset all library data"))
            infoButton(
                isPresented: $showResetInfo,
                text: String(localized: """
                                    Removes all folders, tracks, playlists, radio stations, station collections, and pinned items. \
                                    Use the checkbox in the confirmation dialog to optionally reset app preferences.
                                    """)
            )

            Spacer()

            Button(action: { showResetConfirmation() }, label: {
                Label("Reset", systemImage: "trash.fill")
            })
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(isLibraryUpdateInProgress)
        }
    }

    private func infoButton(isPresented: Binding<Bool>, text: String) -> some View {
        infoButton(isPresented: isPresented) {
            Text(text)
                .font(.system(size: 12))
                .padding(10)
                .frame(width: 240)
        }
    }

    private func infoButton<Content: View>(
        isPresented: Binding<Bool>,
        arrowEdge: Edge = .trailing,
        @ViewBuilder popover: @escaping () -> Content
    ) -> some View {
        Button { isPresented.wrappedValue.toggle() } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        }
        .buttonStyle(.plain)
        .popover(isPresented: isPresented, arrowEdge: arrowEdge, content: popover)
    }

    @ViewBuilder private var refreshOverlay: some View {
        if stableScanningState {
            progressOverlay(
                title: String(localized: "Refreshing Library"),
                message: libraryManager.scanStatusMessage.isEmpty
                    ? String(localized: "Refreshing Library…")
                    : libraryManager.scanStatusMessage
            )
            .animation(.easeInOut(duration: 0.3), value: stableScanningState)
        } else if libraryManager.isConsolidating {
            progressOverlay(
                title: String(localized: "Consolidating Library"),
                message: libraryManager.consolidationStatus.isEmpty
                    ? String(localized: "Preparing files…")
                    : libraryManager.consolidationStatus
            )
        } else if libraryManager.isWritingStatistics {
            progressOverlay(
                title: String(localized: "Writing Statistics"),
                message: libraryManager.statisticsWriteStatus.isEmpty
                    ? String(localized: "Preparing files…")
                    : libraryManager.statisticsWriteStatus
            )
        } else if libraryManager.isGeneratingReplayGain {
            progressOverlay(
                title: String(localized: "Generating ReplayGain"),
                message: libraryManager.replayGainStatus.isEmpty
                    ? String(localized: "Preparing files…")
                    : libraryManager.replayGainStatus,
                onCancel: { libraryManager.cancelReplayGain() }
            )
        }
    }

    private func progressOverlay(title: String, message: String, onCancel: (() -> Void)? = nil) -> some View {
        ZStack {
            Color.black.opacity(0.2)
                .ignoresSafeArea()

            VStack(spacing: 20) {
                ActivityAnimation(size: .medium)

                VStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.primary)

                    Text(message)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .frame(maxWidth: 250, minHeight: 32)
                }

                if let onCancel {
                    Button("Cancel", role: .cancel, action: onCancel)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.vertical, 30)
            .padding(.horizontal, 40)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(.thickMaterial)
                    .shadow(color: .black.opacity(0.2), radius: 10)
            )
        }
        .transition(.opacity)
    }

    // MARK: - Helper Methods

    private func updateStableScanningState(_ isScanning: Bool) {
        scanningStateTimer?.invalidate()

        if isScanning {
            stableScanningState = true
        } else {
            scanningStateTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { _ in
                stableScanningState = false
            }
        }
    }

    /// Settings is itself a sheet, so close it before the merge preview can be presented.
    private func reviewDuplicateAlbums() {
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            libraryManager.requestAutoAlbumMerge()
        }
    }

    private func resetLibraryData() {
        if let coordinator = AppCoordinator.shared {
            coordinator.playbackManager.stop()
            coordinator.playlistManager.clearQueue()
        }
        UserDefaults.standard.removeObject(forKey: "SavedMusicFolders")
        UserDefaults.standard.removeObject(forKey: "SavedMusicTracks")
        UserDefaults.standard.removeObject(forKey: "SecurityBookmarks")
        UserDefaults.standard.removeObject(forKey: "LastScanDate")

        AppCoordinator.shared?.clearSavedPlaybackSession()

        // Server logins and cached songs go with the library. Before the preferences, which list them.
        SubsonicAccount.all.forEach { $0.remove() }

        // A reset also cancels an import that is still waiting for a restart.
        if let appDirectory = try? DatabaseManager.appDirectory() {
            PetrichorImport.discardPending(in: appDirectory)
        }

        if alsoResetPreferences {
            if let bundleID = Bundle.main.bundleIdentifier {
                // Before the preferences go, as they say where the token is.
                ListenBrainzTokenStore.delete()

                UserDefaults.standard.removePersistentDomain(forName: bundleID)
                UserDefaults.standard.synchronize()
                Logger.info("All app preferences reset along with library data")
            }
        }

        Task {
            do {
                await InternetRadioManager.shared.cancelDownloadsAndWait()
                await InternetRadioManager.shared.cancelStationLoads()
                try await libraryManager.resetAllData()
                await libraryManager.loadPinnedItems()
                await MainActor.run {
                    InternetRadioManager.shared.clearLoadedStations()
                    AppCoordinator.shared?.playlistManager.loadPlaylists()
                }

                Logger.info("All library data has been reset")
            } catch {
                Logger.error("Failed to reset library data: \(error)")
            }
        }
    }

    private func showRestartAlert() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Restart Required")
        alert.informativeText = String(localized: "App preferences have been reset. Please restart Aelita for changes to take full effect.")
        alert.alertStyle = .informational
        alert.addButton(withTitle: String(localized: "Quit Now"))
        alert.addButton(withTitle: String(localized: "Later"))

        if alert.runModal() == .alertFirstButtonReturn {
            exit(0)
        }
    }

    private func showResetConfirmation() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Reset Library Data")
        alert.informativeText = String(localized: """
            This will permanently remove all data, including added folders, tracks, playlists, radio stations, \
            station collections, and pinned items. This action cannot be undone.
            """)
        alert.alertStyle = .critical
        alert.icon = nil

        let resetButton = alert.addButton(withTitle: String(localized: "Reset All Data"))
        resetButton.hasDestructiveAction = true

        alert.addButton(withTitle: String(localized: "Cancel"))

        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Also reset app preferences")

        let response = alert.runModal()

        if response == .alertFirstButtonReturn {
            alsoResetPreferences = alert.suppressionButton?.state == .on

            dismiss()

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self.resetLibraryData()

                if self.alsoResetPreferences {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.showRestartAlert()
                    }
                }

                self.alsoResetPreferences = false
            }
        }
    }
}

/// Slowly pulses a row's outline once when a new outcome arrives: red if there were errors, green otherwise.
private struct OutcomeBlink: ViewModifier {
    let outcome: LibraryRefreshOutcome?

    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion

    @State private var color: Color = .green
    @State private var isVisible = false
    @State private var task: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(color, lineWidth: 2)
                    .padding(-4)
                    .opacity(isVisible ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .onChange(of: outcome) { _, newOutcome in
                guard let newOutcome else { return }
                blink(failed: newOutcome.hadErrors)
            }
            .onDisappear {
                task?.cancel()
                isVisible = false
            }
    }

    private func blink(failed: Bool) {
        task?.cancel()
        color = failed ? .red : .green
        isVisible = false

        let phase: Duration = .seconds(1.2)
        let animation: Animation? = reduceMotion ? nil : .easeInOut(duration: 1.2)

        task = Task { @MainActor in
            withAnimation(animation) { isVisible = true }
            try? await Task.sleep(for: phase)
            if Task.isCancelled { return }
            withAnimation(animation) { isVisible = false }
        }
    }
}

/// The panel for managing library folders, opened from Settings > Library.
struct LibraryFoldersSheet: View {
    @EnvironmentObject var libraryManager: LibraryManager
    @Environment(\.dismiss)
    private var dismiss


    @State private var showFormatsInfo = false
    @State private var selectedFolderIDs: Set<Int64> = []
    @State private var isSelectMode = false
    @State private var foldersToRemove: [Folder] = []
    @State private var isCommandKeyPressed = false
    @State private var modifierMonitor: Any?

    private var isLibraryUpdateInProgress: Bool {
        libraryManager.isScanning || libraryManager.isConsolidating
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Library Folders (\(libraryManager.folders.count))")
                .font(.headline)

            foldersList

            HStack(spacing: 8) {
                if libraryManager.isScanning {
                    ProgressView()
                        .controlSize(.small)
                    Text(libraryManager.scanStatusMessage.isEmpty
                        ? String(localized: "Refreshing Library…")
                        : libraryManager.scanStatusMessage)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 600, height: 420)
        .onAppear {
            modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
                isCommandKeyPressed = event.modifierFlags.contains(.command)
                return event
            }
        }
        .onDisappear {
            if let monitor = modifierMonitor {
                NSEvent.removeMonitor(monitor)
                modifierMonitor = nil
            }
        }
        .alert(
            foldersToRemove.count == 1 ? String(localized: "Remove Folder") : String(localized: "Remove Folders"),
            isPresented: .init(
                get: { !foldersToRemove.isEmpty },
                set: { if !$0 { foldersToRemove = [] } }
            )
        ) {
            Button("Cancel", role: .cancel) { }
            Button("Remove", role: .destructive) {
                let folders = foldersToRemove
                Task {
                    await MainActor.run {
                        let message = folders.count == 1
                            ? String(localized: "Removing folder '\(folders[0].name)'…")
                            : String(localized: "Removing \(folders.count) folders…")
                        NotificationManager.shared.startActivity(message)
                    }

                    try? await Task.sleep(nanoseconds: TimeConstants.fiftyMilliseconds)

                    for folder in folders {
                        libraryManager.removeFolder(folder)
                        try? await Task.sleep(nanoseconds: TimeConstants.fiftyMilliseconds)
                    }

                    await MainActor.run {
                        let message = folders.count == 1
                            ? String(localized: "Removed folder '\(folders[0].name)'")
                            : String(localized: "Removed \(folders.count) folders")
                        NotificationManager.shared.addMessage(.info, message)

                        selectedFolderIDs.removeAll()
                        isSelectMode = false
                        foldersToRemove = []
                    }
                }
            }
        } message: {
            let count = foldersToRemove.count
            if count == 1 {
                Text(
                    """
                    Are you sure you want to stop watching "\(foldersToRemove[0].name)"? \
                    This will remove all tracks from this folder from your library.
                    """
                )
            } else {
                Text("Are you sure you want to remove \(count) folders? This will remove all tracks from these folders from your library.")
            }
        }
    }

    private var foldersList: some View {
        VStack(spacing: 8) {
            // Selection + Add Folder controls
            HStack {
                Button(action: toggleSelectMode) {
                    Text(isSelectMode ? String(localized: "Done") : String(localized: "Select"))
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(libraryManager.folders.isEmpty || isLibraryUpdateInProgress)

                if isSelectMode {
                    Text("\(selectedFolderIDs.count) selected")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.leading, 4)
                }

                Spacer()

                if isSelectMode && !selectedFolderIDs.isEmpty {
                    Button(action: removeSelectedFolders) {
                        Label("Remove Selected", systemImage: "trash")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .tint(.red)
                }

                supportedFormatsButton

                Button(action: { libraryManager.addFolder() }, label: {
                    Label("Add Folder", systemImage: "plus")
                })
                .buttonStyle(.bordered)
                .tint(.accentColor)
                .help("Add a folder to library")
                .disabled(isLibraryUpdateInProgress)
            }

            // Folders list
            ScrollView {
                LazyVStack(spacing: 2) {
                    if libraryManager.folders.isEmpty {
                        Text("No folders added yet")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 80)
                    } else {
                        ForEach(libraryManager.folders) { folder in
                            compactFolderRow(for: folder, isCommandKeyPressed: isCommandKeyPressed)
                                .padding(.horizontal, 6)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: .infinity)
            .background(Color.secondary.opacity(0.08))
            .cornerRadius(6)
        }
    }

    // Sits with the folder controls because that is where the answer matters:
    // a folder only contributes the file types listed here.
    private var supportedFormatsButton: some View {
        infoButton(isPresented: $showFormatsInfo, arrowEdge: .bottom) {
            SupportedFormatsPopover()
        }
        .help("See which audio formats Aelita imports")
    }

    private func infoButton<Content: View>(
        isPresented: Binding<Bool>,
        arrowEdge: Edge = .trailing,
        @ViewBuilder popover: @escaping () -> Content
    ) -> some View {
        Button { isPresented.wrappedValue.toggle() } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        }
        .buttonStyle(.plain)
        .popover(isPresented: isPresented, arrowEdge: arrowEdge, content: popover)
    }

    // MARK: - Folder Row
    @ViewBuilder
    private func compactFolderRow(for folder: Folder, isCommandKeyPressed: Bool) -> some View {
        let isSelected = selectedFolderIDs.contains(folder.id ?? -1)
        let trackCount = folder.trackCount

        CompactFolderRowView(
            folder: folder,
            trackCount: trackCount,
            isSelected: isSelected,
            isSelectMode: isSelectMode,
            isCommandKeyPressed: isCommandKeyPressed,
            onToggleSelection: { toggleFolderSelection(folder) },
            onRefresh: { libraryManager.refreshFolder(folder, hardRefresh: isCommandKeyPressed) },
            onRemove: {
                foldersToRemove = [folder]
            }
        )
    }

    // MARK: - Helper Methods

    private func toggleSelectMode() {
        guard !libraryManager.folders.isEmpty else { return }

        withAnimation(.easeInOut(duration: AnimationDuration.mediumDuration)) {
            isSelectMode.toggle()
            if !isSelectMode {
                selectedFolderIDs.removeAll()
            }
        }
    }

    private func toggleFolderSelection(_ folder: Folder) {
        guard let folderId = folder.id else { return }

        withAnimation(.easeInOut(duration: AnimationDuration.quickDuration)) {
            if selectedFolderIDs.contains(folderId) {
                selectedFolderIDs.remove(folderId)
            } else {
                selectedFolderIDs.insert(folderId)
            }
        }
    }

    private func removeSelectedFolders() {
        foldersToRemove = libraryManager.folders.filter { folder in
            guard let id = folder.id else { return false }
            return selectedFolderIDs.contains(id)
        }
    }
}

private struct CompactFolderRowView: View {
    let folder: Folder
    let trackCount: Int
    let isSelected: Bool
    let isSelectMode: Bool
    let isCommandKeyPressed: Bool
    let onToggleSelection: () -> Void
    let onRefresh: () -> Void
    let onRemove: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 12) {
            // Selection checkbox (only in select mode)
            if isSelectMode {
                Image(systemName: isSelected ? Icons.checkmarkSquareFill : Icons.square)
                    .font(.system(size: 16))
                    .foregroundColor(isSelected ? .accentColor : .secondary)
                    .onTapGesture {
                        onToggleSelection()
                    }
            }

            // Folder icon
            Image(systemName: Icons.folderFill)
                .font(.system(size: 16))
                .foregroundColor(.secondary)

            // Folder info
            HStack(spacing: 6) {
                Text(folder.name)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .help(folder.name)

                Text("(\(folder.url.path))")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(folder.url.path)

                Spacer(minLength: 8)

                Text("\(trackCount) tracks")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            // Individual actions (when not in select mode)
            if !isSelectMode {
                HStack(spacing: 4) {
                    Button(action: onRefresh) {
                        Image(systemName: isCommandKeyPressed ? Icons.arrowClockwiseCircle : Icons.arrowClockwise)
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(isCommandKeyPressed
                        ? String(localized: "⌘ + Click for deep refresh (re-scans all metadata)")
                        : String(localized: "Refresh this folder. Hold ⌘ for deep refresh"))

                    Button(action: onRemove) {
                        Image(systemName: Icons.minusCircleFill)
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove this folder")
                }
                .padding(.trailing, 4)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(
                    isSelected && isSelectMode ?
                    Color.accentColor.opacity(0.1) :
                    (isHovered ? Color(NSColor.selectedContentBackgroundColor).opacity(0.15) : Color.clear)
                )
                .animation(.easeInOut(duration: 0.15), value: isHovered)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture {
            if isSelectMode {
                onToggleSelection()
            }
        }
    }
}

#Preview {
    LibraryTabView()
        .environmentObject(LibraryManager())
        .frame(width: 600, height: 500)
}
