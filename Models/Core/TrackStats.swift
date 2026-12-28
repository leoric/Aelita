import Foundation

/// Listening statistics as stored in audio files.
///
/// When reading, `nil` means the file doesn't say. When writing, `nil` means "leave it
/// alone", a rating of 0 clears the rating and `false` removes the favorite mark.
struct TrackStats {
    var rating: Int?
    var playCount: Int?
    var lastPlayed: Date?
    var isFavorite: Bool?

    static func string(from date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    /// Accepts ISO 8601 and the "yyyy-MM-dd HH:mm:ss" local time some players write.
    static func date(from string: String) -> Date? {
        if let date = ISO8601DateFormatter().date(from: string) { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: string)
    }

    /// A play count from a file tag, bounded so that adding plays to it can't overflow.
    static func playCount(from string: String?) -> Int? {
        string.flatMap { Int($0) }.map { min(max($0, 0), Int(Int32.max)) }
    }

    /// Maps a RATING / `rate` value, either 1-5 or up to 100, onto 1-5 stars.
    static func stars(from string: String?) -> Int? {
        guard let string, let value = Int(string), value > 0, value <= 100 else { return nil }
        return value <= 5 ? value : min(max((value + 10) / 20, 1), 5)
    }
}
