//
// PlaybackManager class extension
//
// Writes the current listen to playback history, when the setting is on.
//

import Foundation

extension PlaybackManager {
    private static let historySaveInterval: TimeInterval = 10

    /// - Parameters:
    ///   - force: Save the position now instead of waiting for the next interval.
    ///   - waitUntilDone: Write before returning, for app quit.
    func savePlayHistory(force: Bool = false, waitUntilDone: Bool = false) {
        guard PlayHistory.isEnabled, var session = listenSession, let startedAt = session.startedAt else { return }

        let length = session.track.duration
        let required = length > 0 ? min(PlayHistory.minimumListening, length / 2) : PlayHistory.minimumListening
        guard session.heard >= required else { return }

        if !force, let saved = session.savedHistoryPosition,
           abs(session.position - saved) < Self.historySaveInterval {
            return
        }

        session.savedHistoryPosition = session.position
        listenSession = session
        libraryManager.databaseManager.savePlayHistory(
            key: session.historyKey,
            track: session.track,
            playedAt: startedAt,
            position: session.position,
            waitUntilDone: waitUntilDone
        )
    }
}
