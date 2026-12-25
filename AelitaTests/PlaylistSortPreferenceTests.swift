import Foundation
import Testing
@testable import Aelita

private let sortKeys = ["playlistSortFields", "playlistSortAscending", "playlistSortCriteria"]

extension SharedState {
    @Suite("Playlist sort preferences")
    struct PlaylistSortPreferenceTests {
        private func withCleanPreferences(_ body: () throws -> Void) rethrows {
            let saved = SavedDefaults(sortKeys)
            sortKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
            defer { saved.restore() }
            try body()
        }

        @Test("each playlist keeps its own order across launches")
        func kept() {
            withCleanPreferences {
                let id = UUID()
                let sorting = PlaylistSortManager()
                #expect(sorting.getSortField(for: id) == .dateAdded)
                #expect(sorting.getSortAscending(for: id))
                #expect(!sorting.hasSortPreference(for: id))

                sorting.setSortField(.title, for: id)
                sorting.setSortAscending(false, for: id)

                let relaunched = PlaylistSortManager()
                #expect(relaunched.getSortField(for: id) == .title)
                #expect(!relaunched.getSortAscending(for: id))
                #expect(relaunched.hasSortPreference(for: id))
                #expect(relaunched.getSortField(for: UUID()) == .dateAdded)
            }
        }

        @Test("the order saved by an older version is taken over")
        func migrated() throws {
            try withCleanPreferences {
                let id = UUID()
                let old = try JSONEncoder().encode([id.uuidString: "artist"])
                UserDefaults.standard.set(old, forKey: "playlistSortCriteria")

                let sorting = PlaylistSortManager()

                #expect(sorting.getSortField(for: id) == .artist)
                #expect(UserDefaults.standard.data(forKey: "playlistSortCriteria") == nil)
            }
        }
    }
}
