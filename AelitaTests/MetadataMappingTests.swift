import Foundation
import Testing
@testable import Aelita

@Suite("Metadata mapping")
struct MetadataMappingTests {
    // MARK: - Year

    @Test("a four-digit year from 1900 to 2099 is extracted from a date string")
    func yearExtraction() {
        #expect(MetadataMapping.year(fromDateString: "2021-05-04") == "2021")
        #expect(MetadataMapping.year(fromDateString: "May 4, 1999") == "1999")
        #expect(MetadataMapping.year(fromDateString: "1900") == "1900")
        #expect(MetadataMapping.year(fromDateString: "2099-12-31T00:00:00Z") == "2099")
        #expect(MetadataMapping.year(fromDateString: "recorded 1975, released 1976") == "1975")
    }

    @Test("strings with no plausible year give nil")
    func yearAbsent() {
        #expect(MetadataMapping.year(fromDateString: "") == nil)
        #expect(MetadataMapping.year(fromDateString: "unknown") == nil)
        #expect(MetadataMapping.year(fromDateString: "1850") == nil)
        #expect(MetadataMapping.year(fromDateString: "2150") == nil)
        #expect(MetadataMapping.year(fromDateString: "12345") == nil)
        #expect(MetadataMapping.year(fromDateString: "99") == nil)
    }

    // MARK: - Rating

    @Test("ratings from 1 to 5 pass through unchanged")
    func plainRatings() {
        for value in 1...5 {
            #expect(MetadataMapping.normalizedRating(fromRaw: value) == value)
        }
    }

    @Test("ID3 POPM byte ratings map onto five stars at the documented boundaries")
    func popmRatings() {
        let expectations: [(Int, Int)] = [
            (6, 1), (31, 1), (32, 2), (95, 2), (96, 3), (159, 3), (160, 4), (223, 4), (224, 5), (255, 5)
        ]
        for (raw, stars) in expectations {
            #expect(MetadataMapping.normalizedRating(fromRaw: raw) == stars, "raw \(raw)")
        }
    }

    @Test("missing, zero and negative ratings are unrated")
    func noRating() {
        #expect(MetadataMapping.normalizedRating(fromRaw: nil) == nil)
        #expect(MetadataMapping.normalizedRating(fromRaw: 0) == nil)
        #expect(MetadataMapping.normalizedRating(fromRaw: -1) == nil)
    }

    @Test("values above the byte range still clamp to five stars")
    func ratingClamp() {
        #expect(MetadataMapping.normalizedRating(fromRaw: 1000) == 5)
    }

    // MARK: - Lossless detection

    @Test("the reader's own flag always wins")
    func losslessFallbackWins() {
        #expect(MetadataMapping.isTrackLossless(codec: "mp3", fileExtension: "mp3", fallback: true) == true)
        #expect(MetadataMapping.isTrackLossless(codec: "flac", fileExtension: "flac", fallback: false) == false)
    }

    @Test("legacy codec names are matched by substring, case-insensitively")
    func losslessByCodec() {
        for codec in ["FLAC", "Apple Lossless", "ALAC", "PCM 16-bit", "WavPack", "AIFF", "Monkey's Audio (APE)", "DSDIFF"] {
            #expect(MetadataMapping.isTrackLossless(codec: codec, fileExtension: "xyz") == true, "\(codec)")
        }
        for codec in ["MP3", "MPEG Layer 3", "AAC LC", "Vorbis", "Opus", "Musepack", "WMA"] {
            #expect(MetadataMapping.isTrackLossless(codec: codec, fileExtension: "xyz") == false, "\(codec)")
        }
    }

    @Test("with no usable codec the file extension decides")
    func losslessByExtension() {
        for ext in ["flac", "WAV", "aiff", "ape", "wv", "dsf", "tta"] {
            #expect(MetadataMapping.isTrackLossless(codec: nil, fileExtension: ext) == true, "\(ext)")
        }
        for ext in ["mp3", "M4A", "ogg", "opus", "wma", "ac3"] {
            #expect(MetadataMapping.isTrackLossless(codec: nil, fileExtension: ext) == false, "\(ext)")
        }
        #expect(MetadataMapping.isTrackLossless(codec: "", fileExtension: "flac") == true)
        #expect(MetadataMapping.isTrackLossless(codec: "Mystery", fileExtension: "mp3") == false)
        #expect(MetadataMapping.isTrackLossless(codec: nil, fileExtension: "xyz") == nil)
        #expect(MetadataMapping.isTrackLossless(codec: nil, fileExtension: "") == nil)
    }

    // MARK: - Duration validation

    @Test("non-MPEG durations are returned as reported, even when odd")
    func durationNonMPEG() async {
        let url = URL(fileURLWithPath: "/tmp/aelita-tests/missing.flac")
        #expect(await MetadataMapping.validatedDuration(0, codec: "FLAC", url: url, sourceName: "test") == 0)
        #expect(await MetadataMapping.validatedDuration(123.5, codec: nil, url: url, sourceName: "test") == 123.5)
    }

    @Test("plausible MPEG durations are returned without opening the file")
    func durationPlausibleMPEG() async {
        let url = URL(fileURLWithPath: "/tmp/aelita-tests/does-not-exist.mp3")
        #expect(await MetadataMapping.validatedDuration(245.2, codec: "MP3", url: url, sourceName: "test") == 245.2)
        #expect(await MetadataMapping.validatedDuration(1.0, codec: "MPEG Layer 3", url: url, sourceName: "test") == 1.0)
    }

    @Test("a suspicious MPEG duration on an unreadable file keeps the reported value")
    func durationSuspiciousMPEGUnreadable() async {
        let url = URL(fileURLWithPath: "/tmp/aelita-tests/does-not-exist.mp3")
        #expect(await MetadataMapping.validatedDuration(0, codec: "mp3", url: url, sourceName: "test") == 0)
        #expect(await MetadataMapping.validatedDuration(0.5, codec: "mp3", url: url, sourceName: "test") == 0.5)
    }

    // MARK: - Artwork

    @Test("oversized embedded artwork is skipped")
    func oversizedArtwork() async {
        let data = Data(count: AlbumArtFormat.maxArtworkSize + 1)
        #expect(await MetadataMapping.compressedArtwork(from: data, source: "big.mp3", cache: nil) == nil)
        #expect(await MetadataMapping.compressedArtwork(from: data, source: nil, cache: nil) == nil)
    }

    @Test("undecodable artwork gives nil and nothing is cached for it")
    func undecodableArtwork() async {
        let cache = ArtworkCompressionCache()
        let junk = Data([0x00, 0x01, 0x02, 0x03])
        #expect(await MetadataMapping.compressedArtwork(from: junk, source: "junk", cache: cache) == nil)
        #expect(await cache.get(for: junk) == nil)
    }

    @Test("a cached compression is returned without recompressing")
    func cachedArtwork() async {
        let cache = ArtworkCompressionCache()
        let original = Data([0x10, 0x20, 0x30])
        let compressed = Data([0x01])
        await cache.store(original: original, compressed: compressed)
        #expect(await MetadataMapping.compressedArtwork(from: original, source: "cached", cache: cache) == compressed)
    }

    @Test("the compression cache is keyed by full bytes")
    func compressionCacheKeys() async {
        let cache = ArtworkCompressionCache()
        let a = Data([1, 2, 3])
        let b = Data([1, 2, 4])
        #expect(await cache.get(for: a) == nil)
        await cache.store(original: a, compressed: Data([9]))
        await cache.store(original: b, compressed: Data([8]))
        #expect(await cache.get(for: a) == Data([9]))
        #expect(await cache.get(for: b) == Data([8]))
        await cache.store(original: a, compressed: Data([7]))
        #expect(await cache.get(for: a) == Data([7]))
    }

    // MARK: - Engine

    @Test("the engine reports decodable formats with unique lowercase extensions")
    func supportedFormats() {
        let formats = MetadataEngine.supportedFormats
        #expect(!formats.isEmpty)
        #expect(Set(formats.map(\.fileExtension)).count == formats.count)
        for format in formats {
            #expect(format.fileExtension == format.fileExtension.lowercased())
            #expect(!format.fileExtension.hasPrefix("."))
            #expect(!format.name.isEmpty)
            #expect(format.id == format.fileExtension)
        }
    }

    @Test("extracting metadata from a missing file still returns a result for that URL")
    func extractFromMissingFile() async {
        let url = URL(fileURLWithPath: "/tmp/aelita-tests/\(UUID().uuidString)/missing.mp3")
        let metadata = await MetadataEngine.extractMetadata(from: url)
        #expect(metadata.url == url)
        #expect(metadata.artworkData == nil)
    }

    // MARK: - TrackMetadata

    @Test("a fresh TrackMetadata starts empty")
    func freshTrackMetadata() {
        let url = URL(fileURLWithPath: "/tmp/x.mp3")
        let metadata = TrackMetadata(url: url)
        #expect(metadata.url == url)
        #expect(metadata.title == nil)
        #expect(metadata.duration == 0)
        #expect(metadata.compilation == false)
        #expect(metadata.didInspectArtwork == false)
        #expect(metadata.canReplaceAlbumArtwork == false)
    }
}

@Suite("Supported audio format display")
struct SupportedAudioFormatGroupingTests {
    @Test("engine names that describe one format share a display row, with sorted extensions")
    func grouping() {
        let formats = [
            SupportedAudioFormat(fileExtension: "latm", name: "LATM/LOAS"),
            SupportedAudioFormat(fileExtension: "aac", name: "AAC ADTS"),
            SupportedAudioFormat(fileExtension: "flac", name: "FLAC")
        ]
        let groups = formats.groupedForDisplay()
        let aac = groups.first { $0.name == "AAC" }
        #expect(aac?.fileExtensions == ["aac", "latm"])
        #expect(groups.first { $0.name == "FLAC" }?.fileExtensions == ["flac"])
        #expect(groups.count == 2)
    }

    @Test("unknown engine names pass through unchanged and rows are sorted by name")
    func passthroughAndOrder() {
        let formats = [
            SupportedAudioFormat(fileExtension: "zzz", name: "Zeta Codec"),
            SupportedAudioFormat(fileExtension: "aaa", name: "Alpha Codec")
        ]
        let groups = formats.groupedForDisplay()
        #expect(groups.map(\.name) == ["Alpha Codec", "Zeta Codec"])
        #expect(groups.map(\.id) == ["Alpha Codec", "Zeta Codec"])
    }

    @Test("an empty list has no rows")
    func empty() {
        #expect([SupportedAudioFormat]().groupedForDisplay().isEmpty)
    }
}
