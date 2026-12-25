import Foundation
import Testing
@testable import Aelita

private let lyricsKey = "onlineLyricsEnabled"

extension SharedState {
    @Suite("Online lyrics")
    struct OnlineLyricsTests {
        private func fullTrack(_ library: TestLibrary, artist: String = "Artist") async throws -> FullTrack {
            let id = try library.addTrack("Title", album: "Album", artist: artist)
            return try #require(try await library.manager.getFullTracks(trackIds: [id]).first)
        }

        private func withLookup(
            enabled: Bool = true,
            _ answer: @escaping (StubNetwork.Sent) -> StubNetwork.Reply,
            _ body: () async throws -> Void
        ) async throws {
            let saved = SavedDefaults([lyricsKey])
            UserDefaults.standard.set(enabled, forKey: lyricsKey)
            StubNetwork.install(answer)
            defer {
                StubNetwork.remove()
                saved.restore()
            }
            try await body()
        }

        @Test("synced lyrics are preferred and stored with the track")
        func synced() async throws {
            let library = try TestLibrary()
            let track = try await fullTrack(library)
            try await withLookup({ _ in .json(["syncedLyrics": "[00:01.00]a", "plainLyrics": "a"]) }) {
                let lyrics = await LyricsManager.shared.fetchLyrics(for: track, using: library.manager)

                #expect(lyrics == "[00:01.00]a")
                #expect(StubNetwork.sent.first?.query["track_name"] == "Title")
                let stored = try await library.manager.getFullTracks(trackIds: [try #require(track.trackId)])
                #expect(stored.first?.extendedMetadata?.lyrics == "[00:01.00]a")
            }
        }

        @Test("when the album doesn't match, the search is repeated without it")
        func withoutAlbum() async throws {
            let library = try TestLibrary()
            let track = try await fullTrack(library)
            try await withLookup({ request in
                request.query["album_name"] == nil ? .json(["plainLyrics": "found"]) : .init(status: 404)
            }) {
                let lyrics = await LyricsManager.shared.fetchLyrics(for: track, using: library.manager)

                #expect(lyrics == "found")
                #expect(StubNetwork.sent.count == 2)
            }
        }

        @Test("untimed results are refused when only timed lyrics are wanted")
        func onlyTimed() async throws {
            let library = try TestLibrary()
            let track = try await fullTrack(library)
            try await withLookup({ _ in .json(["plainLyrics": "plain"]) }) {
                let lyrics = await LyricsManager.shared.fetchLyrics(
                    for: track, using: library.manager, onlyIfTimed: true
                )

                #expect(lyrics == nil)
            }
        }

        @Test("a server error, or an answer without lyrics, gives nothing")
        func failures() async throws {
            let library = try TestLibrary()
            let track = try await fullTrack(library)
            for reply in [StubNetwork.Reply(status: 500), .json([String: Any]()), .init(body: Data("junk".utf8))] {
                try await withLookup({ _ in reply }) {
                    #expect(await LyricsManager.shared.fetchLyrics(for: track, using: library.manager) == nil)
                }
            }
        }

        @Test("nothing is asked when lookups are off or the artist is unknown")
        func notAsked() async throws {
            let library = try TestLibrary()
            let known = try await fullTrack(library)
            let unknown = try await fullTrack(library, artist: "Unknown Artist")
            try await withLookup(enabled: false, { _ in .json([String: Any]()) }) {
                _ = await LyricsManager.shared.fetchLyrics(for: known, using: library.manager)
                #expect(StubNetwork.sent.isEmpty)
            }
            try await withLookup({ _ in .json([String: Any]()) }) {
                _ = await LyricsManager.shared.fetchLyrics(for: unknown, using: library.manager)
                #expect(StubNetwork.sent.isEmpty)
            }
        }
    }
}
