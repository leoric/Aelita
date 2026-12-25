import Foundation

/// Where a set of tracks live relative to each other and to the library folders.
///
/// Drives the delete confirmation: the shared location is shown to the user, and a
/// selection that shares nothing inside any library folder is flagged as unrelated.
struct TrackPathAnalysis: Equatable {
    /// The deepest directory that contains every track, or nil when they share nothing
    /// beyond the filesystem root.
    let commonDirectory: String?

    /// True when `commonDirectory` lies strictly inside one of the library folders, i.e.
    /// the tracks share at least one path component below the library folder's own.
    let sharesPathInsideLibraryFolder: Bool

    init(trackURLs: [URL], libraryFolderURLs: [URL]) {
        let directories = trackURLs.map { Self.components(of: $0.deletingLastPathComponent()) }
        guard var common = directories.first else {
            commonDirectory = nil
            sharesPathInsideLibraryFolder = false
            return
        }
        for other in directories.dropFirst() {
            let shared = zip(common, other).prefix { $0 == $1 }.count
            common = Array(common.prefix(shared))
        }

        commonDirectory = common.count > 1 ? NSString.path(withComponents: common) : nil
        sharesPathInsideLibraryFolder = libraryFolderURLs.contains { folder in
            let root = Self.components(of: folder)
            return common.count > root.count && common.starts(with: root)
        }
    }

    private static func components(of url: URL) -> [String] {
        url.standardizedFileURL.pathComponents
    }
}
