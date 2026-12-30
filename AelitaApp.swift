import SwiftUI

/// Hosted unit tests run inside the app. Under test it starts an empty shell, so that a test
/// run never opens, scans or writes to the real library.
@main
enum AelitaLauncher {
    static func main() {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            TestHostApp.main()
        } else {
            AelitaApp.main()
        }
    }
}

private struct TestHostApp: App {
    @NSApplicationDelegateAdaptor(TestHostDelegate.self)
    private var delegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}

/// Keeps the test host out of the Dock and stops it taking focus from whatever you are doing.
private final class TestHostDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.prohibited)
    }
}

struct AelitaApp: App {
    @StateObject private var appCoordinator: AppCoordinator
    @NSApplicationDelegateAdaptor(AppDelegate.self)
    var appDelegate

    init() {
        AppDelegate.registerUserDefaultsDefaults()
        _appCoordinator = StateObject(wrappedValue: AppCoordinator())
    }
    
    @AppStorage("showFoldersTab")
    private var showFoldersTab = false

    @AppStorage("showLibrarySidebar")
    private var showLibrarySidebar = true
    
    @AppStorage("closeToMenubar")
    private var closeToMenubar = true

    @AppStorage("miniPlayerAlwaysOnTop")
    private var miniPlayerAlwaysOnTop = false

    @AppStorage("internetRadioEnabled")
    private var internetRadioEnabled = true

    @AppStorage("selectionFollowsPlayback")
    private var selectionFollowsPlayback = false

    @ObservedObject private var history = NavigationHistory.shared

    @State private var menuUpdateTrigger = UUID()
    @Environment(\.openWindow)
    private var openWindow

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appCoordinator.playbackManager)
                .environmentObject(appCoordinator.libraryManager)
                .environmentObject(appCoordinator.playlistManager)
                .onReceive(appCoordinator.playlistManager.$repeatMode) { _ in
                    menuUpdateTrigger = UUID()
                }
                .onReceive(appCoordinator.playbackManager.$currentTrack) { _ in
                    menuUpdateTrigger = UUID()
                }
                .onReceive(appCoordinator.playlistManager.$isShuffleEnabled) { _ in
                    menuUpdateTrigger = UUID()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1200, height: 800)
        .windowResizability(.contentSize)
        .handlesExternalEvents(matching: ["main"])
        
        equalizerWindow

        reportProblemWindow

        acknowledgementsWindow

        .commands {
            // App Menu Commands
            appMenuCommands()
            
            // File Menu Commands
            fileMenuCommands()
            
            // Playback Menu
            playbackMenuCommands()
            
            // View Menu Commands
            viewMenuCommands()

            // Go Menu
            goMenuCommands()
            
            // Window Menu Commands
            windowMenuCommands()
            
            // Help Menu Commands
            helpMenuCommands()
        }
    }
    
    private var equalizerWindow: some Scene {
        WindowGroup("Equalizer", id: "equalizer") {
            EqualizerView()
                .environmentObject(appCoordinator.playbackManager)
        }
        .handlesExternalEvents(matching: [])
        .defaultSize(width: 500, height: 300)
        .windowResizability(.contentSize)
    }

    private var reportProblemWindow: some Scene {
        WindowGroup("Report a Problem", id: "report-problem") {
            ReportProblemView()
        }
        .handlesExternalEvents(matching: [])
        .defaultSize(width: 560, height: 680)
        .windowResizability(.contentSize)
    }

    private var acknowledgementsWindow: some Scene {
        WindowGroup("License & Acknowledgements", id: "acknowledgements") {
            AcknowledgementsView()
        }
        .handlesExternalEvents(matching: [])
        .defaultSize(width: 640, height: 720)
        .windowResizability(.contentSize)
    }
}

extension AelitaApp {
    // MARK: - App Menu Commands
    
    @CommandsBuilder
    private func appMenuCommands() -> some Commands {
        CommandGroup(replacing: .appSettings) {}
        
        CommandGroup(replacing: .appInfo) {
            aboutMenuItem()
        }
        
        CommandGroup(after: .appInfo) {
            settingsMenuItem()
        }
        
        CommandGroup(after: .appInfo) {
            Divider()
            checkForUpdatesMenuItem()
        }
        
        CommandGroup(after: .sidebar) {
            Button {
                NotificationCenter.default.post(name: .toggleTrackInfo, object: nil)
            } label: {
                Text("Show Info")
            }
            .keyboardShortcut("t", modifiers: .command)
        }
    }
    
    private func aboutMenuItem() -> some View {
        Button {
            NotificationCenter.default.post(
                name: NSNotification.Name("OpenSettingsAboutTab"),
                object: nil
            )
        } label: {
            Text("About Aelita")
        }
    }
    
    private func settingsMenuItem() -> some View {
        Button {
            NotificationCenter.default.post(
                name: NSNotification.Name("OpenSettings"),
                object: nil
            )
        } label: {
            menuItemLabel(String(localized: "Settings"), systemImage: Icons.settings)
        }
        .keyboardShortcut(",", modifiers: .command)
    }
    
    private func checkForUpdatesMenuItem() -> some View {
        Button {
            if let updater = appDelegate.updaterController?.updater {
                updater.checkForUpdates()
            }
        } label: {
            Text("Check for Updates…")
        }
        // Dev builds don't run the updater, so leave the item visible but inert
        .disabled(!AppInfo.isProductionBuild)
    }
    
    // MARK: - File Menu Commands

    @CommandsBuilder
    private func fileMenuCommands() -> some Commands {
        CommandGroup(replacing: .saveItem) {}

        CommandGroup(replacing: .newItem) {
            // New submenu
            Menu {
                newPlaylistMenuItem()
                newPlaylistFromSelectionMenuItem()

                if internetRadioEnabled {
                    Divider()
                    newRadioStationMenuItem()
                }
            } label: {
                Text("New")
            }
            
            Divider()
            
            // Library submenu
            Menu {
                addFolderMenuItem()
                refreshLibraryMenuItem()
                mergeDuplicateAlbumsMenuItem()
                consolidateLibraryMenuItem()

                Divider()

                importFromPetrichorMenuItem()
            } label: {
                Text("Library")
            }
            
            // Playlists submenu
            Menu {
                importPlaylistsMenuItem()
                exportPlaylistsMenuItem()
            } label: {
                Text("Playlists")
            }
            
            Divider()
            
            closeWindowMenuItem()
        }
    }
    
    private func closeWindowMenuItem() -> some View {
        Button {
            closeWindow()
        } label: {
            Text("Close")
        }
        .keyboardShortcut("w", modifiers: .command)
    }
    
    private func closeWindow() {
        guard let window = NSApp.keyWindow else { return }
        
        let isMainWindow = window.identifier?.rawValue == WindowIdentifier.mainWindow
        
        if closeToMenubar && isMainWindow {
            appCoordinator.savePlaybackState()
            window.orderOut(nil)
            DispatchQueue.main.async {
                WindowManager.shared.playbackWindowVisibilityDidChange()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                NSApp.setActivationPolicy(.accessory)
            }
        } else {
            window.close()
        }
    }

    // MARK: - New Menu Items

    private func newPlaylistMenuItem() -> some View {
        Button {
            appCoordinator.playlistManager.showCreatePlaylistModal()
        } label: {
            Text("Playlist")
        }
        .keyboardShortcut("n", modifiers: .command)
        .disabled(!appCoordinator.libraryManager.hasLocalMusic)
    }

    private func newRadioStationMenuItem() -> some View {
        Button {
            InternetRadioManager.shared.showAddStation()
        } label: {
            Text("Radio Station")
        }
        .keyboardShortcut("n", modifiers: [.command, .option])
    }

    private func newPlaylistFromSelectionMenuItem() -> some View {
        Button {
            NotificationCenter.default.post(
                name: .createPlaylistFromSelection,
                object: nil
            )
        } label: {
            Text("Playlist from Selection")
        }
        .keyboardShortcut("n", modifiers: [.command, .shift])
    }

    // MARK: - Library Menu Items

    private func addFolderMenuItem() -> some View {
        Button {
            appCoordinator.libraryManager.addFolder()
        } label: {
            Text("Add Folder(s) to Library")
        }
        .keyboardShortcut("o", modifiers: .command)
    }

    private func refreshLibraryMenuItem() -> some View {
        Button {
            appCoordinator.libraryManager.refreshLibrary()
        } label: {
            Text("Refresh Library Folders")
        }
        .keyboardShortcut("r", modifiers: [.command, .shift])
    }

    private func mergeDuplicateAlbumsMenuItem() -> some View {
        Button {
            // Checked here, not with `.disabled`: menus don't observe the library.
            guard !appCoordinator.libraryManager.isLibraryBusy else { return NSSound.beep() }
            appCoordinator.libraryManager.requestAutoAlbumMerge()
        } label: {
            Text("Merge Duplicate Albums…")
        }
        .keyboardShortcut("m", modifiers: [.command, .option, .control])
    }

    private func consolidateLibraryMenuItem() -> some View {
        Button {
            guard !appCoordinator.libraryManager.isLibraryBusy else { return NSSound.beep() }
            appCoordinator.libraryManager.showingConsolidateSheet = true
        } label: {
            Text("Consolidate Library…")
        }
        .keyboardShortcut("c", modifiers: [.command, .option, .control])
    }

    private func importFromPetrichorMenuItem() -> some View {
        Button {
            appCoordinator.libraryManager.importFromPetrichor()
        } label: {
            Text("Import from Petrichor…")
        }
    }

    // MARK: - Playlists Menu Items

    private func importPlaylistsMenuItem() -> some View {
        Button {
            NotificationCenter.default.post(name: .importPlaylists, object: nil)
        } label: {
            Text("Import Playlists")
        }
    }

    private func exportPlaylistsMenuItem() -> some View {
        Button {
            NotificationCenter.default.post(name: .exportPlaylists, object: nil)
        } label: {
            Text("Export Playlists")
        }
    }
    
    // MARK: - Playback Menu Commands
    
    @CommandsBuilder
    private func playbackMenuCommands() -> some Commands {
        CommandMenu("Playback") {
            playPauseMenuItem()
            favoriteMenuItem()
            
            Divider()
            
            shuffleMenuItem()
            repeatMenuItem()
            
            Divider()
            
            selectPlayingTrackMenuItem()
            selectionFollowsPlaybackToggle()
            
            Divider()
            
            navigationMenuItems()
            
            Divider()
            
            volumeMenuItems()
        }
    }
    
    private func playPauseMenuItem() -> some View {
        Button {
            if appCoordinator.playbackManager.hasPlayableContent {
                appCoordinator.playbackManager.togglePlayPause()
            }
        } label: {
            Text("Play/Pause")
        }
        .keyboardShortcut(" ", modifiers: [])
        .disabled(!appCoordinator.playbackManager.hasPlayableContent)
    }
    
    private func favoriteMenuItem() -> some View {
        Button {
            if let track = appCoordinator.playbackManager.currentTrack {
                appCoordinator.playlistManager.toggleFavorite(for: track)
                menuUpdateTrigger = UUID()
            }
        } label: {
            let isFavorite = appCoordinator.playbackManager.currentTrack?.isFavorite == true

            Text(isFavorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites"))
        }
        .keyboardShortcut("f", modifiers: [.command, .shift])
        .disabled(appCoordinator.playbackManager.currentTrack?.trackId == nil)
        .id(menuUpdateTrigger)
    }
    
    private func shuffleMenuItem() -> some View {
        Toggle(isOn: Binding(
            get: { appCoordinator.playlistManager.isShuffleEnabled },
            set: { _ in
                guard !typeIntoFocusedText() else { return }
                appCoordinator.playlistManager.toggleShuffle()
                menuUpdateTrigger = UUID()
            }
        )) {
            menuItemLabel(String(localized: "Shuffle"), systemImage: Icons.shuffleFill)
        }
        .keyboardShortcut("s", modifiers: .option)
        .id(menuUpdateTrigger)
    }
    
    private func repeatMenuItem() -> some View {
        Button {
            guard !typeIntoFocusedText() else { return }
            appCoordinator.playlistManager.toggleRepeatMode()
            menuUpdateTrigger = UUID()
        } label: {
            menuItemLabel(repeatModeLabel, systemImage: Icons.repeatFill)
        }
        .keyboardShortcut("r", modifiers: .option)
        .id(menuUpdateTrigger)
    }
    
    private func selectPlayingTrackMenuItem() -> some View {
        Button {
            NotificationCenter.default.post(name: .selectPlayingTrack, object: nil)
        } label: {
            Text("Select Playing Track")
        }
        // Never disabled: menus don't observe the player, so a stale disabled state would
        // swallow Cmd+G. With nothing playing the command does nothing.
        .keyboardShortcut("g", modifiers: .command)
    }

    private func selectionFollowsPlaybackToggle() -> some View {
        Toggle(isOn: Binding(
            get: { selectionFollowsPlayback },
            set: { enabled in
                if !typeIntoFocusedText() {
                    selectionFollowsPlayback = enabled
                }
            }
        )) {
            Text("Selection Follows Playback")
        }
        .keyboardShortcut("f", modifiers: .option)
    }

    /// A menu shortcut wins over typing, and Option+letter types a character on many
    /// keyboard layouts. While text is being edited, type it instead of running the command.
    private func typeIntoFocusedText() -> Bool {
        guard let event = NSApp.currentEvent,
              event.type == .keyDown,
              event.modifierFlags.contains(.option),
              let characters = event.characters,
              let textView = NSApp.keyWindow?.firstResponder as? NSTextView
        else { return false }

        textView.insertText(characters, replacementRange: textView.selectedRange())
        return true
    }

    @ViewBuilder
    private func navigationMenuItems() -> some View {
        nextMenuItem()
        previousMenuItem()
        seekForwardMenuItem()
        seekBackwardMenuItem()
    }
    
    private func nextMenuItem() -> some View {
        Button {
            appCoordinator.playlistManager.playNextTrack()
        } label: {
            Text("Next")
        }
        .keyboardShortcut(.rightArrow, modifiers: .command)
        .disabled(appCoordinator.playbackManager.currentTrack == nil)
    }
    
    private func previousMenuItem() -> some View {
        Button {
            appCoordinator.playlistManager.playPreviousTrack()
        } label: {
            Text("Previous")
        }
        .keyboardShortcut(.leftArrow, modifiers: .command)
        .disabled(appCoordinator.playbackManager.currentTrack == nil)
    }
    
    private func seekForwardMenuItem() -> some View {
        Button {
            if let currentTrack = appCoordinator.playbackManager.currentTrack {
                let newTime = min(
                    appCoordinator.playbackManager.actualCurrentTime + 10,
                    currentTrack.duration
                )
                appCoordinator.playbackManager.seekTo(time: newTime)
            }
        } label: {
            Text("Seek Forward")
        }
        .keyboardShortcut(.rightArrow, modifiers: [.command, .shift])
        .disabled(appCoordinator.playbackManager.currentTrack == nil)
    }
    
    private func seekBackwardMenuItem() -> some View {
        Button {
            if appCoordinator.playbackManager.currentTrack != nil {
                let newTime = max(
                    appCoordinator.playbackManager.actualCurrentTime - 10,
                    0
                )
                appCoordinator.playbackManager.seekTo(time: newTime)
            }
        } label: {
            Text("Seek Backward")
        }
        .keyboardShortcut(.leftArrow, modifiers: [.command, .shift])
        .disabled(appCoordinator.playbackManager.currentTrack == nil)
    }
    
    @ViewBuilder
    private func volumeMenuItems() -> some View {
        volumeUpMenuItem()
        volumeDownMenuItem()
    }
    
    private func volumeUpMenuItem() -> some View {
        Button {
            let newVolume = min(appCoordinator.playbackManager.volume + 0.05, 1.0)
            appCoordinator.playbackManager.setVolume(newVolume)
        } label: {
            Text("Volume Up")
        }
        .keyboardShortcut(.upArrow, modifiers: .command)
    }
    
    private func volumeDownMenuItem() -> some View {
        Button {
            let newVolume = max(appCoordinator.playbackManager.volume - 0.05, 0.0)
            appCoordinator.playbackManager.setVolume(newVolume)
        } label: {
            Text("Volume Down")
        }
        .keyboardShortcut(.downArrow, modifiers: .command)
    }
    
    // MARK: - Window Menu Commands
    
    @CommandsBuilder
    private func windowMenuCommands() -> some Commands {
        CommandGroup(before: .windowList) {
            Button {
                openWindow(id: "equalizer")
            } label: {
                menuItemLabel(String(localized: "Equalizer"), systemImage: "slider.vertical.3")
            }
            .keyboardShortcut("e", modifiers: [.command, .option])

            Button {
                MiniPlayerWindowManager.shared.show()
            } label: {
                menuItemLabel(String(localized: "Mini Player"), systemImage: Icons.miniPlayer)
            }
            .keyboardShortcut("m", modifiers: [.command, .option])
            .disabled(!appCoordinator.playbackManager.hasPlayableContent)

            Button {
                NotificationCenter.default.post(name: .toggleImmersivePlayer, object: nil)
            } label: {
                menuItemLabel(String(localized: "Immersive Mode"), systemImage: Icons.immersive)
            }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(!appCoordinator.playbackManager.hasPlayableContent)

            Divider()
        }
    }
    
    // MARK: - View Menu Commands
    
    @CommandsBuilder
    private func viewMenuCommands() -> some Commands {
        CommandGroup(after: .toolbar) {
            Divider()
            focusSearchMenuItem()
            panelMenuItems()
            foldersTabToggle()
            librarySidebarToggle()
            miniPlayerOnTopToggle()
        }
    }

    @ViewBuilder
    private func panelMenuItems() -> some View {
        Button("Lyrics") {
            NotificationCenter.default.post(name: .toggleLyricsPanel, object: nil)
        }
        .keyboardShortcut("l", modifiers: .command)
        .disabled(appCoordinator.playbackManager.currentTrack == nil)
        .id(menuUpdateTrigger)

        Button("Play Queue") {
            NotificationCenter.default.post(name: .toggleQueuePanel, object: nil)
        }
        .keyboardShortcut("p", modifiers: .command)

        HistoryPanelMenuItem()

        Divider()
    }

    private func miniPlayerOnTopToggle() -> some View {
        Toggle(isOn: $miniPlayerAlwaysOnTop) {
            Text("Keep Mini Player Always on Top")
        }
    }
    
    private func focusSearchMenuItem() -> some View {
        Button {
            NotificationCenter.default.post(name: .focusSearchField, object: nil)
        } label: {
            Text("Search Library")
        }
        .keyboardShortcut("f", modifiers: .command)
    }
    
    private func foldersTabToggle() -> some View {
        Toggle(isOn: $showFoldersTab) {
            Text("Folders Tab")
        }
        .keyboardShortcut("f", modifiers: [.command, .option, .shift])
    }
    
    private func librarySidebarToggle() -> some View {
        Toggle(isOn: $showLibrarySidebar) {
            Text("Library Sidebar")
        }
        .keyboardShortcut("s", modifiers: [.command, .control])
    }

    // MARK: - Go Menu Commands

    @CommandsBuilder
    private func goMenuCommands() -> some Commands {
        CommandMenu("Go") {
            Button("Back") { history.go(to: history.index - 1) }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!history.canGoBack)
            Button("Forward") { history.go(to: history.index + 1) }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!history.canGoForward)

            Divider()

            tabMenuItem(.home, key: "1")
            tabMenuItem(.library, key: "2")
            tabMenuItem(.playlists, key: "3")
            if showFoldersTab {
                tabMenuItem(.folders, key: "4")
            }

            Divider()

            // Newest first; the check marks the page on screen.
            ForEach(Array(history.pages.indices.reversed().prefix(15)), id: \.self) { index in
                Toggle(isOn: Binding(get: { index == history.index }, set: { _ in history.go(to: index) })) {
                    Text(history.pages[index].title)
                }
            }
        }
    }

    private func tabMenuItem(_ tab: Sections, key: KeyEquivalent) -> some View {
        Button(tab.label) { history.showTab.send(tab) }
            .keyboardShortcut(key, modifiers: .command)
    }

    // MARK: - Help Menu Commands
    
    @CommandsBuilder
    private func helpMenuCommands() -> some Commands {
        CommandGroup(replacing: .help) {
            projectHomepageMenuItem()
            licenseMenuItem()
            Divider()
            reportProblemMenuItem()
        }
    }

    private func reportProblemMenuItem() -> some View {
        Button {
            openWindow(id: "report-problem")
        } label: {
            menuItemLabel(String(localized: "Report a Problem…"), systemImage: "exclamationmark.bubble")
        }
    }
    
    private func projectHomepageMenuItem() -> some View {
        Button {
            if let url = URL(string: About.appWebsite) {
                NSWorkspace.shared.open(url)
            }
        } label: {
            Text("Project Homepage")
        }
    }
    
    private func licenseMenuItem() -> some View {
        Button {
            openWindow(id: "acknowledgements")
        } label: {
            Text("License & Acknowledgements")
        }
    }

    // MARK: - Helper Properties
    
    private var repeatModeLabel: String {
        switch appCoordinator.playlistManager.repeatMode {
        case .off: return String(localized: "Repeat: Off")
        case .one: return String(localized: "Repeat: Current Track")
        case .all: return String(localized: "Repeat: All")
        }
    }
}

/// Present only while the history button is turned on, so ⌘H otherwise stays "Hide".
private struct HistoryPanelMenuItem: View {
    @AppStorage(PlayHistory.enabledKey)
    private var playHistoryEnabled = false

    var body: some View {
        if playHistoryEnabled {
            Button("Playback History") {
                NotificationCenter.default.post(name: .toggleHistoryPanel, object: nil)
            }
            .keyboardShortcut("h", modifiers: .command)
        }
    }
}
