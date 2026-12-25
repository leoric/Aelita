import Foundation

enum URLSchemeHandler {
    static func handle(_ url: URL) {
        guard url.scheme == AppInfo.urlScheme else { return }

        Logger.warning("URLSchemeHandler: Unknown callback - \(url.host ?? "nil")")
    }
}
