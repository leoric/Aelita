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
                navidromeSection
            } header: {
                Text("Navidrome / Subsonic")
            }
        }
        .formStyle(.grouped)
        .padding(5)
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

    // MARK: - Navidrome Section

    @ViewBuilder private var navidromeSection: some View {
        ForEach(SubsonicAccount.all.filter { account in
            libraryManager.folders.contains { $0.url.path == account.directory.path }
        }) { account in
            Text("Connected: \(account.displayName)")
        }
        TextField("Server address", text: $serverAddress, prompt: Text("https://music.example.com"))
        TextField("Username", text: $serverUsername)
        SecureField("Password", text: $serverPassword)
            .onSubmit(connectServer)
        HStack {
            Text(serverError ?? String(localized: "To sync or remove a server, use its folder in Library settings."))
                .font(.system(size: 11))
                .foregroundStyle(serverError == nil ? Color.secondary : Color.red)
            Spacer()
            Button("Connect", action: connectServer)
                .disabled(serverAddress.isEmpty || serverUsername.isEmpty || serverPassword.isEmpty
                    || isConnectingServer)
        }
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

            Toggle("Fetch artist image from internet", isOn: $artistInfoFetchEnabled)
                .help("Automatically download artist photos from online sources")
                .onChange(of: artistInfoFetchEnabled) { _, enabled in
                    if enabled, let coordinator = AppCoordinator.shared {
                        ArtistBioManager.shared.fetchMissingArtistImages(using: coordinator.libraryManager)
                    }
                }

            Toggle("Refresh image periodically", isOn: $artistInfoPeriodicRefreshEnabled)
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
