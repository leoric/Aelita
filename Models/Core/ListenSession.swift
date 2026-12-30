import Foundation

/// One play of one track, as ListenBrainz sees it: when it started, how much
/// of it was actually heard, and whether it has been submitted.
struct ListenSession {
    /// Both services ask for half the track or this long, whichever comes first.
    static let maximumRequired: TimeInterval = 240

    let track: Track
    /// Identifies this listen's playback history entry.
    private(set) var historyKey = UUID()
    /// Set when this listen continues a history entry from an earlier launch.
    private(set) var historyStartedAt: Date?
    /// The last sampled playback position.
    private(set) var position: TimeInterval = 0
    /// The position last written to playback history; nil until there is an entry.
    var savedHistoryPosition: TimeInterval?
    private(set) var entryId: AudioEntryId
    private(set) var startedAt: Date?
    private(set) var heard: TimeInterval = 0
    private(set) var isSubmitted = false
    private(set) var isPlayCounted = false
    private var last: (position: TimeInterval, date: Date)?

    init(track: Track, entryId: AudioEntryId) {
        self.track = track
        self.entryId = entryId
    }

    /// Takes over the history entry written before the app was relaunched.
    mutating func continueHistory(key: UUID, startedAt: Date) {
        historyKey = key
        historyStartedAt = startedAt
        // Marks the entry as existing, and far enough behind that the first sample saves it.
        savedHistoryPosition = -.greatestFiniteMagnitude
    }

    /// The same listen, continuing under another engine entry.
    func moved(to entryId: AudioEntryId) -> ListenSession {
        var copy = self
        copy.entryId = entryId
        copy.interrupt()
        return copy
    }

    /// Call while the track is playing. Only movement that playback itself can explain
    /// counts, so seeking forward adds nothing.
    mutating func sample(position: TimeInterval, at date: Date, rate: Double = 1) {
        if startedAt == nil { startedAt = date }
        if let last {
            let moved = position - last.position
            if moved > 0, moved <= date.timeIntervalSince(last.date) * rate + 1 { heard += moved }
        }
        last = (position, date)
        self.position = position
    }

    /// The position is about to jump, or sampling stopped for a while.
    mutating func interrupt() {
        last = nil
    }

    /// True once, when the listener's play count rule is first met.
    mutating func claimPlayCount(length: TimeInterval, rule: PlayCountRule) -> Bool {
        guard !isPlayCounted, rule.isMet(heard: heard, length: length) else { return false }
        isPlayCounted = true
        return true
    }

    /// The play was counted before this session began.
    mutating func markPlayCounted() {
        isPlayCounted = true
    }

    /// True once, when enough of `length` seconds has been heard.
    mutating func claimSubmission(length: TimeInterval) -> Bool {
        guard !isSubmitted, length > 0, heard >= min(length / 2, Self.maximumRequired) else { return false }
        isSubmitted = true
        return true
    }
}
