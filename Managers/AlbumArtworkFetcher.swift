//
//  AlbumArtworkFetcher.swift
//  Aelita
//
//  Fills in missing album covers: from a cover file in the album's folder when there is
//  one, otherwise from the Cover Art Archive, found through MusicBrainz.
//

import Foundation

class AlbumArtworkFetcher {
    static let shared = AlbumArtworkFetcher()

    static let enabledKey = "albumArtworkFetchEnabled"

    private enum API {
        static let searchURL = "https://musicbrainz.org/ws/2/release-group/"
        static let coverURL = "https://coverartarchive.org/release-group/"
        static let candidateLimit = 5
    }

    /// How long before an album that had no cover online is looked up again.
    private static let retryInterval: TimeInterval = 30 * 24 * 60 * 60

    /// Readable so tests can wait for a run to finish.
    private(set) var fetchTask: Task<Void, Never>?

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    private init() {}

    private struct Update {
        let albumId: Int64
        let trackId: Int64
        let data: Data
    }

    private enum Outcome {
        case found(Data, url: String)
        case missing
        case transientFailure
    }

    private enum LocalCover {
        case found(URL)
        case none
        /// A folder couldn't be read (a disconnected drive), so nothing is known about it.
        case unknown
    }

    // MARK: - Fetching

    func fetchMissingArtwork(using libraryManager: LibraryManager) {
        fetchTask?.cancel()

        let databaseManager = libraryManager.databaseManager

        fetchTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }

            let albums = databaseManager.getAlbumsNeedingArtwork(
                retryBefore: Date().addingTimeInterval(-Self.retryInterval)
            )

            var pending: [Update] = []
            var lastUIUpdate = Date.distantPast
            let maxConsecutiveFailures = 10
            var consecutiveFailures = 0

            for album in albums {
                if Task.isCancelled { break }

                var image: (data: Data, url: String?)?

                // The folder is always checked first; the network is only used when it has no cover.
                switch Self.localCover(in: album.folders) {
                case .found(let file):
                    if let data = Self.readCover(file) { image = (data, nil) }
                case .unknown:
                    break
                case .none:
                    // After repeated failures stop going online, but keep applying local covers.
                    guard self.isEnabled, consecutiveFailures < maxConsecutiveFailures,
                          let artist = album.artist else { break }
                    let outcome = await self.fetchCover(title: album.title, artist: artist)
                    if Task.isCancelled { break }
                    switch outcome {
                    case .found(let data, let url):
                        consecutiveFailures = 0
                        image = (data, url)
                    case .missing:
                        consecutiveFailures = 0
                        databaseManager.markAlbumArtworkChecked(albumId: album.id)
                    case .transientFailure:
                        consecutiveFailures += 1
                    }
                }

                if let image,
                   let compressed = ImageUtils.compressImage(from: image.data, source: image.url ?? album.title),
                   databaseManager.storeMissingAlbumArtwork(compressed, albumId: album.id, url: image.url) {
                    pending.append(Update(albumId: album.id, trackId: album.trackId, data: compressed))
                }

                if !pending.isEmpty && Date().timeIntervalSince(lastUIUpdate) >= 5 {
                    await self.publish(pending, using: libraryManager)
                    pending.removeAll()
                    lastUIUpdate = Date()
                }
            }

            // Covers already stored are shown even when a newer run replaced this one.
            if !pending.isEmpty {
                await self.publish(pending, using: libraryManager)
            }
        }
    }

    // MARK: - Local Files

    private static func localCover(in folders: Set<URL>) -> LocalCover {
        var directories: [URL] = []
        for folder in folders.sorted(by: { $0.path < $1.path }) {
            guard (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) != nil else {
                return .unknown
            }
            directories.append(folder)
            // In `Album/CD1/track` the cover usually sits in `Album`.
            if isDiscFolder(folder.lastPathComponent) {
                directories.append(folder.deletingLastPathComponent())
            }
        }
        for directory in directories {
            if let file = AlbumArtFormat.coverFiles(in: directory).first { return .found(file) }
        }
        return .none
    }

    static func isDiscFolder(_ name: String) -> Bool {
        name.range(of: #"^(cd|disc|disk)[ ._-]*\d+$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func readCover(_ file: URL) -> Data? {
        guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              size <= AlbumArtFormat.maxArtworkSize else { return nil }
        return try? Data(contentsOf: file)
    }

    // MARK: - MusicBrainz / Cover Art Archive

    private func fetchCover(title: String, artist: String) async -> Outcome {
        do {
            for id in try await releaseGroupIds(title: title, artist: artist) {
                let url = "\(API.coverURL)\(id)/front-1200"
                if let data = try await downloadCover(url) { return .found(data, url: url) }
            }
            return .missing
        } catch {
            if !Task.isCancelled {
                Logger.warning("Album artwork lookup failed for '\(title)': \(error.localizedDescription)")
            }
            return .transientFailure
        }
    }

    /// Release groups whose title and artist both match. A wrong cover is worse than none,
    /// so there is no partial matching.
    private func releaseGroupIds(title: String, artist: String) async throws -> [String] {
        let name = Self.searchTitle(title)
        guard var components = URLComponents(string: API.searchURL) else { return [] }
        components.queryItems = [
            URLQueryItem(
                name: "query",
                value: "releasegroup:\"\(Self.escaped(name))\" AND artist:\"\(Self.escaped(artist))\""
            ),
            URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "limit", value: String(API.candidateLimit))
        ]
        guard let url = components.url else { return [] }

        var request = URLRequest(url: url)
        request.setValue(AppInfo.userAgent, forHTTPHeaderField: "User-Agent")

        await MusicBrainzThrottle.shared.wait()
        let (data, response) = try await AppInfo.urlSession.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let groups = json["release-groups"] as? [[String: Any]] else {
            throw URLError(.badServerResponse)
        }

        let titleKey = DatabaseManager.folderKey(name)
        let artistKey = DatabaseManager.folderKey(artist)
        return groups.compactMap { group in
            guard let id = group["id"] as? String,
                  let found = group["title"] as? String,
                  DatabaseManager.folderKey(found) == titleKey,
                  let credits = group["artist-credit"] as? [[String: Any]],
                  credits.contains(where: { credit in
                      (credit["name"] as? String).map(DatabaseManager.folderKey) == artistKey
                  }) else { return nil }
            return id
        }
    }

    /// Nil when the release group has no front cover.
    private func downloadCover(_ urlString: String) async throws -> Data? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.setValue(AppInfo.userAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await AppInfo.urlSession.data(for: request, delegate: HTTPSRedirect())
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return data.count <= AlbumArtFormat.maxArtworkSize ? data : nil
        case 404: return nil
        default: throw URLError(.badServerResponse)
        }
    }

    /// The archive may redirect to plain http, which the shared session refuses.
    private final class HTTPSRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            var secured = request
            if let url = request.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                components.scheme = "https"
                secured.url = components.url
            }
            completionHandler(secured)
        }
    }

    /// Drops the store suffix that MusicBrainz titles don't carry.
    static func searchTitle(_ title: String) -> String {
        title.replacingOccurrences(
            of: #"\s*(-\s*(single|ep)|[\(\[](single|ep)[\)\]])\s*$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    private static func escaped(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    // MARK: - UI Updates

    @MainActor
    private func publish(_ updates: [Update], using libraryManager: LibraryManager) {
        for update in updates {
            libraryManager.updateAlbumEntityArtwork(albumId: update.albumId, artworkData: update.data)
            AppCoordinator.shared?.playbackManager.installCover(
                update.data,
                trackId: update.trackId,
                albumId: update.albumId
            )
        }

        do {
            let added = try libraryManager.databaseManager.artworkReferences(
                trackIds: [], albumIds: Set(updates.map(\.albumId))
            )
            TrackArtworkCache.shared.addCovers(added)
            NotificationCenter.default.post(name: .trackCoversAdded, object: Set(added.keys))
        } catch {
            Logger.error("Failed to look up the new covers: \(error)")
        }

        NotificationCenter.default.post(name: .libraryDataDidChange, object: nil)
    }
}
