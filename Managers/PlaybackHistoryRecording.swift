//
// PlaybackManager class extension
//
// Writes the current listen to playback history, when the setting is on.
//

import Foundation

extension PlaybackManager {
    private static let historySaveInterval: TimeInterval = 10
    /// Remembers across a relaunch which history entry the current track belongs to.
    private static let historyEntryKey = "currentPlayHistoryEntry"

    /// - Parameters:
    ///   - force: Save the position now instead of waiting for the next interval.
    ///   - waitUntilDone: Write before returning, for app quit.
    func savePlayHistory(force: Bool = false, waitUntilDone: Bool = false) {
        guard PlayHistory.isEnabled, var session = listenSession, let startedAt = session.startedAt else { return }

        let length = session.track.duration
        let required = length > 0 ? min(PlayHistory.minimumListening, length / 2) : PlayHistory.minimumListening
        // An entry that already exists keeps following the position.
        guard session.savedHistoryPosition != nil || session.heard >= required else { return }

        if !force, let saved = session.savedHistoryPosition,
           abs(session.position - saved) < Self.historySaveInterval {
            return
        }

        session.savedHistoryPosition = session.position
        listenSession = session
        let playedAt = session.historyStartedAt ?? startedAt
        UserDefaults.standard.set(
            [
                "key": session.historyKey.uuidString,
                "path": session.track.url.path,
                "playedAt": playedAt
            ] as [String: Any],
            forKey: Self.historyEntryKey
        )
        libraryManager.databaseManager.savePlayHistory(
            key: session.historyKey,
            track: session.track,
            playedAt: playedAt,
            position: session.position,
            waitUntilDone: waitUntilDone
        )
    }

    /// Call before `newListen`, which forgets the entry.
    func storedHistoryEntry(for track: Track) -> (key: UUID, playedAt: Date)? {
        guard let stored = UserDefaults.standard.dictionary(forKey: Self.historyEntryKey),
              stored["path"] as? String == track.url.path,
              let key = (stored["key"] as? String).flatMap(UUID.init(uuidString:)),
              let playedAt = stored["playedAt"] as? Date else { return nil }
        return (key, playedAt)
    }

    func forgetHistoryEntry() {
        UserDefaults.standard.removeObject(forKey: Self.historyEntryKey)
    }
}
