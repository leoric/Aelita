//
// ExploreFolderKind
//
// Explr (a separate app) downloads recommended music into folders at the root of a watched
// folder, named after the playlist: "Weekly-Exploration-2026-Week48", "Daily-Jams-2026-12-20"...
// Aelita never talks to Explr; it only recognises those folders by name.
//

import Foundation

enum ExploreFolderKind: String, CaseIterable {
    case weeklyExploration = "weekly-exploration"
    case weeklyJams = "weekly-jams"
    case dailyJams = "daily-jams"
    case onRepeat = "on-repeat"
    case freshReleases = "fresh-releases"

    var displayName: String {
        switch self {
        case .weeklyExploration: return String(localized: "Weekly Exploration")
        case .weeklyJams: return String(localized: "Weekly Jams")
        case .dailyJams: return String(localized: "Daily Jams")
        case .onRepeat: return String(localized: "On Repeat")
        case .freshReleases: return String(localized: "Fresh Releases")
        }
    }

    /// SF Symbol for the Home sidebar row.
    var icon: String {
        switch self {
        case .weeklyExploration: return "safari.fill"
        case .weeklyJams: return "music.quarternote.3"
        case .dailyJams: return "sun.max.fill"
        case .onRepeat: return "repeat"
        case .freshReleases: return "leaf.fill"
        }
    }

    /// Words of the folder name's start, lowercased.
    private var words: [String] { rawValue.split(separator: "-").map(String.init) }

    /// Splits a name into lowercase words, treating every non-alphanumeric run as a separator,
    /// so "Weekly-Exploration", "weekly exploration" and "Weekly_Exploration" are alike.
    static func words(in name: String) -> [String] {
        name.lowercased()
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
    }

    /// The kind a folder name starts with, if any.
    static func kind(forFolderName name: String) -> ExploreFolderKind? {
        let nameWords = words(in: name)
        return allCases.first { kind in
            let prefix = kind.words
            return nameWords.count >= prefix.count && Array(nameWords.prefix(prefix.count)) == prefix
        }
    }

    /// What follows the kind in the folder name ("2026 Week48"), for the sidebar's second line.
    static func suffix(ofFolderName name: String, kind: ExploreFolderKind) -> String? {
        let rest = words(in: name).dropFirst(kind.words.count)
        guard !rest.isEmpty else { return nil }
        return rest.joined(separator: " ")
    }

    /// SQL LIKE pattern (use with `ESCAPE '\'`) for tracks below a top-level folder of this kind
    /// inside `root`. `_` is a single-character wildcard, so "-", " " and "_" all match.
    func likePattern(root: String) -> String {
        let escapedRoot = root
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        let name = words.joined(separator: "_")
        return "\(escapedRoot)/\(name)%/%"
    }
}

/// The newest folder of one kind.
struct ExploreFolderInfo: Equatable {
    let kind: ExploreFolderKind
    let folderName: String
    let path: String
    let trackCount: Int
    let newestTrackAdded: Date

    /// "2026 Week48 · 30 songs"
    var detail: String {
        let songs = String(localized: "\(trackCount) tracks")
        guard let suffix = ExploreFolderKind.suffix(ofFolderName: folderName, kind: kind) else { return songs }
        return "\(suffix) · \(songs)"
    }
}
