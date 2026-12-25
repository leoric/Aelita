import Foundation

class ScrobbleManager: ObservableObject {
    // MARK: - Properties

    private let listenBrainz = ListenBrainzClient()

    /// Nil unless ListenBrainz is connected and enabled.
    private var listenBrainzToken: String? {
        guard UserDefaults.standard.bool(forKey: "listenBrainzEnabled") else { return nil }
        return ListenBrainzTokenStore.load()
    }

    // MARK: - Initialization

    init() {
        ListenBrainzTokenStore.migrateFromKeychainIfNeeded()
    }

    // MARK: - Public Methods
    
    /// Called when a track starts playing - sends "Now Playing" to ListenBrainz
    func trackStarted(_ track: Track) {
        guard let token = listenBrainzToken else { return }
        Task { await listenBrainz.submit(track, type: .playingNow, startedAt: nil, token: token) }
    }

    /// Called once per play, when half the track or four minutes have been heard.
    func trackListened(_ track: Track, startedAt: Date) {
        guard let token = listenBrainzToken else { return }
        Task { await listenBrainz.submit(track, type: .single, startedAt: startedAt, token: token) }
    }

    /// Re-sends "Now Playing" when submitting is enabled mid-track; otherwise it'd
    /// only update on the next track. trackStarted() self-guards, so it's a no-op
    /// when not applicable.
    func scrobblingEnabledDuringPlayback() {
        guard let playbackManager = AppCoordinator.shared?.playbackManager,
              playbackManager.isPlaying,
              let track = playbackManager.currentTrack else { return }
        trackStarted(track)
    }
}
