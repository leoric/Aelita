import Foundation

/// The two calls of the ListenBrainz API that scrobbling needs, and token validation.
/// https://listenbrainz.readthedocs.io/en/latest/users/api/core.html
struct ListenBrainzClient {
    static let baseURL = "https://api.listenbrainz.org/1/"
    static let settingsURL = "https://listenbrainz.org/settings/"

    enum ListenType: String {
        case playingNow = "playing_now"
        case single
    }

    /// The body of `submit-listens`. A "playing now" notice must not carry a time.
    static func payload(for track: Track, type: ListenType, startedAt: Date?) -> [String: Any] {
        var info: [String: Any] = [
            "media_player": About.appTitle,
            "submission_client": About.appTitle,
            "submission_client_version": AppInfo.version
        ]
        if track.duration > 0 { info["duration_ms"] = Int(track.duration * 1000) }
        if let number = track.trackNumber { info["tracknumber"] = number }

        var metadata: [String: Any] = [
            "artist_name": track.artist,
            "track_name": track.title,
            "additional_info": info
        ]
        if track.album != "Unknown Album" { metadata["release_name"] = track.album }

        var listen: [String: Any] = ["track_metadata": metadata]
        if type == .single, let startedAt { listen["listened_at"] = Int(startedAt.timeIntervalSince1970) }

        return ["listen_type": type.rawValue, "payload": [listen]]
    }

    /// The account name the token belongs to, or nil if the server rejects it.
    func userName(forToken token: String) async throws -> String? {
        let json = try await send(request("validate-token", token: token))
        guard json["valid"] as? Bool == true else { return nil }
        return json["user_name"] as? String
    }

    func submit(_ track: Track, type: ListenType, startedAt: Date?, token: String) async {
        do {
            var request = try request("submit-listens", token: token)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(
                withJSONObject: Self.payload(for: track, type: type, startedAt: startedAt)
            )
            let json = try await send(request)
            if json["status"] as? String == "ok" {
                Logger.info("ListenBrainz: sent \(type.rawValue) - \(track.artist) - \(track.title)")
            } else {
                Logger.error("ListenBrainz: \(type.rawValue) failed - \(json["error"] as? String ?? "unknown error")")
            }
        } catch {
            Logger.error("ListenBrainz: request failed - \(error.localizedDescription)")
        }
    }

    private func request(_ path: String, token: String) throws -> URLRequest {
        guard let url = URL(string: Self.baseURL + path) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(AppInfo.userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    private func send(_ request: URLRequest) async throws -> [String: Any] {
        let (data, _) = try await AppInfo.urlSession.data(for: request)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        return json
    }
}
