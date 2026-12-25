import Foundation

/// When "Count track as played at its end" is off: a play is counted once this share of the
/// track or four minutes of it have been heard, whichever comes first.
struct PlayCountRule: Equatable {
    static let atEndKey = "countPlayAtEnd"
    static let percentKey = "countPlayAfterPercent"
    static let percentRange = 50...100

    let percent: Int

    /// Out-of-range values are pulled back to the limits.
    init(percent: Int) {
        self.percent = min(max(percent, Self.percentRange.lowerBound), Self.percentRange.upperBound)
    }

    /// Nil when plays are only counted at the end of a track, which is the default.
    static func current(_ defaults: UserDefaults = .standard) -> PlayCountRule? {
        guard defaults.object(forKey: atEndKey) as? Bool == false else { return nil }
        // A missing value reads as 0, which becomes the lower limit.
        return PlayCountRule(percent: defaults.integer(forKey: percentKey))
    }

    func isMet(heard: TimeInterval, length: TimeInterval) -> Bool {
        length > 0 && (heard >= ListenSession.maximumRequired || heard >= length * Double(percent) / 100)
    }
}
