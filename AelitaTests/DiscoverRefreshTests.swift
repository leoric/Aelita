import Foundation
import Testing
@testable import Aelita

// The Discover screen's loading, refreshing and reset.

private let cacheKey = "discoverCache"

extension SharedState {
    @Suite("Discover refresh")
    @MainActor
    struct DiscoverRefreshTests {
        /// Runs `body` with an empty Discover cache and puts the person's own back afterwards.
        private func withDiscover(_ body: @MainActor (TestLibrary, LibraryManager) async throws -> Void) async throws {
            let saved = UserDefaults.standard.object(forKey: cacheKey)
            UserDefaults.standard.removeObject(forKey: cacheKey)
            defer { UserDefaults.standard.set(saved, forKey: cacheKey) }
            let library = try TestLibrary()
            for index in 0..<8 {
                try library.addTrack("T\(index)", artist: "Artist \(index % 4)")
            }
            let manager = library.libraryManager()
            try await body(library, manager)
        }

        @Test("loading fills every section, and a second load keeps the picks")
        func load() async throws {
            try await withDiscover { _, manager in
                await manager.loadDiscover()

                #expect(!manager.featuredSection.isLoading)
                #expect(!manager.mostLovedSection.isLoading)
                #expect(!manager.recentlyPlayedSection.isLoading)
                #expect(!manager.isLoadingDiscoverTracks)
                let tracks = manager.discoverTracks.map(\.trackId)

                await manager.reresolveStickyDiscoverSections()
                await manager.reloadDiscoverRecentlyPlayed()

                #expect(manager.discoverTracks.map(\.trackId) == tracks)
            }
        }

        @Test("the refresh buttons reload their own sections")
        func refresh() async throws {
            try await withDiscover { _, manager in
                await manager.loadDiscover()

                await manager.refreshFeatured()
                await manager.refreshFreshMusic()

                #expect(!manager.featuredSection.isLoading)
                #expect(!manager.isLoadingDiscoverTracks)
            }
        }

        @Test("a reset empties the screen")
        func reset() async throws {
            try await withDiscover { _, manager in
                await manager.loadDiscover()

                manager.clearDiscoverCaches()

                #expect(manager.featuredSection.isLoading)
                #expect(manager.discoverTracks.isEmpty)
                #expect(manager.isLoadingDiscoverTracks)
                #expect(manager.discoverLovedNeedsRefresh)
            }
        }

        @Test("nothing is loaded during a scan")
        func duringScan() async throws {
            try await withDiscover { _, manager in
                // The manager mirrors the database's scan state through the main queue. Let
                // that first value arrive, or it would overwrite the one set here.
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    DispatchQueue.main.async { done.resume() }
                }
                manager.isScanning = true

                await manager.loadDiscover()

                #expect(manager.featuredSection.isLoading)
            }
        }

        @Test("a change in favorites or plays marks Most Loved for reselection")
        func lovedSignal() async throws {
            try await withDiscover { _, manager in
                await manager.loadDiscover()

                manager.handleDiscoverLovedSignalChanged()

                #expect(manager.discoverLovedNeedsRefresh)
            }
        }

        @Test("the expiry timer can be started and stopped")
        func timer() async throws {
            try await withDiscover { _, manager in
                manager.startDiscoverExpiryTimer()
                #expect(manager.discoverExpiryTimer != nil)
                manager.stopDiscoverExpiryTimer()
                #expect(manager.discoverExpiryTimer == nil)
            }
        }
    }
}
