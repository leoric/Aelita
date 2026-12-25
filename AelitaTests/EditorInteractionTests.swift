import Foundation
import GRDB
import Testing
@testable import Aelita

/// Waits for work that is started in a `Task`.
@MainActor
private func expectSoon(_ condition: () -> Bool) async throws {
    for _ in 0..<100 where !condition() {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(condition())
}

private func rule(_ field: SmartField, _ condition: SmartPlaylistCriteria.Condition, _ value: String) -> EditableRule {
    EditableRule(field: field, condition: condition, value: value)
}

extension SharedState {
    @MainActor
    @Suite
    struct SmartPlaylistEditorTests {

        private func criteria(_ root: EditableGroup, limit: Int? = nil) -> SmartPlaylistCriteria? {
            SmartPlaylistEditorSheet.criteria(
                root: root,
                limit: limit,
                sortField: .title,
                sortAscending: false,
                autoUpdate: true
            )
        }

        private func titles(_ fx: ViewFixture, matching criteria: SmartPlaylistCriteria) async throws -> [String] {
            let playlist = Playlist(name: "Check", criteria: criteria, isUserEditable: true)
            return try await fx.library.manager.getTracksForSmartPlaylist(playlist).map(\.title).sorted()
        }

        @Test
        func incompleteRulesAreNotSaved() throws {
            #expect(criteria(EditableGroup()) == nil)

            let mixed = EditableGroup(rules: [rule(.title, .contains, "One"), rule(.artist, .contains, "  ")])
            let saved = try #require(criteria(mixed))
            #expect(saved.rules.map(\.value) == ["One"])
        }

        @Test
        func limitDecidesWhetherTheSortOptionsAreUsed() throws {
            let root = EditableGroup(rules: [rule(.title, .contains, "One")])

            let unlimited = try #require(criteria(root))
            #expect(unlimited.limit == nil)
            #expect(unlimited.sortBy == "dateAdded")
            #expect(unlimited.sortAscending)

            let limited = try #require(criteria(root, limit: 0))
            #expect(limited.limit == 1)
            #expect(limited.sortBy == SmartField.title.rawValue)
            #expect(!limited.sortAscending)
        }

        @Test
        func storedRulesSurviveARoundTripThroughTheEditor() throws {
            let original = SmartPlaylistCriteria.Rule(field: SmartField.title.rawValue, condition: .startsWith, value: "A")
            let group = EditableGroup(matchType: .any, rules: [EditableRule(rule: original)])

            let saved = try #require(criteria(group))
            #expect(saved.matchType == .any)
            #expect(saved.rules == [original])
        }

        @Test
        func creatingThenEditingSavesRulesThatMatchTheRightTracks() async throws {
            let fx = try await ViewFixture()
            func saved() -> Playlist? {
                fx.library.manager.loadAllPlaylists().first { $0.name.hasPrefix("Picked") }
            }

            let startsWithA = try #require(criteria(EditableGroup(rules: [rule(.title, .startsWith, "A ")])))
            SmartPlaylistEditorSheet.save(startsWithA, name: "  Picked  ", editingID: nil, into: fx.playlistManager)
            try await expectSoon { saved() != nil }
            let created = try #require(saved())
            #expect(created.name == "Picked")
            let stored = try #require(created.smartCriteria)
            let firstMatches = try await titles(fx, matching: stored)
            #expect(firstMatches == ["A One", "A Two"])

            let either = try #require(criteria(EditableGroup(
                matchType: .any,
                rules: [rule(.title, .equals, "B One")],
                groups: [EditableGroup(rules: [rule(.title, .equals, "C One")])]
            )))
            SmartPlaylistEditorSheet.save(either, name: "Picked again", editingID: created.id, into: fx.playlistManager)
            try await expectSoon { saved()?.name == "Picked again" && saved()?.smartCriteria == either }
            #expect(saved()?.id == created.id)
            let secondMatches = try await titles(fx, matching: either)
            #expect(secondMatches == ["B One", "C One"])
        }
    }

    /// These write tags into temporary copies of audio files, never into the library.
    @MainActor
    @Suite
    struct TagFormTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        private func fullTracks(_ files: TaggedFiles, _ tracks: [Track]) throws -> [FullTrack] {
            let stored = try files.library.queue.read { db in try FullTrack.fetchAll(db) }
            return tracks.compactMap { track in stored.first { $0.trackId == track.trackId } }
        }

        private func apply(_ edit: TagEdit, to tracks: [Track], in files: TaggedFiles) async {
            _ = await files.manager.applyTagEdit(edit, to: tracks)
            await files.manager.tagEditTail?.value
        }

        @Test
        func untouchedFieldsKeepTheirSeparateValues() async throws {
            let files = try TaggedFiles()
            let tracks = try await files.scan([.mp3, .flac])
            try #require(tracks.count == 2)
            files.manager.tracks = tracks
            await apply(TagEdit(title: "First", artist: "Shared"), to: [tracks[0]], in: files)
            await apply(TagEdit(title: "Second", artist: "Shared"), to: [tracks[1]], in: files)

            var form = TagForm(fullTracks: try fullTracks(files, tracks))
            #expect(form.mixedFields.contains(.title))
            #expect(!form.mixedFields.contains(.artist))
            #expect(!form.isDirty)

            form.set("Together", for: .album)
            #expect(form.pendingEdit == TagEdit(album: "Together"))
            await apply(form.pendingEdit, to: tracks, in: files)

            let after = try fullTracks(files, tracks)
            #expect(after.map(\.title) == ["First", "Second"])
            #expect(after.map(\.artist) == ["Shared", "Shared"])
            #expect(after.map(\.album) == ["Together", "Together"])
        }

        @Test
        func clearingValidatingAndReverting() async throws {
            let files = try TaggedFiles()
            let tracks = try await files.scan([.mp3])
            files.manager.tracks = tracks
            await apply(TagEdit(composer: "Someone"), to: tracks, in: files)
            var form = TagForm(fullTracks: try fullTracks(files, tracks))

            form.set("", for: .composer)
            #expect(form.clearedFields == [.composer])

            form.set("-1", for: .trackNumber)
            #expect(form.invalidFields == [.trackNumber])

            form.compilation = .on
            #expect(form.pendingEdit.compilation == true)

            form.revert()
            #expect(!form.isDirty)
            #expect(form.pendingEdit.isEmpty)
        }
    }

    @MainActor
    @Suite
    struct MergeSheetTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        private func count(_ sql: String, in fx: ViewFixture) throws -> Int {
            try fx.library.queue.read { db in try Int.fetchOne(db, sql: sql) ?? 0 }
        }

        private func tracksByArtist(_ name: String, in fx: ViewFixture) throws -> Int {
            try count("""
                SELECT COUNT(DISTINCT ta.track_id) FROM track_artists ta
                JOIN artists a ON a.id = ta.artist_id WHERE a.name = '\(name)'
                """, in: fx)
        }

        @Test
        func selectAllOnlyChangesTheRowsThatAreShown() {
            var selection = MergeSelection<Int>([9])

            selection.set(true, for: [1, 2])
            #expect(selection.containsAll([1, 2]))
            selection.set(false, for: [1, 2])
            #expect(selection.ids == [9])

            selection.toggle(9)
            #expect(selection.isEmpty)
            #expect(!selection.containsAll([]))
        }

        @Test
        func mergingArtistsMovesTheirTracksAndLosesNone() async throws {
            let fx = try await ViewFixture()
            let request = MergeRequest(kind: .artist, name: "Artist A")
            let candidates = fx.libraryManager.mergeCandidates(for: request, winnerAlbumId: nil)
            let selected = MergeEntitySheet.filter(candidates, matching: " artist b ")
            #expect(selected.map(\.name) == ["Artist B"])

            await fx.libraryManager.performMerge(request, selected: selected, newName: "Artist A", winnerAlbumId: nil)

            #expect(try count("SELECT COUNT(*) FROM tracks", in: fx) == 4)
            #expect(try tracksByArtist("Artist A", in: fx) == 3)
            #expect(try tracksByArtist("Artist B", in: fx) == 0)
        }

        @Test
        func mergingAlbumsLeavesOneAlbumWithEveryTrack() async throws {
            let fx = try await ViewFixture()
            let request = MergeRequest(kind: .album, name: "Greatest Hits")
            let winner = try #require(fx.libraryManager.albumWinnerId(for: request))
            let selected = fx.libraryManager
                .mergeCandidates(for: request, winnerAlbumId: winner)
                .filter { $0.name == "Greatest Hits" }
            #expect(selected.count == 1)

            await fx.libraryManager.performMerge(
                request, selected: selected, newName: "Greatest Hits", winnerAlbumId: winner
            )

            #expect(try count("SELECT COUNT(*) FROM tracks", in: fx) == 4)
            #expect(try count("SELECT COUNT(*) FROM tracks WHERE album_id = \(winner)", in: fx) == 3)
        }
    }
}
