//
// LoudnessAnalyzer
//
// Decodes a file and measures it with libebur128 (ITU-R BS.1770 / EBU R128).
//

import AVFoundation

enum LoudnessAnalyzer {
    enum Failure: LocalizedError {
        case unsupportedLayout(UInt32)
        case analyzer
        /// Silence, or too short to measure.
        case noLoudness

        var errorDescription: String? {
            switch self {
            case .unsupportedLayout(let channels): return "Unsupported channel count: \(channels)"
            case .analyzer: return "The loudness analyzer failed"
            case .noLoudness: return "The track has no measurable loudness"
            }
        }
    }

    /// One decoded track. It keeps the analyzer's state, which album loudness is made from.
    /// Nothing changes it once `measure` has returned it, so it can cross tasks.
    final class Measurement: @unchecked Sendable {
        fileprivate var state: UnsafeMutablePointer<ebur128_state>?
        fileprivate(set) var loudness = 0.0
        fileprivate(set) var peak = 0.0
        fileprivate(set) var samplePeaks = (left: 0.0, right: 0.0)

        fileprivate init(state: UnsafeMutablePointer<ebur128_state>) {
            self.state = state
        }

        deinit {
            ebur128_destroy(&state)
        }

        func tags(album: (loudness: Double, peak: Double)? = nil) -> ReplayGainTags {
            ReplayGainTags(loudness: loudness, truePeak: peak, samplePeaks: samplePeaks, album: album)
        }
    }

    /// Loudness gated over all the tracks together, and their highest peak.
    static func album(_ tracks: [Measurement]) throws -> (loudness: Double, peak: Double) {
        var states = tracks.map(\.state)
        var loudness = 0.0
        guard ebur128_loudness_global_multiple(&states, states.count, &loudness) == Int32(EBUR128_SUCCESS.rawValue),
              loudness.isFinite else { throw Failure.noLoudness }
        return (loudness, tracks.map(\.peak).max() ?? 0)
    }

    private static let framesPerRead: AVAudioFrameCount = 65536

    /// Blocking; call off the main thread.
    ///
    /// - Parameter truePeak: Whether to oversample to find the peak between samples. Without
    ///   it the tag holds the highest sample, which is quicker to find.
    static func analyze(url: URL, truePeak: Bool = true) throws -> ReplayGainTags {
        try measure(url: url, truePeak: truePeak).tags()
    }

    /// Like `analyze(url:truePeak:)`, keeping what an album measurement needs.
    static func measure(url: URL, truePeak scanTruePeak: Bool = true) throws -> Measurement {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true)
        let format = file.processingFormat
        let channels = format.channelCount
        // Surround channel order differs between codecs, so only mono and stereo.
        guard (1...2).contains(channels) else { throw Failure.unsupportedLayout(channels) }

        let peakMode = scanTruePeak ? EBUR128_MODE_TRUE_PEAK : EBUR128_MODE_SAMPLE_PEAK
        let mode = Int32(EBUR128_MODE_I.rawValue | peakMode.rawValue)
        guard let state = ebur128_init(channels, UInt(format.sampleRate), mode) else { throw Failure.analyzer }
        let measurement = Measurement(state: state)

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesPerRead) else {
            throw Failure.analyzer
        }
        while file.framePosition < file.length {
            try Task.checkCancellation()
            do {
                try file.read(into: buffer)
            } catch let error as NSError where error.code == Int(kAudioFileEndOfFileError)
                        && file.length - file.framePosition <= AVAudioFramePosition(framesPerRead) {
                // Some files declare slightly more frames than they hold, such as an Ogg
                // Opus file with a gap in its timestamps. What was decoded is the track.
                break
            }
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else { break }
            guard ebur128_add_frames_float(state, samples, Int(buffer.frameLength))
                    == Int32(EBUR128_SUCCESS.rawValue) else { throw Failure.analyzer }
        }

        var loudness = 0.0
        guard ebur128_loudness_global(state, &loudness) == Int32(EBUR128_SUCCESS.rawValue),
              loudness.isFinite else { throw Failure.noLoudness }

        var truePeaks = [Double](repeating: 0, count: Int(channels))
        var samplePeaks = truePeaks
        for channel in 0..<channels {
            if scanTruePeak {
                ebur128_true_peak(state, channel, &truePeaks[Int(channel)])
            }
            ebur128_sample_peak(state, channel, &samplePeaks[Int(channel)])
        }

        measurement.loudness = loudness
        measurement.peak = (scanTruePeak ? truePeaks : samplePeaks).max() ?? 0
        measurement.samplePeaks = (samplePeaks[0], samplePeaks[samplePeaks.count - 1])
        return measurement
    }
}
