import Foundation

/// MusicBrainz allows one request per second, counted across everything the app asks it.
actor MusicBrainzThrottle {
    static let shared = MusicBrainzThrottle()

    private static let interval: TimeInterval = 1.1
    private var nextSlot = Date.distantPast

    func wait() async {
        let now = Date()
        let slot = max(now, nextSlot)
        // Reserved before suspending, so concurrent callers queue up behind each other.
        nextSlot = slot.addingTimeInterval(Self.interval)
        let delay = slot.timeIntervalSince(now)
        if delay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }
}
