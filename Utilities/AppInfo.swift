import Foundation

enum AppInfo {
    // The contact URL stays the repository: it's where a service operator who
    // takes issue with our requests would come to reach us.
    static let userAgent = "\(About.appTitle)/\(AppInfo.version) (\(About.appRepository))"

    // MARK: - Version Information

    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    }

    static var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    }

    static var versionWithBuild: String {
        if version == build {
            return version
        } else {
            return "\(version) (\(build))"
        }
    }

    /// Full OS version including the build number, e.g. "macOS 14.5.1 (23F79)".
    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        var version = "\(v.majorVersion).\(v.minorVersion)"
        if v.patchVersion > 0 { version += ".\(v.patchVersion)" }
        if let build = sysctlString("kern.osversion"), !build.isEmpty {
            return "macOS \(version) (\(build))"
        }
        return "macOS \(version)"
    }

    /// Reads a string-valued `sysctl` (e.g. "hw.model", "kern.osversion").
    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    // MARK: - App Information

    static var name: String {
        Bundle.main.infoDictionary?["CFBundleName"] as? String ?? About.appTitle
    }

    static var bundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? About.bundleIdentifier
    }

    /// The app's registered URL scheme from Info.plist
    /// "aelita-debug" for dev build and "aelita" for prod
    static var urlScheme: String {
        let types = Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]]
        let scheme = types?
            .compactMap { ($0["CFBundleURLSchemes"] as? [String])?.first }
            .first
        return scheme ?? "aelita"
    }

    // MARK: - Networking

    enum Endpoint: String {
        case report = "Report"
        case radioBrowser = "RadioBrowser"
    }

    /// A service URL from Info.plist's `Endpoints`. https only: ATS is off process-wide for
    /// radio, so nothing else would stop a mistyped http address carrying keys or user data.
    static func endpoint(_ endpoint: Endpoint) -> URL? {
        let endpoints = Bundle.main.object(forInfoDictionaryKey: "Endpoints") as? [String: String]
        guard let string = endpoints?[endpoint.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !string.isEmpty else { return nil }
        guard let url = URL(string: string), url.scheme?.lowercased() == "https", url.host() != nil else {
            Logger.error("Endpoint '\(endpoint.rawValue)' must be an https URL; ignoring it")
            return nil
        }
        return url
    }

    /// The session every request goes through, apart from those to the person's own servers.
    static var urlSession: URLSession { sessionOverride ?? standardSession }

    /// For the person's own servers, where a whole song over a slow link can outlast the
    /// limits of `urlSession`. It keeps the system's timeouts. Callers pass a redirect policy.
    static var mediaSession: URLSession { sessionOverride ?? standardMediaSession }

    /// Set by tests to answer requests without a network. Only serialized tests may change it.
    nonisolated(unsafe) static var sessionOverride: URLSession?

    /// Refuses https->http redirects for everything sent through it. ATS used to guarantee
    /// that until the radio feature turned it off process-wide, and credential-bearing
    /// requests (ListenBrainz token, TMDB bearer) go this way. A per-task delegate
    /// overrides it where a caller needs something stricter or different.
    private static let standardSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        // Tests never reach real sites. One that needs a reply installs its own stub.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            config.protocolClasses = [OfflineProtocol.self]
        }
        return URLSession(configuration: config, delegate: RedirectPolicy.httpsOnly, delegateQueue: nil)
    }()

    private static let standardMediaSession: URLSession = {
        let config = URLSessionConfiguration.default
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            config.protocolClasses = [OfflineProtocol.self]
        }
        return URLSession(configuration: config)
    }()

    /// Fails every request as if there were no network.
    private final class OfflineProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
        override func stopLoading() {}
    }

    /// Applies a destination test to each redirect hop. A per-task delegate, so the shared
    /// session keeps its behaviour for every request that doesn't ask for this.
    final class RedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        /// Refuses any hop that would leave TLS.
        static let httpsOnly = RedirectPolicy { $0.scheme?.lowercased() == "https" }

        /// Refuses every redirect. For a request whose body is private, staying on TLS is
        /// not enough: a 307/308 to another https origin would replay it, headers included.
        static let none = RedirectPolicy { _ in false }

        private let allows: @Sendable (URL) -> Bool

        init(allows: @escaping @Sendable (URL) -> Bool) {
            self.allows = allows
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let url = request.url, allows(url) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    // MARK: - Build Information

    static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// Whether this is the real shipping app, as opposed to a dev build running
    /// under `org.Aelita.debug`. Unlike `isDebugBuild` this isn't compile-time:
    /// `build-installer.sh --dev` produces an optimized Release build that still
    /// uses the dev bundle identifier, and therefore its own library data.
    static var isProductionBuild: Bool {
        bundleIdentifier == About.bundleIdentifier
    }
}
