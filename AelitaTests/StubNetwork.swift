import Foundation
@testable import Aelita

/// Answers every request made through `AppInfo.urlSession` or `AppInfo.mediaSession` from a closure, and records what
/// was asked. Nothing reaches the network. Only serialized suites may use it.
final class StubNetwork: URLProtocol {
    struct Reply {
        var status = 200
        var body = Data()
        var headers: [String: String] = [:]

        static func json(_ object: [String: Any], status: Int = 200) -> Reply {
            Reply(status: status, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
        }

        static func list(_ objects: [[String: Any]]) -> Reply {
            Reply(body: (try? JSONSerialization.data(withJSONObject: objects)) ?? Data())
        }
    }

    struct Sent {
        let url: URL
        let method: String
        let headers: [String: String]
        let body: Data

        var query: [String: String] { Sent.pairs(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems) }

        /// The fields of a form-encoded body.
        var form: [String: String] {
            var components = URLComponents()
            components.percentEncodedQuery = String(data: body, encoding: .utf8)?
                .replacingOccurrences(of: "+", with: "%20")
            return Sent.pairs(components.queryItems)
        }

        private static func pairs(_ items: [URLQueryItem]?) -> [String: String] {
            Dictionary((items ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: ((Sent) -> Reply)?
    nonisolated(unsafe) private static var log: [Sent] = []

    static var sent: [Sent] { lock.withLock { log } }

    static func install(_ answer: @escaping (Sent) -> Reply) {
        lock.withLock {
            handler = answer
            log = []
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubNetwork.self]
        AppInfo.sessionOverride = URLSession(configuration: configuration)
    }

    static func remove() {
        AppInfo.sessionOverride = nil
        lock.withLock { handler = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(buffer, count: count)
            }
            stream.close()
        }
        let sent = Sent(
            url: url, method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:], body: body
        )
        let reply = Self.lock.withLock { () -> Reply? in
            Self.log.append(sent)
            return Self.handler?(sent)
        } ?? Reply(status: 500)

        guard let response = HTTPURLResponse(
            url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
            headerFields: reply.headers.merging(["Content-Length": String(reply.body.count)]) { _, new in new }
        ) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Saves some preferences and restores them when asked.
struct SavedDefaults {
    private let values: [String: Any?]

    init(_ keys: [String]) {
        values = Dictionary(uniqueKeysWithValues: keys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
    }

    func restore() {
        for (key, value) in values {
            UserDefaults.standard.set(value, forKey: key)
        }
    }
}
