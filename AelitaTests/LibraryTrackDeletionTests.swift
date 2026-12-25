import Foundation
import GRDB
import Testing
@testable import Aelita

extension SharedState {
    @Suite("Library track deletion")
    struct LibraryTrackDeletionTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        /// A manager holding `count` tracks in memory, as the All Tracks view would.
        @MainActor
        private func loaded(_ count: Int) async throws -> (library: TestLibrary, manager: LibraryManager, tracks: [Track]) {
            let library = try TestLibrary()
            for index in 0..<count { try library.addTrack("Track \(index)") }
            let manager = library.libraryManager()
            await HideDuplicatesSetting.withAsync(false) {
                manager.loadMusicLibrary()
                await manager.loadAllTracks()
            }
            return (library, manager, manager.tracks)
        }

        private func remaining(_ library: TestLibrary) throws -> Int {
            try library.libInt("SELECT COUNT(*) FROM tracks")
        }

        @Test("deleting removes the tracks from the database and from every list in memory")
        @MainActor
        func deleteKeepingFiles() async throws {
            let (library, manager, tracks) = try await loaded(3)
            manager.searchResults = tracks
            manager.discoverTracks = tracks
            let doomed = Array(tracks.prefix(2))
            let doomedIds = Set(doomed.compactMap(\.trackId))

            await HideDuplicatesSetting.withAsync(false) {
                await manager.deleteTracks(doomed, mode: .keepFiles)
            }

            #expect(try remaining(library) == 1)
            // The reload a deletion schedules may already have emptied these lists; either way
            // the deleted tracks must be gone from all of them.
            for list in [manager.tracks, manager.searchResults, manager.discoverTracks] {
                #expect(Set(list.compactMap(\.trackId)).isDisjoint(with: doomedIds))
            }
        }

        @Test("the folder's stored track count follows the deletion")
        @MainActor
        func folderCountUpdated() async throws {
            let (library, manager, tracks) = try await loaded(3)
            #expect(manager.folders.count == 1)

            await HideDuplicatesSetting.withAsync(false) {
                await manager.deleteTracks(Array(tracks.prefix(2)), mode: .keepFiles)
            }

            let folder = try #require(library.manager.getAllFolders().first)
            #expect(folder.trackCount == 1)
        }

        @Test("a deletion announces the ids that went")
        @MainActor
        func deletionNotification() async throws {
            final class Box: @unchecked Sendable { var ids: Set<Int64> = [] }
            let box = Box()
            let observer = NotificationCenter.default.addObserver(forName: .tracksRemovedFromLibrary, object: nil, queue: nil) { note in
                if let ids = note.userInfo?["trackIds"] as? Set<Int64> { box.ids.formUnion(ids) }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            let (_, manager, tracks) = try await loaded(2)
            let ids = Set(tracks.compactMap(\.trackId))

            await HideDuplicatesSetting.withAsync(false) {
                await manager.deleteTracks(tracks, mode: .keepFiles)
            }

            #expect(box.ids.isSuperset(of: ids))
        }

        @Test("a track given twice is deleted once")
        @MainActor
        func duplicatesInInput() async throws {
            let (library, manager, tracks) = try await loaded(2)
            let first = try #require(tracks.first)

            await HideDuplicatesSetting.withAsync(false) {
                await manager.deleteTracks([first, first, first], mode: .keepFiles)
            }

            #expect(try remaining(library) == 1)
        }

        @Test("tracks that were never saved and an empty list delete nothing")
        @MainActor
        func nothingToDelete() async throws {
            let (library, manager, _) = try await loaded(2)

            await manager.deleteTracks([makeTrack(title: "Unsaved")], mode: .keepFiles)
            await manager.deleteTracks([], mode: .keepFiles)

            #expect(try remaining(library) == 2)
            #expect(manager.tracks.count == 2)
        }

        @Test("moving to the Bin counts files that are already gone as removed")
        @MainActor
        func moveToBinWithMissingFiles() async throws {
            let (library, manager, tracks) = try await loaded(2)
            #expect(tracks.allSatisfy { !FileManager.default.fileExists(atPath: $0.url.path) })

            await HideDuplicatesSetting.withAsync(false) {
                await manager.deleteTracks(tracks, mode: .moveToBin)
            }

            #expect(try remaining(library) == 0)
            #expect(manager.tracks.isEmpty)
        }
    }
}
