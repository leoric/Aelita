import Foundation

/// Spells the folders of a destination path the way the filesystem already has them.
///
/// Volumes are usually case-insensitive: "ERA/Album" and "Era/Album" are one place, and a file
/// moved to "ERA/Album/x.mp3" stays in the existing "Era" folder. The library has to record the
/// path with the spelling the folder really has, or a scan finds the file again under another
/// name and adds it as a new track without its statistics. Folders this run plans to create
/// are remembered too, so two spellings of one artist can't be planned side by side.
final class DestinationFolderResolver {
    private let listDirectory: (String) -> [String]
    private var listings: [String: [String]] = [:]
    private var spellings: [String: String] = [:]

    init(listDirectory: @escaping (String) -> [String] = { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }) {
        self.listDirectory = listDirectory
    }

    /// `relativePath` below `root` with every folder spelled as it exists, or as already planned.
    /// The last component, the file name, is left as it is.
    func resolve(_ relativePath: String, below root: URL) -> String {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var current = root.path
        var result: [String] = []

        for (index, part) in parts.enumerated() {
            if index == parts.count - 1 {
                result.append(part)
                break
            }
            let key = (current + "/" + part).lowercased()
            let spelling: String
            if let known = spellings[key] {
                spelling = known
            } else {
                let names = listing(of: current)
                spelling = names.first { $0 == part }
                    ?? names.first { $0.caseInsensitiveCompare(part) == .orderedSame }
                    ?? part
                spellings[key] = spelling
            }
            result.append(spelling)
            current += "/" + spelling
        }
        return result.joined(separator: "/")
    }

    /// `path`, which lies in `root`, spelled exactly as the filesystem has it, file name included.
    /// What the library records must be this, or a later scan sees the file as a different one.
    func onDiskPath(_ path: String, below root: String) -> String {
        guard path.hasPrefix(root + "/") else { return path }
        var current = root
        for part in path.dropFirst(root.count + 1).split(separator: "/").map(String.init) {
            let names = listing(of: current)
            let actual = names.first { $0 == part }
                ?? names.first { $0.caseInsensitiveCompare(part) == .orderedSame }
                ?? part
            current += "/" + actual
        }
        return current
    }

    private func listing(of directory: String) -> [String] {
        if let cached = listings[directory] { return cached }
        let names = listDirectory(directory)
        listings[directory] = names
        return names
    }
}
