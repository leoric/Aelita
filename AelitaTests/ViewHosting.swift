import AppKit
import GRDB
import SwiftUI
import Testing
@testable import Aelita

/// The managers a view needs, backed by an in-memory library. Nothing here opens the real
/// database, and `AppCoordinator` is never created.
@MainActor
struct ViewFixture {
    let library: TestLibrary
    let libraryManager: LibraryManager
    let playlistManager: PlaylistManager
    let playbackManager: PlaybackManager
    private(set) var tracks: [Track]

    /// Pass `seeded: false` for a first launch: no folders and no music.
    init(seeded: Bool = true) async throws {
        library = try TestLibrary()
        if seeded {
            _ = try library.seedGreatestHits()
            try Self.linkArtists(in: library)
        } else {
            try Self.removeFolders(from: library)
        }
        tracks = try Self.allTracks(in: library)

        libraryManager = library.libraryManager()
        libraryManager.loadMusicLibrary()
        await libraryManager.refreshEntitiesAsync()

        playlistManager = PlaylistManager()
        playbackManager = PlaybackManager(libraryManager: libraryManager, playlistManager: playlistManager)
        playlistManager.setAudioPlayer(playbackManager)
        playlistManager.setLibraryManager(libraryManager)
    }

    /// Synchronous on purpose: from an async context GRDB picks its async `read`.
    private static func allTracks(in library: TestLibrary) throws -> [Track] {
        try library.queue.read { db in try Track.fetchAll(db) }
    }

    /// The seeded tracks only carry artist names as text. This creates the artist rows and
    /// links them the way a library scan does, so that artist views have something to show.
    private static func linkArtists(in library: TestLibrary) throws {
        try library.queue.write { db in
            for track in try FullTrack.fetchAll(db) {
                try library.manager.processTrackArtists(track, in: db)
            }
        }
    }

    private static func removeFolders(from library: TestLibrary) throws {
        try library.queue.write { db in try db.execute(sql: "DELETE FROM folders") }
    }

    func fullTracks() throws -> [FullTrack] {
        try library.queue.read { db in try FullTrack.fetchAll(db) }
    }

    /// A small solid-colour PNG.
    static func sampleImage() throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: 64, height: 64).fill()
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    /// Gives every album, artist and track the same artwork, in the database and in memory.
    mutating func addArtwork() async throws {
        let image = try Self.sampleImage()
        try Self.store(image, in: library)
        for index in tracks.indices {
            tracks[index].setArtworkData(image)
        }
        await libraryManager.refreshEntitiesAsync()
    }

    private static func store(_ image: Data, in library: TestLibrary) throws {
        try library.queue.write { db in
            let id = try ArtworkStore.intern(image, in: db)
            try db.execute(sql: "UPDATE albums SET artwork_id = ?", arguments: [id])
            try db.execute(sql: "UPDATE artists SET artwork_id = ?", arguments: [id])
            try db.execute(sql: "UPDATE tracks SET track_artwork_id = ?", arguments: [id])
        }
    }

    /// Stores `text` as the embedded lyrics of a track.
    func addLyrics(_ text: String, to track: Track) throws {
        var metadata = ExtendedMetadata()
        metadata.lyrics = text
        let json = metadata.toJSON()
        let trackId = track.trackId
        try library.queue.write { db in
            try db.execute(sql: "UPDATE tracks SET extended_metadata = ? WHERE id = ?", arguments: [json, trackId])
        }
    }

    /// Makes the first track current and fills the queue, without starting any audio.
    func selectFirstTrack() {
        playlistManager.currentQueue = tracks
        playlistManager.currentQueueIndex = 0
        playbackManager.currentTrack = tracks.first
    }

    /// Lays `view` out in a transparent window far outside every screen, lets its
    /// `onAppear` and `task` work run, hands the AppKit tree to `inspect`, then closes it.
    func render<V: View>(
        _ view: V,
        width: CGFloat = 1000,
        height: CGFloat = 700,
        settings: [String: Any] = [:],
        posting notifications: [Notification] = [],
        inspect: (NSView) throws -> Void = { _ in }
    ) async throws {
        // Views write layout and preference state to `UserDefaults`, which the test host
        // shares with the Dev app, so the whole domain is put back afterwards.
        let defaults = UserDefaults.standard
        let domain = Bundle.main.bundleIdentifier ?? "org.Aelita.debug"
        let saved = defaults.persistentDomain(forName: domain) ?? [:]
        defer { defaults.setPersistentDomain(saved, forName: domain) }
        defaults.set(false, forKey: "onlineLyricsEnabled")
        defaults.set(false, forKey: "artistInfoFetchEnabled")
        defaults.set(false, forKey: AlbumArtworkFetcher.enabledKey)
        for (key, value) in settings { defaults.set(value, forKey: key) }

        let root = view
            .environmentObject(libraryManager)
            .environmentObject(playlistManager)
            .environmentObject(playbackManager)
            .frame(width: width, height: height)

        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        let host = NSHostingView(rootView: root)
        window.contentView = host
        window.orderFrontRegardless()
        defer {
            window.contentView = nil
            window.close()
        }

        try await Task.sleep(for: .milliseconds(250))
        for notification in notifications {
            NotificationCenter.default.post(notification)
            try await Task.sleep(for: .milliseconds(400))
        }
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        try inspect(host)
    }
}

extension NSView {
    /// The first view of this type at or below this one.
    func firstDescendant<T: NSView>(of type: T.Type) -> T? {
        if let match = self as? T { return match }
        for subview in subviews {
            if let match = subview.firstDescendant(of: type) { return match }
        }
        return nil
    }
}
