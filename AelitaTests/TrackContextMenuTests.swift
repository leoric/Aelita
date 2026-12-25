import Foundation
import Testing
@testable import Aelita

private extension Array where Element == ContextMenuItem {
    func item(_ title: String) -> ContextMenuItem? {
        first { $0.title == title }
    }

    func submenu(_ title: String) throws -> [ContextMenuItem] {
        guard case let .menu(_, _, items) = try #require(item(title)) else {
            Issue.record("\(title) is not a submenu")
            return []
        }
        return items
    }

    /// Runs the action of the button with this title, as choosing it in the menu would.
    func choose(_ title: String) throws {
        guard case let .button(_, _, _, action) = try #require(item(title)) else {
            Issue.record("\(title) is not a button")
            return
        }
        action()
    }
}

private final class Received: @unchecked Sendable {
    var userInfo: [AnyHashable: Any]?
}

/// Waits for work that a menu action starts in a `Task`.
@MainActor
private func eventually(_ condition: () -> Bool) async throws {
    for _ in 0..<100 where !condition() {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(condition())
}

extension SharedState {
    /// Only actions that stay inside the in-memory library are chosen here. Play, Reveal in
    /// Finder, Export and Delete would reach audio, Finder or panels.
    @MainActor
    @Suite
    struct TrackContextMenuTests {

        private func menu(
            _ fx: ViewFixture,
            for tracks: [Track],
            in context: TrackContextMenu.MenuContext = .library
        ) -> [ContextMenuItem] {
            TrackContextMenu.createMenuItems(
                for: tracks,
                playlistManager: fx.playlistManager,
                currentContext: context
            )
        }

        @Test
        func queueActionsEditAStandbyQueueWithoutStartingPlayback() async throws {
            let fx = try await ViewFixture()
            let (a, b, c) = (fx.tracks[0], fx.tracks[1], fx.tracks[2])
            // No cursor, so the queue is edited without touching the audio engine.
            fx.playlistManager.currentQueue = [a]
            fx.playlistManager.currentQueueIndex = -1

            try menu(fx, for: [b]).choose(String(localized: "Add to Queue"))
            try menu(fx, for: [c]).choose(String(localized: "Play Next"))

            #expect(fx.playlistManager.currentQueue.map(\.trackId) == [c, a, b].map(\.trackId))
        }

        @Test
        func goToSendsTheChosenFilter() async throws {
            let fx = try await ViewFixture()
            let received = Received()
            let observer = NotificationCenter.default.addObserver(
                forName: .goToLibraryFilter, object: nil, queue: nil
            ) { received.userInfo = $0.userInfo }
            defer { NotificationCenter.default.removeObserver(observer) }

            let goTo = try menu(fx, for: [fx.tracks[0]]).submenu(String(localized: "Go to"))
            let genre = LibraryFilterType.genres
            try goTo.choose("\(genre.pluralDisplayName): \(genre.localizedDisplay("Rock"))")

            #expect(received.userInfo?["filterType"] as? LibraryFilterType == .genres)
            #expect(received.userInfo?["filterValue"] as? String == "Rock")
        }

        @Test
        func newPlaylistOpensTheModalWithTheSelection() async throws {
            let fx = try await ViewFixture()
            let selection = Array(fx.tracks.prefix(2))

            try menu(fx, for: selection)
                .submenu(String(localized: "Add to Playlist"))
                .choose(String(localized: "New Playlist..."))

            #expect(fx.playlistManager.showingCreatePlaylistModal)
            #expect(fx.playlistManager.tracksToAddToNewPlaylist.count == 2)
        }

        @Test
        func selectionCanBeAddedToAndRemovedFromAPlaylist() async throws {
            let fx = try await ViewFixture()
            let selection = Array(fx.tracks.prefix(2))
            let playlist = fx.playlistManager.createRegularPlaylist(name: "Mix")
            // The playlist is saved in the background; wait for its row.
            try await eventually { fx.library.manager.loadAllPlaylists().contains { $0.id == playlist.id } }
            func count() -> Int? {
                fx.playlistManager.playlists.first { $0.id == playlist.id }?.trackCount
            }

            try menu(fx, for: selection)
                .submenu(String(localized: "Add to Playlist"))
                .choose("Mix")
            try await eventually { count() == 2 }

            try menu(fx, for: selection, in: .playlist(playlist))
                .choose(String(localized: "Remove from Playlist"))
            try await eventually { count() == 0 }
        }

        @Test
        func removeFromPlaylistIsOfferedOnlyInsideAPlaylist() async throws {
            let fx = try await ViewFixture()
            let title = String(localized: "Remove from Playlist")
            let playlist = Playlist(name: "Mix")

            for tracks in [[fx.tracks[0]], fx.tracks] {
                #expect(menu(fx, for: tracks).item(title) == nil)
                #expect(menu(fx, for: tracks, in: .playlist(playlist)).item(title) != nil)
            }
        }

        @Test
        func menusRender() async throws {
            let fx = try await ViewFixture()
            let items = menu(fx, for: [fx.tracks[0]])
                + TrackContextMenu.createPlayerViewMenuItems(
                    for: fx.tracks[0],
                    playlistManager: fx.playlistManager
                )
            for item in items {
                try await fx.render(ContextMenuItemView(item: item), width: 250, height: 40)
            }
        }
    }
}
