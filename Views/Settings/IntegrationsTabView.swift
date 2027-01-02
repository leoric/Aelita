import SwiftUI

struct IntegrationsTabView: View {
    @AppStorage("listenBrainzUsername")
    private var listenBrainzUsername: String = ""

    @AppStorage("listenBrainzEnabled")
    private var listenBrainzEnabled: Bool = false

    @AppStorage(ListenBrainzTokenStore.useKeychainKey)
    private var storeTokenInKeychain: Bool = false

    @State private var listenBrainzToken = ""
    @State private var isCheckingToken = false

    @AppStorage("onlineLyricsEnabled")
    private var onlineLyricsEnabled: Bool = false

    @AppStorage(AlbumArtworkFetcher.enabledKey)
    private var albumArtworkFetchEnabled: Bool = false

    @AppStorage("artistInfoFetchEnabled")
    private var artistInfoFetchEnabled: Bool = false

    @AppStorage("artistInfoPeriodicRefreshEnabled")
    private var artistInfoPeriodicRefreshEnabled: Bool = false

    @AppStorage("internetRadioEnabled")
    private var internetRadioEnabled: Bool = true

    @State private var showInternetRadioInfo = false

    @EnvironmentObject private var libraryManager: LibraryManager
    @State private var serverAddress = ""
    @State private var serverUsername = ""
    @State private var serverPassword = ""
    @State private var isConnectingServer = false
    @State private var serverError: String?
    @State private var serverToDisconnect: Folder?
    @State private var editedServer: Folder?
    @State private var editNeedingConfirmation: LibraryManager.SubsonicEdit?

    private let dependentIndent: CGFloat = 20

    var body: some View {
        Form {
            Section {
                listenBrainzSection
            } header: {
                Text("ListenBrainz")
            }

            Section {
                onlineFeaturesSection
            } header: {
                Text("Lyrics & Metadata")
            }

            Section {
                internetRadioSection
            } header: {
                Text("Internet Radio")
            }

            Section {
                subsonicSection
            } header: {
                Text("Subsonic / Navidrome")
            }
        }
        .formStyle(.grouped)
        .padding(5)
        .alert(
            "Disconnect Server",
            isPresented: .init(
                get: { serverToDisconnect != nil },
                set: { if !$0 { serverToDisconnect = nil } }
            ),
            presenting: serverToDisconnect
        ) { folder in
            Button("Cancel", role: .cancel) { }
            Button("Disconnect", role: .destructive) { disconnectServer(folder) }
        } message: { folder in
            Text("Remove \(folder.name) and its tracks from the library? Nothing is deleted on the server.")
        }
        .alert(
            "Some Tracks Will Be Removed",
            isPresented: .init(
                get: { editNeedingConfirmation != nil },
                set: { if !$0 { editNeedingConfirmation = nil } }
            ),
            presenting: editNeedingConfirmation
        ) { edit in
            Button("Cancel", role: .cancel) { }
            Button("Save Anyway", role: .destructive) { applyEdit(edit) }
        } message: { edit in
            // swiftlint:disable:next line_length
            Text("\(edit.missingTracks) of \(edit.totalTracks) tracks in your library aren't on this server. Saving removes them, along with their ratings, play counts and playlist entries.")
        }
    }

    // MARK: - ListenBrainz Section

    @ViewBuilder private var listenBrainzSection: some View {
        if listenBrainzUsername.isEmpty {
            HStack {
                SecureField("User token", text: $listenBrainzToken)
                    .onSubmit(connectListenBrainz)
                Button("Connect", action: connectListenBrainz)
                    .disabled(listenBrainzToken.isEmpty || isCheckingToken)
            }
            keychainToggle
            if let url = URL(string: ListenBrainzClient.settingsURL) {
                Link("Get your token from ListenBrainz", destination: url)
                    .font(.system(size: 11))
            }
        } else {
            HStack {
                Text("Connected as \(listenBrainzUsername)")
                Spacer()
                Button("Disconnect", role: .destructive, action: disconnectListenBrainz)
            }
            keychainToggle
            Toggle("Submit listens", isOn: $listenBrainzEnabled)
                .onChange(of: listenBrainzEnabled) { _, enabled in
                    if enabled {
                        AppCoordinator.shared?.scrobbleManager.scrobblingEnabledDuringPlayback()
                    }
                }
        }
    }

    private var keychainToggle: some View {
        Toggle(
            "Store token in macOS Keychain",
            isOn: Binding(get: { storeTokenInKeychain }, set: setTokenInKeychain)
        )
    }

    // MARK: - Subsonic Section

    /// The library folders that stand for a server. Empty when none is connected.
    private var serverFolders: [Folder] {
        libraryManager.folders.filter { SubsonicAccount.owning($0.url) != nil }
    }

    @ViewBuilder private var subsonicSection: some View {
        if serverFolders.isEmpty {
            TextField("Server address", text: $serverAddress, prompt: Text("https://music.example.com"))
            TextField("Username", text: $serverUsername)
            SecureField("Password", text: $serverPassword)
                .onSubmit(connectServer)
            HStack {
                if let serverError {
                    Text(serverError)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.red)
                }
                Spacer()
                Button("Connect", action: connectServer)
                    .disabled(serverAddress.isEmpty || serverUsername.isEmpty || serverPassword.isEmpty
                        || isConnectingServer)
            }
        } else {
            ForEach(serverFolders, id: \.url) { folder in
                HStack {
                    Text("Connected: \(folder.name)")
                    Spacer()
                    Button("Edit") { beginEditing(folder) }
                        .disabled(isServerLocked || isConnectingServer)
                    Button("Disconnect", role: .destructive) { serverToDisconnect = folder }
                        .disabled(isServerLocked || isConnectingServer)
                }
                if editedServer?.id == folder.id {
                    serverEditFields(folder)
                }
            }
        }
    }

    /// Library settings blocks folder removal at these times too.
    private var isServerLocked: Bool {
        libraryManager.isScanning || libraryManager.isConsolidating
    }

    @ViewBuilder
    private func serverEditFields(_ folder: Folder) -> some View {
        TextField("Server address", text: $serverAddress)
        TextField("Username", text: $serverUsername)
        SecureField("Password", text: $serverPassword, prompt: Text("Unchanged"))
            .onSubmit { saveEdit(of: folder) }
        HStack {
            if let serverError {
                Text(serverError)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.red)
            }
            Spacer()
            if isConnectingServer {
                ProgressView()
                    .controlSize(.small)
            }
            Button("Cancel", action: endEditing)
                .disabled(isConnectingServer)
            Button("Save") { saveEdit(of: folder) }
                .disabled(serverAddress.isEmpty || serverUsername.isEmpty || isServerLocked || isConnectingServer)
        }
    }

    private func beginEditing(_ folder: Folder) {
        guard let account = SubsonicAccount.owning(folder.url) else { return }
        serverAddress = account.address.absoluteString
        serverUsername = account.username
        serverPassword = ""
        serverError = nil
        editedServer = folder
    }

    private func endEditing() {
        editedServer = nil
        serverPassword = ""
        serverError = nil
    }

    private func saveEdit(of folder: Folder) {
        guard !isConnectingServer, !isServerLocked else { return }
        isConnectingServer = true
        serverError = nil
        Task { @MainActor in
            defer { isConnectingServer = false }
            do {
                let edit = try await libraryManager.checkSubsonicEdit(
                    of: folder, address: serverAddress, username: serverUsername, password: serverPassword
                )
                if edit.missingTracks > 0 {
                    editNeedingConfirmation = edit
                } else {
                    applyEdit(edit)
                }
            } catch {
                serverError = error.localizedDescription
            }
        }
    }

    private func applyEdit(_ edit: LibraryManager.SubsonicEdit) {
        Task { @MainActor in
            do {
                try await libraryManager.applySubsonicEdit(edit)
                endEditing()
            } catch {
                serverError = error.localizedDescription
            }
        }
    }

    private func disconnectServer(_ folder: Folder) {
        NotificationManager.shared.startActivity(String(localized: "Removing folder '\(folder.name)'…"))
        endEditing()
        // Takes the tracks, cached songs and saved password with it.
        libraryManager.removeFolder(folder)
    }

    private func connectServer() {
        guard !isConnectingServer, !serverAddress.isEmpty, !serverUsername.isEmpty else { return }
        isConnectingServer = true
        serverError = nil
        Task { @MainActor in
            defer { isConnectingServer = false }
            do {
                try await libraryManager.connectSubsonic(
                    address: serverAddress, username: serverUsername, password: serverPassword
                )
                serverPassword = ""
            } catch {
                serverError = error.localizedDescription
            }
        }
    }

    // MARK: - Online Features Section

    private var onlineFeaturesSection: some View {
        Group {
            Toggle("Fetch timed lyrics from internet when not available", isOn: $onlineLyricsEnabled)
                .help("Search for synced lyrics online when no local lyrics are found, and upgrade untimed lyrics to timed when available")

            Toggle("Fetch album artwork from internet", isOn: $albumArtworkFetchEnabled)
                .help("Download covers for albums that have none in their files or folder")
                .onChange(of: albumArtworkFetchEnabled) { _, enabled in
                    if enabled, let coordinator = AppCoordinator.shared {
                        AlbumArtworkFetcher.shared.fetchMissingArtwork(using: coordinator.libraryManager)
                    }
                }

            Toggle("Fetch artist image from internet", isOn: $artistInfoFetchEnabled)
                .help("Automatically download artist photos from online sources")
                .onChange(of: artistInfoFetchEnabled) { _, enabled in
                    if enabled, let coordinator = AppCoordinator.shared {
                        ArtistBioManager.shared.fetchMissingArtistImages(using: coordinator.libraryManager)
                    }
                }

            Toggle("Refresh artist image periodically", isOn: $artistInfoPeriodicRefreshEnabled)
                .disabled(!artistInfoFetchEnabled)
                .padding(.leading, dependentIndent)
                .onChange(of: artistInfoPeriodicRefreshEnabled) { _, enabled in
                    if enabled, let coordinator = AppCoordinator.shared {
                        ArtistBioManager.shared.fetchMissingArtistImages(using: coordinator.libraryManager)
                    }
                }
        }
    }

    private var internetRadioSection: some View {
        Toggle(isOn: $internetRadioEnabled) {
            HStack(spacing: 4) {
                Text("Enable Internet Radio streaming")

                Button {
                    showInternetRadioInfo.toggle()
                } label: {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showInternetRadioInfo, arrowEdge: .trailing) {
                    // swiftlint:disable:next line_length
                    Text("Existing station collections, including any pinned to Home, remain available and playable when Internet Radio streaming is disabled.")
                        .font(.system(size: 12))
                        .padding(10)
                        .frame(width: 260)
                }
            }
        }
    }

    // MARK: - Actions

    private func connectListenBrainz() {
        let token = listenBrainzToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !isCheckingToken else { return }
        isCheckingToken = true

        Task { @MainActor in
            defer { isCheckingToken = false }
            do {
                guard let userName = try await ListenBrainzClient().userName(forToken: token) else {
                    NotificationManager.shared.addMessage(.error, String(localized: "ListenBrainz rejected the token"))
                    return
                }
                guard ListenBrainzTokenStore.save(token) else {
                    NotificationManager.shared.addMessage(.error, String(localized: "Failed to save the ListenBrainz token"))
                    return
                }
                listenBrainzUsername = userName
                listenBrainzEnabled = true
                listenBrainzToken = ""
                NotificationManager.shared.addMessage(.info, String(localized: "Connected to ListenBrainz as \(userName)"))
            } catch {
                Logger.error("ListenBrainz: token check failed - \(error.localizedDescription)")
                NotificationManager.shared.addMessage(.error, String(localized: "Failed to connect to ListenBrainz"))
            }
        }
    }

    private func disconnectListenBrainz() {
        // Stay connected if the token is still there, so this can be tried again.
        guard ListenBrainzTokenStore.delete() else { return }
        listenBrainzUsername = ""
        listenBrainzEnabled = false
    }

    private func setTokenInKeychain(_ useKeychain: Bool) {
        if !ListenBrainzTokenStore.setUsesKeychain(useKeychain) {
            NotificationManager.shared.addMessage(.error, String(localized: "Failed to move the ListenBrainz token"))
        }
    }
}

#Preview {
    IntegrationsTabView()
        .frame(width: 600, height: 400)
}
