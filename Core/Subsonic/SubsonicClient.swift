//
// SubsonicClient
//
// The parts of the Subsonic API that Aelita needs.
//

import CryptoKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct SubsonicSong: Decodable, Equatable {
    let id: String
    let title: String
    var album: String?
    var artist: String?
    var displayAlbumArtist: String?
    var displayComposer: String?
    var albumId: String?
    var coverArt: String?
    var genre: String?
    var year: Int?
    var track: Int?
    var discNumber: Int?
    var duration: Double?
    var bitRate: Int?
    var samplingRate: Int?
    var channelCount: Int?
    var bitDepth: Int?
    var bpm: Int?
    var size: Int64?
    var suffix: String?

    /// The name of the song's cached file, which is what identifies its library track.
    var fileName: String { "\(id).\((suffix ?? "mp3").lowercased())" }
}

enum SubsonicError: LocalizedError {
    case invalidAddress
    case http(Int)
    case server(String)
    case unexpectedResponse

    var errorDescription: String? {
        switch self {
        case .invalidAddress: return "The server address is not a valid http or https URL"
        case .http(let status): return "The server answered with HTTP status \(status)"
        case .server(let message): return message
        case .unexpectedResponse: return "The server's answer was not understood"
        }
    }
}

struct SubsonicClient {
    let baseURL: URL
    let username: String
    let password: String

    private static let pageSize = 500

    /// Accepts `host:4533`, with or without a scheme, path or trailing slash.
    static func baseURL(from text: String) -> URL? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "http://" + text }
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false else { return nil }
        return url
    }

    func url(_ endpoint: String, _ parameters: [String: String] = [:]) throws -> URL {
        let salt = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let token = Insecure.MD5.hash(data: Data((password + salt).utf8))
            .map { String(format: "%02x", $0) }.joined()
        var all = ["u": username, "t": token, "s": salt, "v": "1.16.1", "c": "Aelita", "f": "json"]
        all.merge(parameters) { _, new in new }

        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("rest").appendingPathComponent(endpoint),
            resolvingAgainstBaseURL: false
        ) else { throw SubsonicError.invalidAddress }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        // Encoded by hand: `URLQueryItem` leaves "+", which servers read as a space.
        components.percentEncodedQuery = all.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&")
        guard let url = components.url else { throw SubsonicError.invalidAddress }
        return url
    }

    /// An HTTPS server must not redirect to plain HTTP, which would expose the request.
    /// A server reached over HTTP may redirect anywhere.
    static func allowsRedirect(from base: URL, to target: URL) -> Bool {
        base.scheme?.lowercased() != "https" || target.scheme?.lowercased() == "https"
    }

    private var redirectPolicy: AppInfo.RedirectPolicy {
        let base = baseURL
        return AppInfo.RedirectPolicy { Self.allowsRedirect(from: base, to: $0) }
    }

    func ping() async throws {
        _ = try await request("ping.view")
    }

    /// Every song on the server. Throws rather than return a partial list, because the
    /// caller removes library tracks that are not in it.
    func allSongs() async throws -> [SubsonicSong] {
        var songs: [SubsonicSong] = []
        var seen: Set<String> = []
        var offset = 0
        while true {
            // An empty query matches everything (OpenSubsonic, Navidrome).
            let body = try await request("search3.view", [
                "query": "", "artistCount": "0", "albumCount": "0",
                "songCount": String(Self.pageSize), "songOffset": String(offset)
            ])
            let page = body.searchResult3?.song ?? []
            let fresh = page.filter { seen.insert($0.id).inserted }
            songs += fresh
            // A server that ignores the offset would otherwise repeat one page forever.
            if page.isEmpty || fresh.isEmpty { return songs }
            offset += page.count
        }
    }

    /// The untranscoded file.
    func streamURL(songId: String) throws -> URL {
        try url("stream.view", ["id": songId, "format": "raw"])
    }

    func coverArt(id: String) async throws -> Data {
        let (data, response) = try await AppInfo.mediaSession.data(
            from: url("getCoverArt.view", ["id": id, "size": "1200"]), delegate: redirectPolicy
        )
        try Self.checkMedia(response)
        return data
    }

    /// Downloads a song to `destination`, which appears only once the file is complete.
    func download(songId: String, to destination: URL) async throws {
        let (temporary, response) = try await AppInfo.mediaSession.download(
            from: streamURL(songId: songId), delegate: redirectPolicy
        )
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Self.checkMedia(response)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    /// Errors arrive as a 200 with a JSON or XML body where the media was expected.
    static func checkMedia(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw SubsonicError.unexpectedResponse }
        guard http.statusCode == 200 else { throw SubsonicError.http(http.statusCode) }
        let type = http.mimeType?.lowercased() ?? ""
        if type.contains("json") || type.contains("xml") || type.hasPrefix("text/") {
            throw SubsonicError.unexpectedResponse
        }
    }

    // MARK: - JSON

    struct Body: Decodable {
        struct Failure: Decodable { let message: String? }
        struct SearchResult: Decodable { let song: [SubsonicSong]? }

        let status: String
        let error: Failure?
        let searchResult3: SearchResult?
    }

    private struct Envelope: Decodable {
        let response: Body
        enum CodingKeys: String, CodingKey { case response = "subsonic-response" }
    }

    static func decode(_ data: Data) throws -> Body {
        guard let body = try? JSONDecoder().decode(Envelope.self, from: data).response else {
            throw SubsonicError.unexpectedResponse
        }
        guard body.status == "ok" else {
            throw SubsonicError.server(body.error?.message ?? "Unknown server error")
        }
        return body
    }

    private func request(_ endpoint: String, _ parameters: [String: String] = [:]) async throws -> Body {
        let (data, response) = try await AppInfo.mediaSession.data(
            from: url(endpoint, parameters), delegate: redirectPolicy
        )
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw SubsonicError.http(http.statusCode)
        }
        return try Self.decode(data)
    }
}
