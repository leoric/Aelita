import SwiftUI
import Testing
import ViewInspector
@testable import Aelita

/// Presses the controls of the player bar and the playlist sidebar. Nothing here starts
/// audio or opens a window: Play, Previous and Next are only checked while disabled, and
/// Mini Player is never pressed with something to play.

private final class ValueBox<Value>: @unchecked Sendable {
    var value: Value

    init(_ value: Value) {
        self.value = value
    }

    var binding: Binding<Value> {
        Binding(get: { self.value }, set: { self.value = $0 })
    }
}

extension SharedState {
    @MainActor
    @Suite
    struct PlayerBarButtonTests {

        private func button(
            _ name: String,
            in bar: PlayerView
        ) throws -> InspectableView<ViewType.Button> {
            try bar.inspect().find(viewWithAccessibilityIdentifier: "player.\(name)").button()
        }

        private func withPlayerBar(
            _ fx: ViewFixture,
            sidebar: ValueBox<RightSidebarContent> = ValueBox(RightSidebarContent.none),
            settings: [String: Any] = [:],
            _ body: (PlayerView) throws -> Void
        ) async throws {
            var live: PlayerView?
            var bar = PlayerView(rightSidebarContent: sidebar.binding)
            bar.didAppear = { live = $0 }
            try await fx.render(bar, width: 1400, height: 120, settings: settings) { _ in
                try body(try #require(live))
            }
        }

        @Test
        func transportIsDisabledWithNothingToPlay() async throws {
            let fx = try await ViewFixture()
            try await withPlayerBar(fx) { bar in
                for name in ["shuffle", "previous", "playPause", "next", "repeat",
                             "immersive", "miniPlayer", "lyrics"] {
                    let isDisabled = try button(name, in: bar).isDisabled()
                    #expect(isDisabled, "\(name)")
                }
            }
        }

        @Test
        func shuffleAndRepeat() async throws {
            let fx = try await ViewFixture()
            fx.selectFirstTrack()
            try await withPlayerBar(fx) { bar in
                try button("shuffle", in: bar).tap()
                #expect(fx.playlistManager.isShuffleEnabled)
                try button("shuffle", in: bar).tap()
                #expect(!fx.playlistManager.isShuffleEnabled)

                var modes: [RepeatMode] = []
                for _ in 0..<3 {
                    try button("repeat", in: bar).tap()
                    modes.append(fx.playlistManager.repeatMode)
                }
                #expect(modes == [.all, .one, .off])
            }
        }

        @Test
        func muteRestoresTheEarlierVolume() async throws {
            let fx = try await ViewFixture()
            fx.playbackManager.setVolume(0.6)
            try await withPlayerBar(fx) { bar in
                try button("volume", in: bar).tap()
                #expect(fx.playbackManager.volume == 0)
                try button("volume", in: bar).tap()
                #expect(fx.playbackManager.volume == 0.6)
            }
        }

        @Test
        func queueAndLyricsToggleTheSidebar() async throws {
            let fx = try await ViewFixture()
            fx.selectFirstTrack()
            let sidebar = ValueBox(RightSidebarContent.none)
            try await withPlayerBar(fx, sidebar: sidebar) { bar in
                try button("queue", in: bar).tap()
                #expect(sidebar.value == .queue)
                try button("lyrics", in: bar).tap()
                #expect(sidebar.value == .lyrics)
                try button("lyrics", in: bar).tap()
                #expect(sidebar.value == RightSidebarContent.none)
            }
        }

        @Test
        func followPlaybackAndImmersive() async throws {
            let fx = try await ViewFixture()
            fx.selectFirstTrack()
            let requests = ValueBox(0)
            let observer = NotificationCenter.default.addObserver(
                forName: .toggleImmersivePlayer, object: nil, queue: nil
            ) { _ in requests.value += 1 }
            defer { NotificationCenter.default.removeObserver(observer) }

            try await withPlayerBar(fx, settings: ["selectionFollowsPlayback": false]) { bar in
                try button("followPlayback", in: bar).tap()
                #expect(UserDefaults.standard.bool(forKey: "selectionFollowsPlayback"))
                try button("immersive", in: bar).tap()
                #expect(requests.value == 1)
            }
        }
    }

    @MainActor
    @Suite
    struct PlaylistSidebarButtonTests {

        private func withSidebar(
            _ fx: ViewFixture,
            selection: ValueBox<Playlist?> = ValueBox(nil),
            _ body: (PlaylistSidebarView) throws -> Void
        ) async throws {
            var live: PlaylistSidebarView?
            var sidebar = PlaylistSidebarView(selectedPlaylist: selection.binding)
            sidebar.didAppear = { live = $0 }
            try await fx.render(sidebar, width: 260, settings: ["internetRadioEnabled": true]) { _ in
                try body(try #require(live))
            }
        }

        /// A regular playlist that has reached the database.
        private func savedPlaylist(_ fx: ViewFixture) async throws -> Playlist {
            let playlist = fx.playlistManager.createRegularPlaylist(name: "Mix")
            for _ in 0..<150 where !isStored(playlist, fx) {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(isStored(playlist, fx))
            return playlist
        }

        private func isStored(_ playlist: Playlist, _ fx: ViewFixture) -> Bool {
            fx.library.manager.loadAllPlaylists().contains { $0.id == playlist.id }
        }

        private func choose(
            _ title: String,
            for playlist: Playlist,
            in sidebar: PlaylistSidebarView
        ) throws {
            let items = sidebar.playlistMenuItems(for: PlaylistSidebarItem(playlist: playlist))
            let item = try #require(items.first { $0.title == title })
            guard case let .button(_, _, _, action) = item else {
                Issue.record("\(title) is not a button")
                return
            }
            action()
        }

        @Test
        func createMenuOpensTheMatchingEditor() async throws {
            let fx = try await ViewFixture()
            try #require(fx.libraryManager.hasLocalMusic)
            try await withSidebar(fx) { sidebar in
                try sidebar.inspect().find(button: "New Playlist").tap()
                #expect(fx.playlistManager.showingRegularPlaylistEditor)
                try sidebar.inspect().find(button: "New Smart Playlist").tap()
                #expect(fx.playlistManager.showingSmartPlaylistEditor)
                try sidebar.inspect().find(button: "New Station Collection").tap()
                #expect(fx.playlistManager.showingStationCollectionEditor)
            }
        }

        @Test
        func clickingARowSelectsThatPlaylist() async throws {
            let fx = try await ViewFixture()
            let playlist = try await savedPlaylist(fx)
            let selection = ValueBox<Playlist?>(nil)
            try await withSidebar(fx, selection: selection) { sidebar in
                try sidebar.inspect()
                    .find(viewWithAccessibilityIdentifier: "sidebar-row-Mix")
                    .callOnTapGesture()
                #expect(selection.value?.id == playlist.id)
            }
        }

        @Test
        func deleteAsksFirstAndCanBeCancelled() async throws {
            let fx = try await ViewFixture()
            let playlist = try await savedPlaylist(fx)
            let selection = ValueBox<Playlist?>(playlist)
            let delete = String(localized: "Delete")

            try await withSidebar(fx, selection: selection) { sidebar in
                try choose(delete, for: playlist, in: sidebar)
                try sidebar.inspect().zStack().alert().actions().find(button: "Cancel").tap()
                #expect(isStored(playlist, fx))
                #expect(selection.value != nil)

                try choose(delete, for: playlist, in: sidebar)
                #expect(isStored(playlist, fx), "Nothing is deleted before the confirmation")
                try sidebar.inspect().zStack().alert().actions().find(button: "Delete").tap()
                #expect(selection.value == nil)
            }

            for _ in 0..<150 where isStored(playlist, fx) {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!isStored(playlist, fx))
        }

        @Test
        func builtInPlaylistsCannotBeDeleted() async throws {
            let fx = try await ViewFixture()
            let builtIn = try #require(fx.playlistManager.playlists.first { !$0.isUserEditable })
            try await withSidebar(fx) { sidebar in
                let titles = sidebar.playlistMenuItems(for: PlaylistSidebarItem(playlist: builtIn)).map(\.title)
                #expect(!titles.contains(String(localized: "Delete")))
                #expect(!titles.contains(String(localized: "Edit")))
            }
        }
    }
}
