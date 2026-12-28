import AVFoundation
import XCTest
@testable import Aelita

/// A real, decodable audio file holding a 997 Hz stereo sine. At amplitude 0.1 it measures
/// -20 LUFS.
func writeTone(to url: URL, format: AudioFormatID, amplitude: Float = 0.1, seconds: Double = 3) throws {
    var settings: [String: Any] = [AVFormatIDKey: format, AVSampleRateKey: 48_000.0, AVNumberOfChannelsKey: 2]
    if format == kAudioFormatLinearPCM {
        settings[AVLinearPCMBitDepthKey] = 32
        settings[AVLinearPCMIsFloatKey] = true
    } else {
        settings[AVEncoderBitDepthHintKey] = 16
    }
    // The file is finished when `file` goes out of scope with this function.
    let file = try AVAudioFile(forWriting: url, settings: settings)
    let frames = AVAudioFrameCount(seconds * 48_000)
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
    buffer.frameLength = frames
    let channels = try XCTUnwrap(buffer.floatChannelData)
    for channel in 0..<2 {
        for frame in 0..<Int(frames) {
            channels[channel][frame] = amplitude * Float(sin(2 * Double.pi * 997 * Double(frame) / 48_000))
        }
    }
    try file.write(from: buffer)
}

final class ReplayGainTests: TemporaryDirectoryTestCase {
    private let tags = ReplayGainTags(loudness: -16, truePeak: 0.5, samplePeaks: (0.5, 0.25))
    private let otherTags = ReplayGainTags(loudness: -10, truePeak: 0.9, samplePeaks: (0.9, 0.9))

    func testTagValues() {
        XCTAssertEqual(tags.trackGain, "-2.00 dB")
        XCTAssertEqual(tags.trackPeak, "0.500000")
        XCTAssertEqual(
            tags.soundCheck,
            " 000003E8 000003E8 000009C4 000009C4 00000000 00000000 00004000 00002000 00000000 00000000"
        )
    }

    func testWritingKeepsOtherTagsAndAudio() throws {
        for fixture in Fixture.allCases {
            let url = try makeFile(fixture)
            try TagWriter.applyReplayGain(tags, to: url)

            for text in ["REPLAYGAIN_TRACK_GAIN", "-2.00 dB", "REPLAYGAIN_TRACK_PEAK", "0.500000", "keep"] {
                XCTAssertTrue(try contains(url, text), "\(fixture) \(text)")
            }
            XCTAssertTrue(try contains(url, tags.soundCheck), "\(fixture)")
            try assertAudioIntact(url, fixture)
        }
    }

    func testExistingValuesAreNotReplaced() throws {
        for fixture in Fixture.allCases {
            let url = try makeFile(fixture)
            try TagWriter.applyReplayGain(tags, to: url)
            try TagWriter.applyReplayGain(otherTags, to: url)

            XCTAssertTrue(try contains(url, "-2.00 dB"), "\(fixture)")
            XCTAssertFalse(try contains(url, "-8.00 dB"), "\(fixture)")
            XCTAssertFalse(try contains(url, otherTags.soundCheck), "\(fixture)")
        }
    }

    func testUndoingTagEditKeepsReplayGain() throws {
        for fixture in Fixture.allCases {
            let url = try makeFile(fixture)
            let snapshot = try TagWriter.apply(TagEdit(title: "New", compilation: true), to: url)
            try TagWriter.applyReplayGain(tags, to: url)
            try TagWriter.restore(snapshot, to: url)

            XCTAssertTrue(try contains(url, "REPLAYGAIN_TRACK_GAIN"), "\(fixture)")
        }
    }

    func testFileWithOnlyID3v1IsLeftAlone() throws {
        let url = directory.appendingPathComponent("v1.mp3")
        let data = Data(Fixture.audio + Array("TAG".utf8) + [UInt8](repeating: 0, count: 125))
        try data.write(to: url)

        XCTAssertThrowsError(try TagWriter.applyReplayGain(tags, to: url))
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    func testAnalyzerMeasuresKnownTone() throws {
        let url = directory.appendingPathComponent("tone.wav")
        try writeTone(to: url, format: kAudioFormatLinearPCM)

        let result = try LoudnessAnalyzer.analyze(url: url)

        let gain = try XCTUnwrap(Double(result.trackGain.replacingOccurrences(of: " dB", with: "")))
        XCTAssertEqual(gain, 2.0, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(Double(result.trackPeak)), 0.1, accuracy: 0.002)
    }

    func testAnalyzerRejectsSilence() throws {
        let url = directory.appendingPathComponent("silence.wav")
        try writeTone(to: url, format: kAudioFormatLinearPCM, amplitude: 0)

        XCTAssertThrowsError(try LoudnessAnalyzer.analyze(url: url))
    }

    /// The engine must find what was written, in files made by a real encoder.
    func testEngineReadsWrittenGain() async throws {
        for (name, format) in [("tone.m4a", kAudioFormatAppleLossless), ("tone.flac", kAudioFormatFLAC)] {
            let url = directory.appendingPathComponent(name)
            try writeTone(to: url, format: format)
            let before = try await CrescendoMetadataReader.hasTrackReplayGain(url: url)
            XCTAssertFalse(before, name)

            try TagWriter.applyReplayGain(try LoudnessAnalyzer.analyze(url: url), to: url)

            let after = try await CrescendoMetadataReader.hasTrackReplayGain(url: url)
            XCTAssertTrue(after, name)
            // Still decodable.
            XCTAssertNoThrow(try LoudnessAnalyzer.analyze(url: url), name)
        }
    }

    func testReadingReportsWrittenFields() throws {
        for fixture in Fixture.allCases {
            let url = try makeFile(fixture)
            XCTAssertEqual(try TagWriter.loadReplayGain(from: url), [], "\(fixture)")

            try TagWriter.applyReplayGain(tags, to: url)

            XCTAssertEqual(try TagWriter.loadReplayGain(from: url), .track, "\(fixture)")
        }
    }

    func testOverwriteReplacesValuesWithoutDuplicates() throws {
        for fixture in Fixture.allCases {
            let url = try makeFile(fixture)
            try TagWriter.applyReplayGain(tags, to: url)
            try TagWriter.applyReplayGain(otherTags, to: url, overwrite: true)

            XCTAssertTrue(try contains(url, "-8.00 dB"), "\(fixture)")
            XCTAssertFalse(try contains(url, "-2.00 dB"), "\(fixture)")
            XCTAssertTrue(try contains(url, otherTags.soundCheck), "\(fixture)")
            XCTAssertFalse(try contains(url, tags.soundCheck), "\(fixture)")
            try assertAudioIntact(url, fixture)
        }
    }

    func testOnlyMissingValuesAreFilled() {
        var comments = [ID3v2Frame(
            id: ReplayGainTags.gainName, flags: 0, data: Array("\(ReplayGainTags.gainName)=+1.00 dB".utf8)
        )]
        XCTAssertEqual(VorbisComments.replayGainFields(in: comments), .gain)

        VorbisComments.applyReplayGain(tags, to: &comments)

        XCTAssertEqual(VorbisComments.replayGainFields(in: comments), .track)
        let text = comments.map { String(decoding: $0.data, as: UTF8.self) }
        XCTAssertTrue(text.contains("REPLAYGAIN_TRACK_GAIN=+1.00 dB"))
        XCTAssertTrue(text.contains("REPLAYGAIN_TRACK_PEAK=0.500000"))
    }

    func testSamplePeakIsUsedWithoutTruePeakScan() throws {
        let url = directory.appendingPathComponent("tone.wav")
        try writeTone(to: url, format: kAudioFormatLinearPCM)

        let result = try LoudnessAnalyzer.analyze(url: url, truePeak: false)

        XCTAssertEqual(try XCTUnwrap(Double(result.trackPeak)), 0.1, accuracy: 0.001)
    }

    func testAlbumValuesAreAddedToEveryFormat() throws {
        let withAlbum = ReplayGainTags(
            loudness: -16, truePeak: 0.5, samplePeaks: (0.5, 0.25), album: (loudness: -11, peak: 0.75)
        )
        for fixture in Fixture.allCases {
            let url = try makeFile(fixture)
            try TagWriter.applyReplayGain(tags, to: url)
            try TagWriter.applyReplayGain(withAlbum, to: url)

            XCTAssertEqual(try TagWriter.loadReplayGain(from: url), .all, "\(fixture)")
            XCTAssertTrue(try contains(url, "-7.00 dB"), "\(fixture)")
            XCTAssertTrue(try contains(url, "0.750000"), "\(fixture)")
            try assertAudioIntact(url, fixture)
        }
    }
}
