import Foundation

/// Statistics as the library holds them. Every field has a value.
struct LibraryStats: Equatable {
    var rating = 0
    var playCount = 0
    var lastPlayed: Date?
    var isFavorite = false
}

/// Which side wins when the library and a file both changed since they were last in sync.
enum ConflictPolicy: String {
    case library, file
}

enum StatsChange {
    case rating(Int)
    case favorite(Bool)
    case played(Date)

    func apply(to stats: inout LibraryStats) {
        switch self {
        case .rating(let rating): stats.rating = rating
        case .favorite(let isFavorite): stats.isFavorite = isFavorite
        case .played(let date):
            stats.playCount += 1
            stats.lastPlayed = date
        }
    }
}

/// Three-way merge of the library (`library`), the file (`file`) and what the file held
/// the last time the two were compared (`base`). A field the file doesn't have never
/// erases anything.
enum StatsReconciler {
    static func merge(
        library: LibraryStats,
        base: TrackStats,
        file: TrackStats,
        policy: ConflictPolicy
    ) -> LibraryStats {
        func pick<Value: Equatable>(_ ours: Value, _ base: Value, _ theirs: Value?) -> Value {
            guard let theirs, theirs != base, theirs != ours else { return ours }
            if ours == base { return theirs }
            return policy == .library ? ours : theirs
        }

        var merged = library
        merged.rating = pick(library.rating, base.rating ?? 0, file.rating)
        merged.isFavorite = pick(library.isFavorite, base.isFavorite ?? false, file.isFavorite)

        if let count = file.playCount {
            if let base = base.playCount, count > base, library.playCount > base, count != library.playCount {
                // Played on both sides since the last sync: add up both.
                merged.playCount = library.playCount + (count - base)
            } else {
                merged.playCount = max(library.playCount, count)
            }
        }

        merged.lastPlayed = [library.lastPlayed, file.lastPlayed].compactMap { $0 }.max()
        return merged
    }

    /// The fields to write so that `file` matches `stats`.
    static func differences(from file: TrackStats, to stats: LibraryStats) -> TrackStats {
        var out = TrackStats()
        if (file.rating ?? 0) != stats.rating { out.rating = stats.rating }
        if (file.playCount ?? 0) != stats.playCount { out.playCount = stats.playCount }
        if (file.isFavorite ?? false) != stats.isFavorite { out.isFavorite = stats.isFavorite }
        if let date = stats.lastPlayed, !isSame(file.lastPlayed, date) { out.lastPlayed = date }
        return out
    }

    /// Whether the file states something that is no longer true.
    static func isStale(_ file: TrackStats, comparedTo stats: LibraryStats) -> Bool {
        (file.rating.map { $0 != stats.rating } ?? false)
            || (file.playCount.map { $0 != stats.playCount } ?? false)
            || (file.isFavorite.map { $0 != stats.isFavorite } ?? false)
            || (file.lastPlayed != nil && !isSame(file.lastPlayed, stats.lastPlayed))
    }

    /// Files store whole seconds.
    private static func isSame(_ first: Date?, _ second: Date?) -> Bool {
        guard let first, let second else { return first == nil && second == nil }
        return abs(first.timeIntervalSince(second)) < 1
    }
}
