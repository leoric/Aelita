import XCTest
@testable import Aelita

/// The UI shows an edit before it is saved. These pin the prediction to what re-importing
/// the retagged file produces (see `DatabaseManager.reimportTracks`).
final class TagEditPredictionTests: XCTestCase {
    private let placeholders = TagPlaceholders(
        artist: "Unknown Artist", album: "Unknown Album", composer: "Unknown Composer",
        genre: "Unknown Genre", year: "Unknown Year"
    )

    private let fields = TagFields(
        title: "Old", artist: "Old Artist", album: "Old Album", albumArtist: "Old AA",
        composer: "Old Composer", genre: "Rock", year: "1990",
        trackNumber: 3, totalTracks: 10, discNumber: 1, totalDiscs: 2, compilation: false
    )

    private func predict(_ edit: TagEdit) -> TagFields {
        edit.applying(to: fields, fallbackTitle: "file name", placeholders: placeholders)
    }

    func testUntouchedFieldsStay() {
        XCTAssertEqual(predict(TagEdit()), fields)
        let result = predict(TagEdit(title: "New"))
        XCTAssertEqual(result.title, "New")
        XCTAssertEqual(result.artist, "Old Artist")
        XCTAssertEqual(result.trackNumber, 3)
    }

    func testMultipleArtistsAreNormalized() {
        XCTAssertEqual(predict(TagEdit(artist: "A;B ; ")).artist, "A; B")
        XCTAssertEqual(predict(TagEdit(artist: " ; ")).artist, "Unknown Artist")
    }

    func testAllRawArtistValuesAreRead() {
        XCTAssertEqual(MetadataMapping.artist(fromRawTags: ["ARTIST": ["A", "B"]], fallback: "A"), "A; B")
        XCTAssertEqual(MetadataMapping.artist(fromRawTags: ["ARTIST": ["A"]], fallback: "A"), "A")
        XCTAssertNil(MetadataMapping.artist(fromRawTags: [:], fallback: nil))
    }

    func testEmptyValueFallsBackToPlaceholder() {
        let result = predict(TagEdit(
            title: "", artist: "", album: "", albumArtist: "", composer: "", genre: "", year: ""
        ))
        XCTAssertEqual(result.title, "file name")
        XCTAssertEqual(result.artist, "Unknown Artist")
        XCTAssertEqual(result.album, "Unknown Album")
        XCTAssertNil(result.albumArtist)
        XCTAssertEqual(result.composer, "Unknown Composer")
        XCTAssertEqual(result.genre, "Unknown Genre")
        XCTAssertEqual(result.year, "Unknown Year")
    }

    func testNumbers() {
        var result = predict(TagEdit(trackNumber: "7", trackTotal: "", discNumber: "x"))
        XCTAssertEqual(result.trackNumber, 7)
        XCTAssertNil(result.totalTracks)
        XCTAssertEqual(result.discNumber, 1, "unreadable input keeps the old value")
        XCTAssertEqual(result.totalDiscs, 2)

        result = predict(TagEdit(trackNumber: " 12 "))
        XCTAssertEqual(result.trackNumber, 12)
    }

    func testWhitespaceIsTrimmed() {
        XCTAssertEqual(predict(TagEdit(title: "  Padded  ")).title, "Padded")
        XCTAssertEqual(predict(TagEdit(title: "   ")).title, "file name")
    }

    func testCompilation() {
        XCTAssertTrue(predict(TagEdit(compilation: true)).compilation)
        var onFields = fields
        onFields.compilation = true
        let off = TagEdit(compilation: false)
            .applying(to: onFields, fallbackTitle: "x", placeholders: placeholders)
        XCTAssertFalse(off.compilation)
    }
}

/// Track-level behavior the views rely on.
final class TrackEditIdentityTests: XCTestCase {
    private func makeTrack() -> Track {
        var track = Track(url: URL(fileURLWithPath: "/music/song.flac"))
        track.trackId = 1
        track.title = "Old"
        return track
    }

    func testApplyingKeepsIdentityAndRenewedChangesIt() {
        let track = makeTrack()
        let edited = track.applying(TagEdit(title: "New", artist: "Someone"))

        XCTAssertEqual(edited.id, track.id)
        XCTAssertEqual(edited.title, "New")
        XCTAssertEqual(edited.artist, "Someone")
        XCTAssertNotEqual(edited.renewed().id, track.id)
        XCTAssertEqual(edited.renewed().title, "New")
    }

    func testEmptyTitleFallsBackToFileName() {
        XCTAssertEqual(makeTrack().applying(TagEdit(title: "")).title, "song")
    }

    func testAdoptingDatabaseFieldsKeepsIdentityAndArtworkOfSameAlbum() {
        var track = makeTrack()
        track.albumId = 5
        track.setArtworkData(Data([1, 2, 3]))
        let identity = track.id

        var stored = makeTrack()
        stored.albumId = 5
        stored.title = "From Database"
        stored.playCount = 9
        track.adoptDatabaseFields(from: stored)

        XCTAssertEqual(track.id, identity)
        XCTAssertEqual(track.title, "From Database")
        XCTAssertEqual(track.playCount, 9)
        XCTAssertEqual(track.albumArtworkData, Data([1, 2, 3]))

        stored.albumId = 6
        track.adoptDatabaseFields(from: stored)
        XCTAssertNil(track.albumArtworkData, "artwork of another album must not stay")
    }

    func testDatabaseRowKeepsArtworkAlreadyLoaded() {
        var loaded = makeTrack()
        loaded.albumId = 5
        loaded.setArtworkData(Data([9, 9]))

        var row = makeTrack()          // what `getTracks(byIds:)` returns: no artwork
        row.albumId = 5
        XCTAssertEqual(row.carryingArtwork(from: loaded).albumArtworkData, Data([9, 9]))

        row.albumId = 6
        XCTAssertNil(row.carryingArtwork(from: loaded).albumArtworkData, "another album's art must not carry over")
    }

    func testAdoptingKeepsArtworkWhenDatabaseHasNone() {
        var track = makeTrack()
        track.albumId = 5
        track.setArtworkData(Data([1]))

        var stored = makeTrack()
        stored.albumId = 5
        track.adoptDatabaseFields(from: stored)
        XCTAssertEqual(track.albumArtworkData, Data([1]))
    }
}
