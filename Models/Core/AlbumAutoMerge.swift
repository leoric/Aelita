import Foundation

/// What the automated album merge needs to know about one album. Plain values so the grouping
/// below can be tested without a database.
struct AlbumMergeInfo: Equatable {
    let id: Int64
    let title: String
    let normalizedTitle: String
    /// Artist the album is shown under, nil when it has none.
    let artistName: String?
    /// Normalized spellings of that artist ("A & B" also yields "A"). Two albums are by the same
    /// artist when these overlap.
    let artistKeys: Set<String>
    let trackCount: Int
    /// True when the album has tracks and every one of them carries the compilation flag.
    let isEntirelyCompilation: Bool
    /// Releases of different types are different releases, whatever their titles say.
    var releaseType: ReleaseType = .album
}

/// Why an album was grouped with the album it would be merged into.
enum AlbumAutoMergeReason: Equatable {
    case sameArtist
    case compilation
}

/// Albums that look like one album split in two, with the one the others fold into.
struct AlbumAutoMergeGroup: Identifiable, Equatable {
    struct Member: Identifiable, Equatable {
        let album: AlbumMergeInfo
        let reason: AlbumAutoMergeReason
        var id: Int64 { album.id }
    }

    let winner: AlbumMergeInfo
    let members: [Member]
    var id: Int64 { winner.id }
}

/// Request to review automatically detected duplicate albums, published by a menu command
/// and consumed by the auto-merge sheet.
struct AutoAlbumMergeRequest: Identifiable, Equatable {
    let id = UUID()
    let groups: [AlbumAutoMergeGroup]
}

enum AlbumAutoMerge {
    /// Two albums are merge candidates when their titles and release types match and either
    /// 1. their primary album artists match, or
    /// 2. every track on both albums is part of a compilation.
    ///
    /// Candidates are chained, so an album that matches any album in a group joins it. The album
    /// with the most tracks (ties: lowest id) is the one the others merge into.
    static func groups(from albums: [AlbumMergeInfo]) -> [AlbumAutoMergeGroup] {
        let unknownTitle = LibraryFilterType.albums.unknownPlaceholder
        var byTitle: [[String]: [AlbumMergeInfo]] = [:]
        for album in albums where !album.normalizedTitle.isEmpty && album.title != unknownTitle {
            byTitle[[album.normalizedTitle, album.releaseType.rawValue], default: []].append(album)
        }

        var result: [AlbumAutoMergeGroup] = []
        for bucket in byTitle.values where bucket.count > 1 {
            let sorted = bucket.sorted { $0.id < $1.id }
            var parent = Array(sorted.indices)

            func root(_ index: Int) -> Int {
                var node = index
                while parent[node] != node {
                    parent[node] = parent[parent[node]]
                    node = parent[node]
                }
                return node
            }
            func union(_ lhs: Int, _ rhs: Int) {
                let (a, b) = (root(lhs), root(rhs))
                if a != b { parent[max(a, b)] = min(a, b) }
            }

            // An album with no artist never matches on artist: nothing says it is the same album.
            var firstWithArtist: [String: Int] = [:]
            var firstCompilation: Int?
            for (index, album) in sorted.enumerated() {
                for key in album.artistKeys where !key.isEmpty {
                    if let first = firstWithArtist[key] {
                        union(first, index)
                    } else {
                        firstWithArtist[key] = index
                    }
                }
                if album.isEntirelyCompilation {
                    if let first = firstCompilation {
                        union(first, index)
                    } else {
                        firstCompilation = index
                    }
                }
            }

            var components: [Int: [AlbumMergeInfo]] = [:]
            for (index, album) in sorted.enumerated() {
                components[root(index), default: []].append(album)
            }
            for members in components.values where members.count > 1 {
                result.append(makeGroup(members))
            }
        }

        return result.sorted {
            let order = $0.winner.title.localizedCaseInsensitiveCompare($1.winner.title)
            return order == .orderedSame ? $0.winner.id < $1.winner.id : order == .orderedAscending
        }
    }

    private static func makeGroup(_ albums: [AlbumMergeInfo]) -> AlbumAutoMergeGroup {
        let ranked = albums.sorted {
            $0.trackCount != $1.trackCount ? $0.trackCount > $1.trackCount : $0.id < $1.id
        }
        let winner = ranked[0]
        let members = ranked.dropFirst().map { album -> AlbumAutoMergeGroup.Member in
            let sameArtist = !album.artistKeys.isDisjoint(with: winner.artistKeys)
            return .init(album: album, reason: sameArtist ? .sameArtist : .compilation)
        }
        return AlbumAutoMergeGroup(winner: winner, members: members)
    }
}
