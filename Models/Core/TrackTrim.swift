import Foundation

/// Soft trim: where a track starts and stops playing. The file's audio is never cut.
///
/// `nil` means "not trimmed on that side". Values that can't apply (zero or negative, or a
/// stop that isn't after the start) are dropped on creation.
struct TrackTrim: Equatable {
    private(set) var startMs: Int?
    private(set) var endMs: Int?

    /// Tag names read as the start time, in order of preference.
    static let startNames = ["STARTTIME", "ITUNESSTARTTIME", "ITUNES_START_TIME"]
    /// Tag names read as the stop time, in order of preference.
    static let endNames = ["STOPTIME", "ENDTIME", "ITUNESSTOPTIME", "ITUNES_STOP_TIME"]
    static let allNames = Set(startNames + endNames)

    /// Upper bound of a sensible value (about 11 days), which keeps the arithmetic safe.
    private static let maxMs = 1_000_000_000

    init(startMs: Int? = nil, endMs: Int? = nil) {
        self.startMs = startMs.flatMap { $0 > 0 ? $0 : nil }
        self.endMs = endMs.flatMap { $0 > (startMs ?? 0) && $0 > 0 ? $0 : nil }
    }

    /// Reads the trim from a file's tags, keyed by tag name.
    init(tags: [String: [String]]) {
        var values: [String: String] = [:]
        for (key, list) in tags {
            var name = key.uppercased()
            if name.hasPrefix("----:") || name.hasPrefix("TXXX:") {
                name = name.split(separator: ":").last.map(String.init) ?? name
            }
            values[name] = list.first
        }
        func first(_ names: [String]) -> Int? {
            names.lazy.compactMap { values[$0].flatMap(Self.milliseconds(fromTag:)) }.first
        }
        self.init(startMs: first(Self.startNames), endMs: first(Self.endNames))
    }

    var isEmpty: Bool { startMs == nil && endMs == nil }
    var start: TimeInterval? { startMs.map { Double($0) / 1000 } }
    var end: TimeInterval? { endMs.map { Double($0) / 1000 } }

    /// How long the trimmed track plays, given the file's full duration in seconds.
    func playDuration(of duration: TimeInterval) -> TimeInterval {
        max(min(end ?? duration, duration) - (start ?? 0), 0)
    }

    // MARK: - Text

    /// The tooltip of a trimmed track: its original duration, start and stop.
    func summary(of duration: TimeInterval) -> String {
        let length = Int((HelperUtils.sanitizedDuration(duration) * 1000).rounded())
        let original = HelperUtils.formattedShortDuration(duration)
        let start = Self.displayText(startMs ?? 0)
        let stop = Self.displayText(endMs ?? length)
        let lines: [String] = [
            String(localized: "Original duration: \(original)"),
            String(localized: "Start: \(start)"),
            String(localized: "Stop: \(stop)")
        ]
        return lines.joined(separator: "\n")
    }

    /// A tag value: a whole number is milliseconds; anything with a "." or ":" is a time.
    static func milliseconds(fromTag text: String) -> Int? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        if let whole = Int(text) {
            return (0...maxMs).contains(whole) ? whole : nil
        }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        var seconds = 0.0
        for part in parts {
            guard let value = Double(part), value.isFinite, value >= 0 else { return nil }
            seconds = seconds * 60 + value
        }
        let milliseconds = (seconds * 1000).rounded()
        return milliseconds <= Double(maxMs) ? Int(milliseconds) : nil
    }

    /// The written form: decimal seconds, such as "15.250", which can't be mistaken for
    /// milliseconds.
    static func tagValue(_ milliseconds: Int) -> String {
        String(format: "%d.%03d", milliseconds / 1000, milliseconds % 1000)
    }

    /// Parses what the user typed, `[mm:]ss[.ms]`.
    static func milliseconds(fromInput text: String) -> Int? {
        func number(_ part: Substring) -> Int? {
            guard !part.isEmpty, part.count <= 6, part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(part)
        }

        let clock = text.trimmingCharacters(in: .whitespaces)
            .split(separator: ":", omittingEmptySubsequences: false)
        guard let last = clock.last, clock.count <= 2 else { return nil }

        let secondParts = last.split(omittingEmptySubsequences: false) { $0 == "." || $0 == "," }
        guard secondParts.count <= 2, let seconds = number(secondParts[0]) else { return nil }

        var fraction = 0
        if secondParts.count == 2 {
            let digits = secondParts[1]
            guard digits.count <= 3, number(digits) != nil,
                  let value = Int(digits.padding(toLength: 3, withPad: "0", startingAt: 0)) else { return nil }
            fraction = value
        }

        var minutes = 0
        if clock.count == 2 {
            guard seconds < 60, let value = number(clock[0]) else { return nil }
            minutes = value
        }

        let total = (minutes * 60 + seconds) * 1000 + fraction
        return total <= maxMs ? total : nil
    }

    /// `m:ss[.ms]`, like other durations; milliseconds appear only when they aren't zero.
    static func displayText(_ milliseconds: Int) -> String {
        var text = String(format: "%d:%02d", milliseconds / 60_000, (milliseconds / 1000) % 60)
        if milliseconds % 1000 > 0 { text += String(format: ".%03d", milliseconds % 1000) }
        return text
    }
}
