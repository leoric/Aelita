import Foundation
import Testing
@testable import Aelita

@Suite("Track")
struct TrackTests {
    @Test("a track built from a URL exposes the file name")
    func filename() {
        let track = Track(url: URL(fileURLWithPath: "/Music/Album/01 Song.mp3"))
        #expect(track.filename == "01 Song.mp3")
    }

    @Test("a copy equals the original, a separately built track with the same file does not")
    func identity() {
        let url = URL(fileURLWithPath: "/Music/a.mp3")
        let track = Track(url: url)
        let copy = track
        #expect(track == copy)
        #expect(track != Track(url: url))
    }

    @Test("the display helpers translate only the unknown placeholders")
    func displayHelpers() {
        let unknown = makeTrack(artist: "Unknown Artist", album: "Unknown Album")
        #expect(unknown.displayArtist == LibraryFilterType.artists.localizedUnknownPlaceholder)
        #expect(unknown.displayAlbum == LibraryFilterType.albums.localizedUnknownPlaceholder)

        let known = makeTrack(artist: "Beatles", album: "Abbey Road")
        #expect(known.displayArtist == "Beatles")
        #expect(known.displayAlbum == "Abbey Road")
    }

    @Test("withRating and withFavoriteStatus return changed copies")
    func copies() {
        let track = makeTrack()
        let rated = track.withRating(4)
        let favourite = track.withFavoriteStatus(true)
        #expect(rated.rating == 4)
        #expect(rated.id == track.id)
        #expect(track.rating == nil)
        #expect(rated.withRating(nil).rating == nil)
        #expect(favourite.isFavorite)
        #expect(track.isFavorite == false)
    }

    @Test("the Favorites playlist follows the rating setting")
    func favoritesCriteria() {
        let loved = Playlist.favoritesCriteria(for: .loved)
        #expect(loved.rules.map(\.field) == ["isFavorite"])

        let rated = Playlist.favoritesCriteria(for: .rating)
        #expect(rated.rules.map(\.field) == ["rating"])
        #expect(rated.rules.map(\.value) == ["5"])
    }

    // MARK: - Artwork

    @Test("setting artwork records its fingerprint, clearing it removes both")
    func artwork() {
        var track = makeTrack()
        let data = Data([1, 2, 3, 4])
        track.setArtworkData(data)
        #expect(track.albumArtworkData == data)
        #expect(track.artworkFingerprint == data.artworkFingerprint)
        #expect(track.artworkFingerprint?.count == 64)

        track.setArtworkData(nil)
        #expect(track.albumArtworkData == nil)
        #expect(track.artworkFingerprint == nil)
    }

    @Test("an explicit fingerprint is kept")
    func explicitFingerprint() {
        var track = makeTrack()
        track.setArtworkData(Data([1]), fingerprint: "custom")
        #expect(track.artworkFingerprint == "custom")
    }

    @Test("artwork fingerprints differ for same-sized but different data")
    func fingerprintsDiffer() {
        #expect(Data([1, 2]).artworkFingerprint != Data([2, 1]).artworkFingerprint)
        #expect(Data([1, 2]).artworkFingerprint == Data([1, 2]).artworkFingerprint)
    }

    // MARK: - Duplicate key

    @Test("duplicates are recognised across case, padding and small duration differences")
    func duplicateKeyEquality() {
        let first = makeTrack(title: "Song", artist: "Artist", album: "Album", year: "1999", duration: 179.2)
        let second = makeTrack(title: "  SONG ", artist: "artist", album: "ALBUM ", year: " 1999 ", duration: 180.8)
        #expect(first.duplicateKey == second.duplicateKey)
    }

    @Test("tracks that differ in a meaningful way are not duplicates")
    func duplicateKeyDifferences() {
        let base = makeTrack(title: "Song", artist: "Artist", album: "Album", year: "1999", duration: 180)
        #expect(base.duplicateKey != makeTrack(title: "Other", artist: "Artist", album: "Album", year: "1999", duration: 180).duplicateKey)
        #expect(base.duplicateKey != makeTrack(title: "Song", artist: "Other", album: "Album", year: "1999", duration: 180).duplicateKey)
        #expect(base.duplicateKey != makeTrack(title: "Song", artist: "Artist", album: "Other", year: "1999", duration: 180).duplicateKey)
        #expect(base.duplicateKey != makeTrack(title: "Song", artist: "Artist", album: "Album", year: "2000", duration: 180).duplicateKey)
        #expect(base.duplicateKey != makeTrack(title: "Song", artist: "Artist", album: "Album", year: "1999", duration: 200).duplicateKey)
    }

    @Test("the album id is not part of the duplicate key")
    func duplicateKeyIgnoresAlbumId() {
        let first = makeTrack(title: "S", artist: "A", album: "Greatest Hits", year: "1999", albumId: 1)
        let second = makeTrack(title: "S", artist: "A", album: "Greatest Hits", year: "1999", albumId: 2)
        #expect(first.duplicateKey == second.duplicateKey)
    }

    @Test("an invalid duration does not break the duplicate key")
    func duplicateKeyWithInvalidDuration() {
        let key = makeTrack(duration: .nan).duplicateKey
        #expect(key.hasSuffix("|0"))
    }

    // MARK: - Sorting helpers

    @Test("the disc number defaults to one and never drops below it", arguments: [
        (Int?.none, 1), (Int?.some(0), 1), (Int?.some(-3), 1), (Int?.some(1), 1), (Int?.some(2), 2)
    ])
    func normalizedDiscNumber(disc: Int?, expected: Int) {
        #expect(makeTrack(discNumber: disc).normalizedDiscNumber == expected)
    }

    @Test("a missing track number sorts last")
    func sortableTrackNumber() {
        #expect(makeTrack(trackNumber: 3).sortableTrackNumber == 3)
        #expect(makeTrack(trackNumber: nil).sortableTrackNumber == Int.max)
    }

    @Test("album order sorts by disc, then track number, with unnumbered tracks last")
    func albumSortOrder() {
        let tracks = [
            makeTrack(title: "d2t1", trackNumber: 1, discNumber: 2),
            makeTrack(title: "d1t2", trackNumber: 2, discNumber: 1),
            makeTrack(title: "unnumbered", trackNumber: nil, discNumber: nil),
            makeTrack(title: "d1t1", trackNumber: 1, discNumber: nil)
        ]
        let sorted = tracks.sorted(using: Track.albumSortOrder).map(\.title)
        #expect(sorted == ["d1t1", "d1t2", "unnumbered", "d2t1"])
    }

    @Test("other sortable values have sensible fallbacks")
    func sortableFallbacks() {
        var track = makeTrack()
        #expect(track.sortableDiscNumber == Int.max)
        #expect(track.sortableDateAdded == Date.distantPast)
        #expect(track.sortableRating == 0)
        #expect(track.sortableIsFavorite == 1)

        track.discNumber = 2
        track.rating = 5
        track.isFavorite = true
        let added = Date(timeIntervalSince1970: 5)
        track.dateAdded = added
        #expect(track.sortableDiscNumber == 2)
        #expect(track.sortableDateAdded == added)
        #expect(track.sortableRating == 5)
        #expect(track.sortableIsFavorite == 0)
    }
}

@Suite("HelperUtils")
struct HelperUtilsTests {
    @Test("invalid durations are sanitised to zero", arguments: [Double(-1), Double(-0.001), Double.nan, Double.infinity, -Double.infinity])
    func sanitisesInvalid(value: Double) {
        #expect(HelperUtils.sanitizedDuration(value) == 0)
        #expect(HelperUtils.sanitizedWholeDuration(value) == 0)
    }

    @Test("valid durations pass through, whole durations truncate")
    func passesValid() {
        #expect(HelperUtils.sanitizedDuration(0) == 0)
        #expect(HelperUtils.sanitizedDuration(12.5) == 12.5)
        #expect(HelperUtils.sanitizedWholeDuration(12.9) == 12)
        #expect(HelperUtils.sanitizedWholeDuration(0.99) == 0)
    }

    @Test("formatted duration", arguments: [
        (0.0, "0:00"),
        (5.0, "0:05"),
        (65.0, "1:05"),
        (599.9, "9:59"),
        (3599.0, "59:59"),
        (3600.0, "1:00:00"),
        (3725.0, "1:02:05"),
        (36000.0, "10:00:00"),
        (-5.0, "0:00"),
        (Double.nan, "0:00")
    ])
    func formattedDuration(seconds: Double, expected: String) {
        #expect(HelperUtils.formattedDuration(seconds) == expected)
    }

    @Test("formatted short duration never shows hours", arguments: [
        (0.0, "0:00"),
        (65.0, "1:05"),
        (3600.0, "60:00"),
        (3725.0, "62:05"),
        (-1.0, "0:00")
    ])
    func formattedShortDuration(seconds: Double, expected: String) {
        #expect(HelperUtils.formattedShortDuration(seconds) == expected)
    }

    @Test("formatted summary", arguments: [
        (0.0, "0 min"),
        (59.0, "0 min"),
        (60.0, "1 min"),
        (3599.0, "59 min"),
        (3600.0, "1 hr 0 min"),
        (3725.0, "1 hr 2 min"),
        (Double.infinity, "0 min")
    ])
    func formattedSummary(seconds: Double, expected: String) {
        #expect(HelperUtils.formattedDurationSummary(seconds) == expected)
    }

    @Test("song count labels differ between one and many and include the number")
    func songCount() {
        #expect(HelperUtils.songCount(1) != HelperUtils.songCount(2))
        #expect(HelperUtils.songCount(5).contains("5"))
        #expect(HelperUtils.songCount(0).contains("0"))
    }
}

@Suite("Small enums")
struct EnumTests {
    @Test("auto-scan intervals", arguments: [
        (AutoScanInterval.every15Minutes, TimeInterval?.some(900)),
        (AutoScanInterval.every30Minutes, TimeInterval?.some(1800)),
        (AutoScanInterval.every60Minutes, TimeInterval?.some(3600)),
        (AutoScanInterval.onlyOnLaunch, TimeInterval?.none),
        (AutoScanInterval.manually, TimeInterval?.none)
    ])
    func autoScanInterval(interval: AutoScanInterval, expected: TimeInterval?) {
        #expect(interval.timeInterval == expected)
        #expect(!interval.displayName.isEmpty)
    }

    @Test("auto-scan intervals survive a Codable round trip", arguments: AutoScanInterval.allCases)
    func autoScanCodable(interval: AutoScanInterval) throws {
        let data = try JSONEncoder().encode([interval])
        #expect(try JSONDecoder().decode([AutoScanInterval].self, from: data) == [interval])
    }

    @Test("compact rows are 28 points tall and taller when expanded")
    func tableRowSize() {
        #expect(TableRowSize.compact.rowHeight == 28)
        #expect(TableRowSize.expanded.rowHeight > TableRowSize.compact.rowHeight)
        #expect(TableRowSize.allCases.count == 2)
    }

    @Test("repeat modes have raw values and tooltips", arguments: [
        (RepeatMode.off, "off"), (RepeatMode.one, "one"), (RepeatMode.all, "all")
    ])
    func repeatMode(mode: RepeatMode, raw: String) {
        #expect(mode.rawValue == raw)
        #expect(RepeatMode(rawValue: raw) == mode)
        #expect(!mode.tooltip.isEmpty)
    }

    @Test("replay gain offers every real source but 'off'")
    func replayGain() {
        #expect(ReplayGainMode.selectableCases == [.auto, .album, .track])
        #expect(ReplayGainMode.selectableCases.contains(.off) == false)
        for mode in ReplayGainMode.allCases {
            #expect(!mode.displayName.isEmpty)
        }
    }

    @Test("sections have unique ids, labels and icons")
    func sections() {
        #expect(Sections.allCases.count == 4)
        #expect(Set(Sections.allCases.map(\.id)).count == 4)
        for section in Sections.allCases {
            #expect(!section.label.isEmpty)
            #expect(!section.icon.isEmpty)
            #expect(!section.selectedIcon.isEmpty)
        }
    }
}
