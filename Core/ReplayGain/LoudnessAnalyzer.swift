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

    private static let framesPerRead: AVAudioFrameCount = 65536

    /// Blocking; call off the main thread.
    static func analyze(url: URL) throws -> ReplayGainTags {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true)
        let format = file.processingFormat
        let channels = format.channelCount
        // Surround channel order differs between codecs, so only mono and stereo.
        guard (1...2).contains(channels) else { throw Failure.unsupportedLayout(channels) }

        let mode = Int32(EBUR128_MODE_I.rawValue | EBUR128_MODE_TRUE_PEAK.rawValue)
        var state = ebur128_init(channels, UInt(format.sampleRate), mode)
        guard state != nil else { throw Failure.analyzer }
        defer { ebur128_destroy(&state) }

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
            ebur128_true_peak(state, channel, &truePeaks[Int(channel)])
            ebur128_sample_peak(state, channel, &samplePeaks[Int(channel)])
        }

        return ReplayGainTags(
            loudness: loudness,
            truePeak: truePeaks.max() ?? 0,
            samplePeaks: (samplePeaks[0], samplePeaks[samplePeaks.count - 1])
        )
    }
}
