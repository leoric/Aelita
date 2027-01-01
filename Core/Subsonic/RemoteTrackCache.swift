//
// RemoteTrackCache
//
// Local copies of server songs. The engine only queues local files gaplessly, so a server
// track is downloaded before it is handed over: the one being played and the one after it.
//
// A server track's library path is where its copy lives:
// `<root>/<account key>/<song id>.<suffix>`.
//

import CryptoKit
import Foundation

struct SubsonicAccount: Codable, Equatable, Identifiable {
    let key: String
    var address: URL
    var username: String

    var id: String { key }

    /// The same library account under new login details. The key stays, as track paths contain it.
    func updating(address: URL, username: String) -> SubsonicAccount {
        var account = self
        account.address = address
        account.username = username
        return account
    }

    var password: String? { KeychainManager.retrieve(key: passwordKey) }

    init(address: URL, username: String) {
        self.address = address
        self.username = username
        key = Insecure.MD5.hash(data: Data("\(username)@\(address.absoluteString)".utf8))
            .prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    var displayName: String { "Subsonic (\(username)@\(address.host ?? address.absoluteString))" }

    private static let defaultsKey = "subsonicAccounts"
    private var passwordKey: String { "subsonic-\(key)" }

    static var all: [SubsonicAccount] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return [] }
        return (try? JSONDecoder().decode([SubsonicAccount].self, from: data)) ?? []
    }

    private static func store(_ accounts: [SubsonicAccount]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(accounts), forKey: defaultsKey)
    }

    /// The account whose library folder or cached song `url` is.
    static func owning(_ url: URL) -> SubsonicAccount? {
        guard RemoteTrackCache.contains(url) else { return nil }
        let relative = url.standardizedFileURL.pathComponents
            .dropFirst(RemoteTrackCache.root.standardizedFileURL.pathComponents.count)
        return all.first { $0.key == relative.first }
    }

    var directory: URL { RemoteTrackCache.root.appendingPathComponent(key, isDirectory: true) }

    var client: SubsonicClient? {
        password.map {
            SubsonicClient(baseURL: address, username: username, password: $0)
        }
    }

    func save(password: String) -> Bool {
        guard KeychainManager.save(key: passwordKey, value: password) else { return false }
        Self.store(Self.all.filter { $0.key != key } + [self])
        return true
    }

    /// Forgets the account and deletes its cached songs.
    func remove() {
        _ = KeychainManager.delete(key: passwordKey)
        Self.store(Self.all.filter { $0.key != key })
        try? FileManager.default.removeItem(at: directory)
    }
}

actor RemoteTrackCache {
    static let shared = RemoteTrackCache()

    /// Total size the copies may reach before the least recently used are deleted.
    static let sizeLimit: Int64 = 4 << 30

    static let root: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Aelita", isDirectory: true)
            .appendingPathComponent("RemoteMusic", isDirectory: true)
    }()

    static func contains(_ url: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/")
    }

    /// Whether `url` can be opened now. Always true for anything that isn't a server song.
    static func isReady(_ url: URL) -> Bool {
        !contains(url) || FileManager.default.fileExists(atPath: url.path)
    }

    private var downloads: [URL: Task<Void, Error>] = [:]

    /// Makes `url` playable, joining a download already under way. `protected` are never
    /// evicted to make room.
    func fetch(_ url: URL, keeping protected: Set<URL> = []) async throws {
        if Self.isReady(url) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return
        }
        if let running = downloads[url] { return try await running.value }

        let task = Task {
            guard let client = SubsonicAccount.owning(url)?.client else {
                throw SubsonicError.server("The server account for this track is not set up")
            }
            try await client.download(songId: url.deletingPathExtension().lastPathComponent, to: url)
        }
        downloads[url] = task
        defer { downloads[url] = nil }
        try await task.value
        prune(keeping: protected.union([url]))
    }

    private func prune(keeping protected: Set<URL>) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(
            at: Self.root, includingPropertiesForKeys: keys
        ) else { return }
        var files: [(url: URL, size: Int64, used: Date)] = []
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else {
                continue
            }
            files.append((file, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast))
        }
        var total = files.reduce(0) { $0 + $1.size }
        let kept = Set(protected.map(\.standardizedFileURL.path))
        for file in files.sorted(by: { $0.used < $1.used }) {
            guard total > Self.sizeLimit else { break }
            guard !kept.contains(file.url.standardizedFileURL.path),
                  (try? FileManager.default.removeItem(at: file.url)) != nil else { continue }
            total -= file.size
        }
    }
}
