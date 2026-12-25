import SwiftUI
import Testing
import ViewInspector
@testable import Aelita

/// These press the real controls of views that are on screen (in a transparent window, far
/// outside every display) and check what was saved.

private final class Flag: @unchecked Sendable {
    var isSet = true
}

extension SharedState {
    @MainActor
    @Suite
    struct ButtonWiringTests {

        init() { ArtistParser.setLibraryArtists([:]) }

        private func expectSoon(_ condition: () -> Bool) async throws {
            for _ in 0..<150 where !condition() {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(condition())
        }

        private func nameField(
            of sheet: SmartPlaylistEditorSheet
        ) throws -> InspectableView<ViewType.TextField> {
            try sheet.inspect().find(PlaylistNameField.self).find(ViewType.TextField.self)
        }

        private func footerButton<V: View>(
            _ title: String,
            of view: V
        ) throws -> InspectableView<ViewType.Button> {
            try view.inspect().find(PlaylistEditorFooter.self).find(button: title)
        }

        // MARK: - Smart playlist editor

        @Test
        func createNeedsANameAndThenSavesAndCloses() async throws {
            let fx = try await ViewFixture()
            let presented = Flag()
            var live: SmartPlaylistEditorSheet?
            var sheet = SmartPlaylistEditorSheet(
                isPresented: Binding(get: { presented.isSet }, set: { presented.isSet = $0 }),
                editingPlaylist: nil,
                startingRules: EditableGroup(rules: [EditableRule(field: .title, condition: .startsWith, value: "A ")])
            )
            sheet.didAppear = { live = $0 }
            let create = String(localized: "Create")

            try await fx.render(sheet, width: 720, height: 700) { _ in
                let view = try #require(live)
                #expect(try footerButton(create, of: view).isDisabled())

                try nameField(of: view).setInput("Starts with A")
                try footerButton(create, of: view).tap()
            }

            #expect(!presented.isSet)
            try await expectSoon {
                fx.library.manager.loadAllPlaylists().contains { $0.name == "Starts with A" }
            }
        }

        @Test
        func saveUpdatesThePlaylistBeingEdited() async throws {
            let fx = try await ViewFixture()
            let original = fx.playlistManager.createSmartPlaylist(
                name: "Before",
                criteria: SmartPlaylistCriteria(
                    matchType: .all,
                    rules: [SmartPlaylistCriteria.Rule(field: "title", condition: .contains, value: "One")],
                    groups: [],
                    limit: nil,
                    sortBy: "dateAdded",
                    sortAscending: true,
                    autoUpdate: true
                )
            )
            func saved() -> Playlist? {
                fx.library.manager.loadAllPlaylists().first { $0.id == original.id }
            }
            try await expectSoon { saved() != nil }

            var live: SmartPlaylistEditorSheet?
            var sheet = SmartPlaylistEditorSheet(isPresented: .constant(true), editingPlaylist: original)
            sheet.didAppear = { live = $0 }

            try await fx.render(sheet, width: 720, height: 700) { _ in
                let view = try #require(live)
                try nameField(of: view).setInput("After")
                // By label: "Update automatically" is higher in the tree and would be found first.
                try view.inspect()
                    .find(ViewType.Toggle.self, where: { try $0.labelView().text().string() == "Limit to" })
                    .tap()
                try footerButton(String(localized: "Save"), of: view).tap()
            }

            try await expectSoon { saved()?.name == "After" && saved()?.smartCriteria?.limit == 25 }
            #expect(saved()?.smartCriteria?.autoUpdate == true)
        }

        // MARK: - Tag editor

        /// A tag editor over one temporary MP3 that has the title "Before".
        private func taggedEditor() async throws -> (files: TaggedFiles, editor: TrackTagEditor) {
            let files = try TaggedFiles()
            let tracks = try await files.scan([.mp3])
            files.manager.tracks = tracks
            _ = await files.manager.applyTagEdit(TagEdit(title: "Before"), to: tracks)
            await files.manager.tagEditTail?.value
            let fullTracks = try storedTracks(files)
            return (files, TrackTagEditor(tracks: tracks, fullTracks: fullTracks, onApplied: {}))
        }

        private func storedTracks(_ files: TaggedFiles) throws -> [FullTrack] {
            try files.library.queue.read { db in try FullTrack.fetchAll(db) }
        }

        @Test
        func revertDiscardsAndSaveWrites() async throws {
            let fx = try await ViewFixture()
            let (files, unhooked) = try await taggedEditor()
            var editor = unhooked
            var live: TrackTagEditor?
            editor.didAppear = { live = $0 }
            let compilation = "Part of a compilation"
            let revert = String(localized: "Revert")

            try await fx.render(editor.environmentObject(files.manager), width: 360) { _ in
                let view = try #require(live)
                #expect(throws: (any Error).self) { try view.inspect().find(button: revert) }

                try view.inspect().find(button: compilation).tap()
                try view.inspect().find(button: revert).tap()
                #expect(throws: (any Error).self) { try view.inspect().find(button: revert) }

                try view.inspect().find(button: compilation).tap()
                try view.inspect().find(button: String(localized: "Save")).tap()
            }

            try await expectSoon { (try? storedTracks(files).first?.compilation) == true }
            await files.manager.tagEditTail?.value
        }

        @Test
        func removingATagAsksFirst() async throws {
            let fx = try await ViewFixture()
            let (files, unhooked) = try await taggedEditor()
            var editor = unhooked
            var live: TrackTagEditor?
            editor.didAppear = { live = $0 }

            try await fx.render(editor.environmentObject(files.manager), width: 360) { _ in
                let view = try #require(live)
                try view.inspect().find(viewWithAccessibilityIdentifier: "tag-title").callOnTapGesture()
                try view.inspect().find(ViewType.TextField.self).setInput("")
                try view.inspect().find(button: String(localized: "Save")).tap()

                // Nothing is written until the question is answered.
                #expect(try storedTracks(files).first?.title == "Before")
                try view.inspect().vStack().alert().actions()
                    .find(button: String(localized: "Remove"))
                    .tap()
            }

            try await expectSoon { (try? storedTracks(files).first?.title) != "Before" }
            await files.manager.tagEditTail?.value
        }

        // MARK: - Merge sheet

        @Test
        func mergeAsksFirstAndThenMerges() async throws {
            let fx = try await ViewFixture()
            let request = MergeRequest(kind: .artist, name: "Artist A")
            fx.libraryManager.pendingMergeRequest = request
            var live: MergeEntitySheet?
            var sheet = MergeEntitySheet(request: request)
            sheet.didAppear = { live = $0 }
            let merge = String(localized: "Merge")

            try await fx.render(sheet, width: 640, height: 700) { _ in
                let view = try #require(live)
                // The search starts as the invoked name, which hides the other artists.
                try view.inspect().find(MergeSearchBox.self).find(ViewType.TextField.self).setInput("")
                #expect(try footerButton(merge, of: view).isDisabled())

                try view.inspect()
                    .find(MergeCandidateRow.self, containing: "Artist B")
                    .find(ViewType.Toggle.self)
                    .tap()
                try footerButton(merge, of: view).tap()

                #expect(fx.libraryManager.pendingMergeRequest != nil)
                try view.inspect().vStack().confirmationDialog().actions()
                    .find(button: merge)
                    .tap()
            }

            try await expectSoon { fx.libraryManager.pendingMergeRequest == nil }
            let names = fx.libraryManager.mergeCandidates(for: request, winnerAlbumId: nil).map(\.name)
            #expect(!names.contains("Artist B"))
            #expect(names.contains("Artist C"))
        }
    }
}
