//
// Back and forward through the pages of the main window.
//

import Combine
import SwiftUI

/// Where the main window is: a tab and what that tab has selected.
struct NavigationPage {
    let tab: Sections
    var title: String
    var homeItem: HomeSidebarItem?
    var homeDetail: HomeDetailTarget?
    var homeRole: PinnedItem?
    var libraryType: LibraryFilterType?
    /// Nil for the "All" row.
    var libraryValue: String?
    var albumID: Int64?
    var playlistID: UUID?
    var folder: FolderNode?

    /// Two pages with the same key are the same place; titles and counts may differ.
    var key: String {
        switch tab {
        case .home:
            return "home|\(homeItem?.id.uuidString ?? "")|\(homeDetail?.id.uuidString ?? "")"
        case .library:
            return "library|\(libraryType?.rawValue ?? "")|\(libraryValue ?? "")|\(albumID ?? 0)"
        case .playlists:
            return "playlists|\(playlistID?.uuidString ?? "")"
        case .folders:
            return "folders|\(folder?.url.path ?? "")"
        }
    }
}

final class NavigationHistory: ObservableObject {
    static let shared = NavigationHistory()

    @Published private(set) var pages: [NavigationPage] = []
    @Published private(set) var index = 0
    /// Home's open detail page, which `HomeView` owns and reports here.
    @Published var homeDetail: HomeDetailTarget?
    var homeRole: PinnedItem?

    let restore = PassthroughSubject<NavigationPage, Never>()
    let showTab = PassthroughSubject<Sections, Never>()
    let showHomeDetail = PassthroughSubject<(HomeDetailTarget?, PinnedItem?), Never>()

    var canGoBack: Bool { index > 0 }
    var canGoForward: Bool { index < pages.count - 1 }

    func record(_ page: NavigationPage) {
        if pages.indices.contains(index), pages[index].key == page.key {
            pages[index] = page
            return
        }
        pages = Array(pages.prefix(index + 1).suffix(29)) + [page]
        index = pages.count - 1
    }

    func go(to target: Int) {
        guard pages.indices.contains(target), target != index else { return }
        index = target
        restore.send(pages[target])
    }
}

extension Notification.Name {
    static let toggleLyricsPanel = Notification.Name("ToggleLyricsPanel")
    static let toggleQueuePanel = Notification.Name("ToggleQueuePanel")
    static let toggleHistoryPanel = Notification.Name("ToggleHistoryPanel")
}

extension View {
    /// Records each page once it has settled, so the steps a tab switch or a restore goes
    /// through are not recorded as pages of their own.
    func tracksNavigation(
        _ page: NavigationPage,
        showTab: @escaping (Sections) -> Void,
        restore: @escaping (NavigationPage) -> Void
    ) -> some View {
        task(id: page.key) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            NavigationHistory.shared.record(page)
        }
        .onReceive(NavigationHistory.shared.showTab, perform: showTab)
        .onReceive(NavigationHistory.shared.restore, perform: restore)
    }
}
