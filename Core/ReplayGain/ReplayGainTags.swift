//
// ReplayGainTags
//
// The tag values derived from measured loudness: ReplayGain 2.0 gain and peak (-18 LUFS)
// for the track and, when measured, its album, and Apple's iTunNORM (Sound Check), which
// is per track, at -16 LUFS.
//

import Foundation

/// Which of the values of `ReplayGainTags` a file holds.
struct ReplayGainFields: OptionSet {
    let rawValue: Int

    static let gain = ReplayGainFields(rawValue: 1 << 0)
    static let peak = ReplayGainFields(rawValue: 1 << 1)
    static let soundCheck = ReplayGainFields(rawValue: 1 << 2)
    static let albumGain = ReplayGainFields(rawValue: 1 << 3)
    static let albumPeak = ReplayGainFields(rawValue: 1 << 4)
    static let track: ReplayGainFields = [.gain, .peak, .soundCheck]
    static let album: ReplayGainFields = [.albumGain, .albumPeak]
    static let all: ReplayGainFields = [.track, .album]
}

struct ReplayGainTags: Equatable {
    static let replayGainReference = -18.0
    static let soundCheckReference = -16.0

    static let gainName = "REPLAYGAIN_TRACK_GAIN"
    static let peakName = "REPLAYGAIN_TRACK_PEAK"
    static let albumGainName = "REPLAYGAIN_ALBUM_GAIN"
    static let albumPeakName = "REPLAYGAIN_ALBUM_PEAK"
    static let soundCheckName = "iTunNORM"
    static let replayGainNames: [(field: ReplayGainFields, name: String)] = [
        (.gain, gainName), (.peak, peakName), (.albumGain, albumGainName), (.albumPeak, albumPeakName)
    ]

    let trackGain: String
    let trackPeak: String
    let soundCheck: String
    let albumGain: String?
    let albumPeak: String?

    /// The ReplayGain values there are to write; iTunNORM is stored differently.
    var replayGainValues: [(field: ReplayGainFields, name: String, value: String)] {
        let values: [String?] = [trackGain, trackPeak, albumGain, albumPeak]
        return zip(Self.replayGainNames, values).compactMap { entry, value in
            value.map { (entry.field, entry.name, $0) }
        }
    }

    /// - Parameters:
    ///   - loudness: Integrated loudness in LUFS
    ///   - truePeak: Highest peak of all channels (true peak, unless that scan is off), linear (1.0 is full scale)
    ///   - samplePeaks: Sample peak of the left and right channel, linear
    ///   - album: Loudness and highest peak over all tracks of the album
    init(
        loudness: Double,
        truePeak: Double,
        samplePeaks: (left: Double, right: Double),
        album: (loudness: Double, peak: Double)? = nil
    ) {
        albumGain = album.map { String(format: "%+.2f dB", Self.replayGainReference - $0.loudness) }
        albumPeak = album.map { String(format: "%.6f", $0.peak) }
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
