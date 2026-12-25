//
// Finds the folders Explr created, and the tracks in them.
//

import Foundation
import GRDB

extension DatabaseManager {
    /// The newest folder of each kind at the root of a watched folder, in kind order.
    /// "Newest" is by when its tracks were added to the library, not by name.
    func exploreFolders() -> [ExploreFolderInfo] {
        do {
            return try dbQueue.read { db in
                let roots = try String.fetchAll(db, sql: "SELECT path FROM folders")
                var newest: [ExploreFolderKind: ExploreFolderInfo] = [:]

                for kind in ExploreFolderKind.allCases {
                    // top-level folder path -> (tracks, newest added)
                    var groups: [String: (count: Int, added: Date)] = [:]
                    for root in roots {
                        let rows = try Row.fetchAll(
                            db,
                            sql: """
                                SELECT path, date_added FROM tracks
                                WHERE is_duplicate = 0 AND path LIKE ? ESCAPE '\\'
                                """,
                            arguments: [kind.likePattern(root: root)]
                        )
                        for row in rows {
                            let path: String = row["path"]
                            let storedAdded: Date? = row["date_added"]
                            let added = storedAdded ?? .distantPast
                            guard path.hasPrefix(root + "/") else { continue }
                            let relative = path.dropFirst(root.count + 1)
                            guard let top = relative.split(separator: "/", maxSplits: 1).first,
                                  ExploreFolderKind.kind(forFolderName: String(top)) == kind else { continue }
                            let key = root + "/" + String(top)
                            let current = groups[key] ?? (0, .distantPast)
                            groups[key] = (current.count + 1, max(current.added, added))
                        }
                    }
                    let best = groups.max { lhs, rhs in
                        lhs.value.added != rhs.value.added
                            ? lhs.value.added < rhs.value.added
                            : lhs.key < rhs.key
                    }
                    if let best {
                        newest[kind] = ExploreFolderInfo(
                            kind: kind,
                            folderName: (best.key as NSString).lastPathComponent,
                            path: best.key,
                            trackCount: best.value.count,
                            newestTrackAdded: best.value.added
                        )
                    }
                }
                return ExploreFolderKind.allCases.compactMap { newest[$0] }
            }
        } catch {
            Logger.error("Failed to find Explore folders: \(error)")
            return []
        }
    }

    /// Every track below `folderPath`, sub-folders included (Explr files tracks as
    /// `Artist/Album/Track`).
    func getTracksBelowFolderPath(_ folderPath: String) -> [Track] {
        let escaped = folderPath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        do {
            var tracks = try dbQueue.read { db in
                try Track.lightweightRequest()
                    .filter(sql: "path LIKE ? ESCAPE '\\'", arguments: ["\(escaped)/%"])
                    .order(Track.Columns.title)
                    .fetchAll(db)
            }
            populateAlbumArtworkForTracks(&tracks)
            return tracks
        } catch {
            Logger.error("Failed to fetch tracks below folder path: \(error)")
            return []
        }
    }
}
