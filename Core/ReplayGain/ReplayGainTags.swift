//
// ReplayGainTags
//
// The tag values derived from one track's measured loudness: ReplayGain 2.0 track gain
// and peak (-18 LUFS), and Apple's iTunNORM (Sound Check) at -16 LUFS.
//

import Foundation

struct ReplayGainTags: Equatable {
    static let replayGainReference = -18.0
    static let soundCheckReference = -16.0

    static let gainName = "REPLAYGAIN_TRACK_GAIN"
    static let peakName = "REPLAYGAIN_TRACK_PEAK"
    static let soundCheckName = "iTunNORM"

    let trackGain: String
    let trackPeak: String
    let soundCheck: String

    /// - Parameters:
    ///   - loudness: Integrated loudness in LUFS
    ///   - truePeak: Highest true peak of all channels, linear (1.0 is full scale)
    ///   - samplePeaks: Sample peak of the left and right channel, linear
    init(loudness: Double, truePeak: Double, samplePeaks: (left: Double, right: Double)) {
        trackGain = String(format: "%+.2f dB", Self.replayGainReference - loudness)
        trackPeak = String(format: "%.6f", truePeak)

        // iTunNORM holds ten hex words. 0-1: gain relative to 1/1000 W, 2-3: relative
        // to 1/2500 W, 6-7: peak sample. The rest are statistics players don't need.
        let power = pow(10, -(Self.soundCheckReference - loudness) / 10)
        func word(_ value: Double) -> UInt32 {
            UInt32(min(max(value.rounded(), 0), 65534))
        }
        let base1000 = word(1000 * power)
        let base2500 = word(2500 * power)
        let words: [UInt32] = [
            base1000, base1000, base2500, base2500, 0, 0,
            word(samplePeaks.left * 32768), word(samplePeaks.right * 32768), 0, 0
        ]
        soundCheck = words.map { String(format: " %08X", $0) }.joined()
    }
}
