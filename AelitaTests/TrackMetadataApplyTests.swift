import Foundation
import GRDB
import Testing
@testable import Aelita

// These rules decide what a rescan overwrites in the library and what it leaves alone, and track the
// fetched artist pictures and biographies, so each rule is checked against both outcomes.

private extension TestLibrary {
    func dbRead<T>(_ body: (Database) throws -> T) throws -> T { try queue.read(body) }
    func dbWrite<T>(_ body: (Database) throws -> T) throws -> T { try queue.write(body) }

    func scalar(_ sql: String, _ arguments: StatementArguments = StatementArguments()) throws -> Int {
        try dbRead { db in try Int.fetchOne(db, sql: sql, arguments: arguments) ?? 0 }
    }

    func string(_ sql: String, _ arguments: StatementArguments = StatementArguments()) throws -> String? {
        try dbRead { db in try String.fetchOne(db, sql: sql, arguments: arguments) }
    }

    @discardableResult
    func addArtist(
        _ name: String,
        imageSource: String? = nil,
        imageUpdatedAt: Date? = nil,
        bioUpdatedAt: Date? = nil,
        totalTracks: Int = 0,
        withTrack: Bool = true
    ) throws -> Int64 {
        try dbWrite { db in
            try db.execute(
                sql: """
                    INSERT INTO artists (name, normalized_name, image_source, image_updated_at, bio_updated_at,
                        total_tracks, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [name, ArtistParser.normalizeArtistName(name), imageSource, imageUpdatedAt, bioUpdatedAt,
                            totalTracks, Date(), Date()]
            )
            let artistId = db.lastInsertedRowID
            if withTrack {
                try db.execute(
                    sql: """
                        INSERT INTO tracks (folder_id, path, filename, title, artist, album, composer, genre, year,
                            duration, format, date_added)
                        VALUES (?, ?, ?, ?, ?, 'Album', 'Composer', 'Rock', '2000', 180, 'mp3', ?)
                        """,
                    arguments: [folderId, "/Music/\(UUID().uuidString).mp3", "t.mp3", "Song", name, Date()]
                )
                try db.execute(
                    sql: "INSERT INTO track_artists (track_id, artist_id, role, position) VALUES (?, ?, 'artist', 0)",
                    arguments: [db.lastInsertedRowID, artistId]
                )
            }
            return artistId
        }
    }
}

private func metadata(
    at path: String = "/Music/song.mp3",
    _ configure: (inout TrackMetadata) -> Void = { _ in }
) -> TrackMetadata {
    var metadata = TrackMetadata(url: URL(fileURLWithPath: path))
    configure(&metadata)
    return metadata
}

private func track(at path: String = "/Music/song.mp3") -> FullTrack {
    FullTrack(url: URL(fileURLWithPath: path))
}

extension SharedState {
    // MARK: - Applying tags to a new track

    @Suite("Applying tags to a track")
    struct ApplyMetadataTests {
        @Test("a file with no tags takes its name as the title and the placeholders for everything else")
        func untaggedFile() throws {
            let library = try TestLibrary()
            var result = track(at: "/Music/My Song.mp3")

            let fileURL = result.url
            library.manager.applyMetadataToTrack(&result, from: metadata(at: "/Music/My Song.mp3"), at: fileURL)

            #expect(result.title == "My Song")
            #expect(result.artist == "Unknown Artist")
            #expect(result.album == "Unknown Album")
            #expect(result.genre == "Unknown Genre")
            #expect(result.composer == "Unknown Composer")
            #expect(result.year == "")
            #expect(result.duration == 0)
            #expect(result.albumArtist == nil)
        }

        @Test("blank tags count as missing")
        func blankTags() throws {
            let library = try TestLibrary()
            var result = track(at: "/Music/Name.mp3")
            let tags = metadata(at: "/Music/Name.mp3") {
                $0.title = "   "
                $0.artist = ""
                $0.album = "\n"
            }

            let fileURL = result.url
            library.manager.applyMetadataToTrack(&result, from: tags, at: fileURL)

            #expect(result.title == "Name")
            #expect(result.artist == "Unknown Artist")
            #expect(result.album == "Unknown Album")
        }

        @Test("every tag is copied onto the track")
        func allFieldsCopied() throws {
            let library = try TestLibrary()
            var result = track()
            let tags = metadata {
                $0.title = "T"; $0.artist = "A"; $0.album = "Al"; $0.genre = "G"; $0.composer = "C"; $0.year = "1999"
                $0.duration = 123.5
                $0.albumArtist = "AA"; $0.trackNumber = 3; $0.totalTracks = 12; $0.discNumber = 2; $0.totalDiscs = 3
                $0.rating = 4; $0.compilation = true; $0.releaseDate = "1999-05-01"; $0.originalReleaseDate = "1998"
                $0.bpm = 120; $0.mediaType = "Music"
                $0.sortTitle = "st"; $0.sortArtist = "sa"; $0.sortAlbum = "sal"; $0.sortAlbumArtist = "saa"
                $0.bitrate = 320; $0.sampleRate = 44_100; $0.channels = 2; $0.codec = "MP3"; $0.bitDepth = 16; $0.lossless = false
            }

            let fileURL = result.url
            library.manager.applyMetadataToTrack(&result, from: tags, at: fileURL)

            #expect([result.title, result.artist, result.album, result.genre, result.composer, result.year]
                == ["T", "A", "Al", "G", "C", "1999"])
            #expect(result.duration == 123.5)
            #expect(result.albumArtist == "AA")
            #expect([result.trackNumber, result.totalTracks, result.discNumber, result.totalDiscs] == [3, 12, 2, 3])
            #expect(result.rating == 4)
            #expect(result.compilation)
            #expect(result.releaseDate == "1999-05-01")
            #expect(result.originalReleaseDate == "1998")
            #expect(result.bpm == 120)
            #expect(result.mediaType == "Music")
            #expect([result.sortTitle, result.sortArtist, result.sortAlbum, result.sortAlbumArtist] == ["st", "sa", "sal", "saa"])
            #expect(result.bitrate == 320)
            #expect(result.sampleRate == 44_100)
            #expect(result.channels == 2)
            #expect(result.codec == "MP3")
            #expect(result.bitDepth == 16)
            #expect(result.lossless == false)
        }

        @Test("an invalid duration is stored as zero")
        func invalidDuration() throws {
            let library = try TestLibrary()
            for bad in [-5.0, .nan, .infinity] {
                var result = track()
                let fileURL = result.url
                library.manager.applyMetadataToTrack(&result, from: metadata { $0.duration = bad }, at: fileURL)
                #expect(result.duration == 0)
            }
        }

        @Test("size and modification time come from the file on disk")
        func fileProperties() throws {
            let library = try TestLibrary()
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("apply-\(UUID().uuidString).mp3")
            try Data(count: 1234).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            var result = FullTrack(url: url)

            library.manager.applyMetadataToTrack(&result, from: metadata(at: url.path), at: url)

            #expect(result.fileSize == 1234)
            #expect(result.dateModified != nil)
        }

        @Test("a missing file leaves size and modification time unset")
        func missingFile() throws {
            let library = try TestLibrary()
            var result = track(at: "/nonexistent/\(UUID().uuidString).mp3")

            let fileURL = result.url
            library.manager.applyMetadataToTrack(&result, from: metadata(), at: fileURL)

            #expect(result.fileSize == nil)
            #expect(result.dateModified == nil)
        }
    }

    // MARK: - Updating on a rescan

    @Suite("Updating a track from rescanned tags")
    struct UpdateMetadataTests {
        private func update(_ track: inout FullTrack, _ tags: TrackMetadata) throws -> Bool {
            try TestLibrary().manager.updateCoreMetadata(&track, with: tags)
        }

        @Test("unchanged core tags report no change")
        func coreUnchanged() throws {
            var existing = track()
            existing.title = "T"; existing.artist = "A"; existing.album = "Al"; existing.genre = "G"
            existing.composer = "C"; existing.year = "1999"; existing.duration = 100

            let changed = try update(&existing, metadata {
                $0.title = "T"; $0.artist = "A"; $0.album = "Al"; $0.genre = "G"; $0.composer = "C"; $0.year = "1999"
                $0.duration = 100.05
            })

            #expect(!changed)
        }

        @Test("a changed core tag replaces the stored one")
        func coreChanged() throws {
            var existing = track()
            existing.title = "Old"; existing.artist = "Old"; existing.album = "Old"
            existing.genre = "Old"; existing.composer = "Old"; existing.year = "1990"; existing.duration = 100

            let changed = try update(&existing, metadata {
                $0.title = "New"; $0.artist = "New"; $0.album = "New"; $0.genre = "New"
                $0.composer = "New"; $0.year = "2001"; $0.duration = 120
            })

            #expect(changed)
            #expect([existing.title, existing.artist, existing.album, existing.genre, existing.composer, existing.year]
                == ["New", "New", "New", "New", "New", "2001"])
            #expect(existing.duration == 120)
        }

        @Test("missing or empty tags never erase what is stored")
        func emptyTagsKeepStoredValues() throws {
            var existing = track()
            existing.title = "Keep"; existing.artist = "Keep"; existing.album = "Keep"
            existing.genre = "Keep"; existing.composer = "Keep"; existing.year = "1999"; existing.duration = 100

            let changed = try update(&existing, metadata {
                $0.title = ""; $0.artist = nil; $0.album = ""; $0.genre = ""; $0.composer = nil; $0.year = ""; $0.duration = 0
            })

            #expect(!changed)
            #expect([existing.title, existing.artist, existing.album, existing.genre, existing.composer, existing.year]
                == ["Keep", "Keep", "Keep", "Keep", "Keep", "1999"])
            #expect(existing.duration == 100)
        }

        @Test("placeholders are replaced as soon as a real tag appears")
        func placeholdersReplaced() throws {
            var existing = track()
            existing.genre = "Unknown Genre"; existing.composer = "Unknown Composer"; existing.year = "Unknown Year"

            let changed = try update(&existing, metadata { $0.genre = "Jazz"; $0.composer = "Ellington"; $0.year = "1959" })

            #expect(changed)
            #expect(existing.genre == "Jazz")
            #expect(existing.composer == "Ellington")
            #expect(existing.year == "1959")
        }

        @Test("a duration differing by more than a tenth of a second is updated")
        func durationThreshold() throws {
            var existing = track()
            existing.duration = 100

            let outcome1 = try update(&existing, metadata { $0.duration = 100.09 })
            #expect(!outcome1)
            let outcome2 = try update(&existing, metadata { $0.duration = 100.5 })
            #expect(outcome2)
            #expect(existing.duration == 100.5)
        }

        @Test("additional tags are updated, and only reported when they differ")
        func additionalTags() throws {
            let manager = try TestLibrary().manager
            var existing = track()
            let tags = metadata {
                $0.albumArtist = "AA"; $0.trackNumber = 3; $0.totalTracks = 12; $0.discNumber = 2; $0.totalDiscs = 3
                $0.compilation = true; $0.releaseDate = "1999-05-01"; $0.originalReleaseDate = "1998"
                $0.bpm = 120; $0.mediaType = "Music"
                $0.sortTitle = "st"; $0.sortArtist = "sa"; $0.sortAlbum = "sal"; $0.sortAlbumArtist = "saa"
            }

            let outcome3 = manager.updateAdditionalMetadata(&existing, with: tags)
            #expect(outcome3)
            #expect(existing.albumArtist == "AA")
            #expect([existing.trackNumber, existing.totalTracks, existing.discNumber, existing.totalDiscs] == [3, 12, 2, 3])
            #expect(existing.compilation)
            #expect(existing.releaseDate == "1999-05-01")
            #expect(existing.originalReleaseDate == "1998")
            #expect(existing.bpm == 120)
            #expect(existing.mediaType == "Music")
            #expect([existing.sortTitle, existing.sortArtist, existing.sortAlbum, existing.sortAlbumArtist]
                == ["st", "sa", "sal", "saa"])

            let outcome4 = manager.updateAdditionalMetadata(&existing, with: tags)
            #expect(!outcome4)
        }

        @Test("a rating is taken from the file only for formats the app cannot read ratings from itself")
        func ratingDependsOnFormat() throws {
            let manager = try TestLibrary().manager
            for ext in ["mp3", "flac", "m4a", "opus", "wma", "ape"] {
                var existing = track(at: "/Music/song.\(ext)")
                _ = manager.updateAdditionalMetadata(&existing, with: metadata(at: "/Music/song.\(ext)") { $0.rating = 4 })
                let expected: Int? = TagWriter.supports(url: existing.url) ? nil : 4
                #expect(existing.rating == expected, "\(ext)")
            }
        }

        @Test("empty additional tags never erase stored ones")
        func emptyAdditionalTagsKept() throws {
            let manager = try TestLibrary().manager
            var existing = track()
            existing.albumArtist = "Keep"; existing.releaseDate = "2000"; existing.mediaType = "Music"; existing.sortTitle = "Keep"

            let changed = manager.updateAdditionalMetadata(&existing, with: metadata {
                $0.albumArtist = ""; $0.releaseDate = ""; $0.mediaType = ""; $0.sortTitle = ""
            })

            #expect(!changed)
            #expect(existing.albumArtist == "Keep")
            #expect(existing.releaseDate == "2000")
            #expect(existing.mediaType == "Music")
            #expect(existing.sortTitle == "Keep")
        }

        @Test("audio properties are updated when they differ")
        func audioProperties() throws {
            let manager = try TestLibrary().manager
            var existing = track()
            let tags = metadata {
                $0.bitrate = 320; $0.sampleRate = 48_000; $0.channels = 2; $0.codec = "AAC"; $0.bitDepth = 24; $0.lossless = true
            }

            let outcome5 = manager.updateAudioProperties(&existing, with: tags)
            #expect(outcome5)
            #expect(existing.bitrate == 320)
            #expect(existing.sampleRate == 48_000)
            #expect(existing.channels == 2)
            #expect(existing.codec == "AAC")
            #expect(existing.bitDepth == 24)
            #expect(existing.lossless == true)

            let outcome6 = manager.updateAudioProperties(&existing, with: tags)
            #expect(!outcome6)
            let outcome7 = manager.updateAudioProperties(&existing, with: metadata())
            #expect(!outcome7)
            #expect(existing.bitrate == 320)
        }

        @Test("file size and modification time are updated from disk")
        func fileProperties() throws {
            let manager = try TestLibrary().manager
            let path = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("update-\(UUID().uuidString).mp3").path
            try Data(count: 10).write(to: URL(fileURLWithPath: path))
            defer { try? FileManager.default.removeItem(atPath: path) }
            var existing = FullTrack(url: URL(fileURLWithPath: path))

            // A URL object caches the resource values it has read, so each check uses a fresh one,
            // as a real scan does.
            let first = manager.updateFileProperties(&existing, at: URL(fileURLWithPath: path))
            #expect(first)
            #expect(existing.fileSize == 10)
            let unchanged = manager.updateFileProperties(&existing, at: URL(fileURLWithPath: path))
            #expect(!unchanged)

            try Data(count: 20).write(to: URL(fileURLWithPath: path))
            let changed = manager.updateFileProperties(&existing, at: URL(fileURLWithPath: path))
            #expect(changed)
            #expect(existing.fileSize == 20)

            var missing = track()
            let absent = manager.updateFileProperties(&missing, at: URL(fileURLWithPath: "/nonexistent/x.mp3"))
            #expect(!absent)
        }

        @Test("a rescan always counts as a change, because extended tags are replaced wholesale")
        func updateIfNeededAlwaysReports() throws {
            let manager = try TestLibrary().manager
            var existing = track()
            var tags = metadata()
            tags.extended.label = "Label"

            let fileURL = existing.url
            let outcome12 = manager.updateTrackIfNeeded(&existing, with: tags, at: fileURL)
            #expect(outcome12)
            #expect(existing.extendedMetadata?.label == "Label")
        }
    }

    // MARK: - Artist pictures and biographies

    @Suite("Artist image and bio bookkeeping")
    struct ArtistInfoTests {
        private let now = Date()
        private var tenDaysAgo: Date { now.addingTimeInterval(-10 * 86_400) }

        @Test("an artist with no stored image reads back as empty")
        func noImage() async throws {
            let library = try TestLibrary()
            let artist = try library.addArtist("Artist")

            let image = try await library.manager.getArtistImage(artistId: artist)
            #expect(image.data == nil)
            #expect(image.url == nil)
            #expect(image.source == nil)

            let missing = try await library.manager.getArtistImage(artistId: 9999)
            #expect(missing.data == nil && missing.url == nil && missing.source == nil)
        }

        @Test("a stored image reads back with its address and source, and replacing it frees the old bytes")
        func setAndReplaceImage() async throws {
            let library = try TestLibrary()
            let artist = try library.addArtist("Artist")

            try await library.manager.setArtistImage(
                artistId: artist, imageData: Data([1, 2]), imageUrl: "https://example.com/1.jpg", imageSource: "musicbrainz"
            )
            let first = try await library.manager.getArtistImage(artistId: artist)
            #expect(first.data == Data([1, 2]))
            #expect(first.url == "https://example.com/1.jpg")
            #expect(first.source == "musicbrainz")
            #expect(try library.scalar("SELECT COUNT(*) FROM artists WHERE id = ? AND image_updated_at IS NOT NULL", [artist]) == 1)

            try await library.manager.setArtistImage(
                artistId: artist, imageData: Data([3, 4]), imageUrl: "https://example.com/2.jpg", imageSource: "tmdb"
            )
            #expect(try await library.manager.getArtistImage(artistId: artist).data == Data([3, 4]))
            #expect(try library.scalar("SELECT COUNT(*) FROM artwork") == 1)
        }

        @Test("setting an image with no bytes records where it came from but stores no picture")
        func setEmptyImage() async throws {
            let library = try TestLibrary()
            let artist = try library.addArtist("Artist")

            try await library.manager.setArtistImage(artistId: artist, imageData: Data(), imageUrl: "https://x/y", imageSource: "musicbrainz")

            let image = try await library.manager.getArtistImage(artistId: artist)
            #expect(image.data == nil)
            #expect(image.url == "https://x/y")
            #expect(try library.scalar("SELECT COUNT(*) FROM artwork") == 0)
        }

        @Test("deleting an image clears it, remembers it was deleted, and frees the bytes")
        func deleteImageAsync() async throws {
            let library = try TestLibrary()
            let artist = try library.addArtist("Artist")
            try await library.manager.setArtistImage(artistId: artist, imageData: Data([1]), imageUrl: "u", imageSource: "musicbrainz")

            try await library.manager.deleteArtistImageAsync(artistId: artist)

            let image = try await library.manager.getArtistImage(artistId: artist)
            #expect(image.data == nil)
            #expect(image.url == nil)
            #expect(image.source == "deleted")
            #expect(try library.scalar("SELECT COUNT(*) FROM artwork") == 0)
        }

        @Test("updating artist info changes only the fields given and stamps the matching time")
        func updateInfo() throws {
            let library = try TestLibrary()
            let artist = try library.addArtist("Artist")

            library.manager.updateArtistInfo(artistId: artist, bio: "Hello")
            #expect(try library.string("SELECT bio FROM artists WHERE id = ?", [artist]) == "Hello")
            #expect(try library.scalar("SELECT COUNT(*) FROM artists WHERE id = ? AND bio_updated_at IS NULL", [artist]) == 1)

            library.manager.updateArtistInfo(artistId: artist, bioSource: "wikipedia")
            #expect(try library.string("SELECT bio FROM artists WHERE id = ?", [artist]) == "Hello")
            #expect(try library.string("SELECT bio_source FROM artists WHERE id = ?", [artist]) == "wikipedia")
            #expect(try library.scalar("SELECT COUNT(*) FROM artists WHERE id = ? AND bio_updated_at IS NOT NULL", [artist]) == 1)

            library.manager.updateArtistInfo(artistId: artist, imageUrl: "https://x/y")
            #expect(try library.scalar("SELECT COUNT(*) FROM artists WHERE id = ? AND image_updated_at IS NULL", [artist]) == 1)

            library.manager.updateArtistInfo(artistId: artist, imageSource: "tmdb")
            #expect(try library.scalar("SELECT COUNT(*) FROM artists WHERE id = ? AND image_updated_at IS NOT NULL", [artist]) == 1)
            #expect(try library.string("SELECT image_url FROM artists WHERE id = ?", [artist]) == "https://x/y")
        }

        @Test("updating with nothing to change does nothing, and unknown artists are ignored")
        func updateInfoNoOp() throws {
            let library = try TestLibrary()
            let artist = try library.addArtist("Artist")

            library.manager.updateArtistInfo(artistId: artist)
            library.manager.updateArtistInfo(artistId: artist, imageData: Data())
            library.manager.updateArtistInfo(artistId: 9999, bio: "Nobody")

            #expect(try library.scalar("SELECT COUNT(*) FROM artists WHERE bio IS NOT NULL OR image_url IS NOT NULL") == 0)
            #expect(try library.scalar("SELECT COUNT(*) FROM artwork") == 0)
        }

        @Test("a new image replaces the old one and frees it, while the same image again changes nothing")
        func updateInfoImageData() throws {
            let library = try TestLibrary()
            let artist = try library.addArtist("Artist")

            library.manager.updateArtistInfo(artistId: artist, imageData: Data([1]))
            library.manager.updateArtistInfo(artistId: artist, imageData: Data([1]))
            #expect(try library.scalar("SELECT COUNT(*) FROM artwork") == 1)

            library.manager.updateArtistInfo(artistId: artist, imageData: Data([2]))
            #expect(try library.scalar("SELECT COUNT(*) FROM artwork") == 1)
            #expect(try library.scalar("SELECT COUNT(*) FROM artwork WHERE data = ?", [Data([2])]) == 1)
        }

        @Test("a failed fetch is remembered so the artist is not retried every launch")
        func failedFetches() throws {
            let library = try TestLibrary()
            let artist = try library.addArtist("Artist")

            library.manager.markArtistImageFetchFailed(artistId: artist)
            #expect(try library.scalar("SELECT COUNT(*) FROM artists WHERE id = ? AND image_updated_at IS NOT NULL", [artist]) == 1)
        }

        @Test("a bio is looked up by exact artist name")
        func bioLookup() throws {
            let library = try TestLibrary()
            let artist = try library.addArtist("Artist")
            library.manager.updateArtistInfo(artistId: artist, bio: "About them")

            #expect(library.manager.getArtistBio(for: "Artist") == "About them")
            #expect(library.manager.getArtistBio(for: "Someone Else") == nil)
        }

        // MARK: Which artists to fetch

        private func needing(_ library: TestLibrary, periodic: Bool) -> Set<String> {
            Set(library.manager.getArtistsNeedingImage(periodicRefreshEnabled: periodic).map(\.name))
        }

        @Test("artists never tried need an image, and those with no tracks are left out")
        func neverAttempted() throws {
            let library = try TestLibrary()
            try library.addArtist("Fresh")
            try library.addArtist("Trackless", withTrack: false)

            #expect(needing(library, periodic: false) == ["Fresh"])
            #expect(needing(library, periodic: true) == ["Fresh"])
        }

        @Test("recently tried artists are skipped")
        func recentlyAttempted() throws {
            let library = try TestLibrary()
            try library.addArtist("Recent", imageSource: "musicbrainz", imageUpdatedAt: now)

            #expect(needing(library, periodic: false).isEmpty)
            #expect(needing(library, periodic: true).isEmpty)
        }

        @Test("with periodic refresh, stale online images are refetched, but not stale local images")
        func periodicRefresh() throws {
            let library = try TestLibrary()
            try library.addArtist("StaleOnline", imageSource: "musicbrainz", imageUpdatedAt: tenDaysAgo)
            try library.addArtist("StaleLocal", imageSource: "embedded", imageUpdatedAt: tenDaysAgo)

            #expect(needing(library, periodic: false).isEmpty)
            #expect(needing(library, periodic: true) == ["StaleOnline"])
        }

        @Test("artists with the most tracks come first")
        func ordering() throws {
            let library = try TestLibrary()
            try library.addArtist("Small", totalTracks: 1)
            try library.addArtist("Big", totalTracks: 50)
            try library.addArtist("Medium", totalTracks: 10)

            let names = library.manager.getArtistsNeedingImage(periodicRefreshEnabled: false).map(\.name)

            #expect(names == ["Big", "Medium", "Small"])
        }
    }
}
