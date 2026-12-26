import Foundation
import Testing
@testable import Aelita

@Suite("Lyrics parsing")
struct LyricsParsingTests {
    private func summary(_ lyrics: Lyrics) -> [String] {
        lyrics.map { "\($0.text)@\($0.startTime)" }
    }

    // MARK: - LRC

    @Test("LRC lines are sorted by time and each ends where the next begins")
    func lrcSortsAndLinksEndTimes() {
        let lyrics = LyricLine.parseLRC(from: """
            [00:12.50] Hello
            [00:05.00]Intro
            [01:02]Last
            """)

        #expect(lyrics.map(\.text) == ["Intro", "Hello", "Last"])
        #expect(lyrics.map(\.startTime) == [5.0, 12.5, 62.0])
        #expect(lyrics.map(\.endTime) == [12.5, 62.0, nil])
    }

    @Test("a line with several timestamps is repeated at each")
    func lrcRepeatedTimestamps() {
        let lyrics = LyricLine.parseLRC(from: "[00:10.00][00:20.00]Chorus\n[00:15.00]Verse")

        #expect(lyrics.map(\.text) == ["Chorus", "Verse", "Chorus"])
        #expect(lyrics.map(\.startTime) == [10, 15, 20])
    }

    @Test("fractions read as decimals whatever their length")
    func lrcFractions() {
        let lyrics = LyricLine.parseLRC(from: "[00:01.5]a\n[00:02.500]b\n[00:03.05]c\n[00:04]d")
        #expect(lyrics.map(\.startTime) == [1.5, 2.5, 3.05, 4.0])
    }

    @Test("minutes beyond sixty are kept as minutes")
    func lrcLongMinutes() {
        #expect(LyricLine.parseLRC(from: "[75:30.00]Late").first?.startTime == 4_530)
    }

    @Test("enhanced word timing tags are stripped from the text")
    func lrcWordTags() {
        let lyrics = LyricLine.parseLRC(from: "[00:01.00]<00:01.00>Hel<00:01.50>lo <00:02.00>world")
        #expect(lyrics.first?.text == "Hello world")
    }

    @Test("any line ending style is understood")
    func lrcLineEndings() {
        let expected = ["One", "Two", "Three"]
        #expect(LyricLine.parseLRC(from: "[00:01.00]One\r\n[00:02.00]Two\r\n[00:03.00]Three").map(\.text) == expected)
        #expect(LyricLine.parseLRC(from: "[00:01.00]One\r[00:02.00]Two\r[00:03.00]Three").map(\.text) == expected)
    }

    @Test("tags and text without a timestamp are ignored")
    func lrcIgnoresMetadata() {
        let lyrics = LyricLine.parseLRC(from: """
            [ar:Some Artist]
            [ti:Some Title]
            [length: 03:45]
            just words
            [00:01.00]Real line
            """)

        #expect(lyrics.map(\.text) == ["Real line"])
    }

    @Test("a second line at the same time is the first one's translation")
    func lrcSameTimeTranslation() {
        let lyrics = LyricLine.parseLRC(from: "[00:10.00]First\n[00:10.00]Second\n[00:20.00]Third")

        #expect(lyrics.map(\.text) == ["First", "Third"])
        #expect(lyrics.map(\.translation) == ["Second", nil])
        #expect(lyrics.map(\.endTime) == [20, nil])
    }

    @Test("an untimed line in another script is the translation of the line above")
    func lrcUntimedTranslation() {
        let lyrics = LyricLine.parseLRC(from: "[00:01.00]Hello\n你好")

        #expect(lyrics.map(\.text) == ["Hello"])
        #expect(lyrics.first?.translation == "你好")
    }

    @Test("a thin space separates a line from its translation")
    func lrcInlineTranslation() {
        let lyrics = LyricLine.parseLRC(from: "[00:01.00]Hello\u{2009}你好")

        #expect(lyrics.first?.text == "Hello")
        #expect(lyrics.first?.translation == "你好")
    }

    @Test("plain text pairs lines only when the scripts keep alternating")
    func plainTextPairing() {
        let bilingual = LyricLine.parsePlainText(from: "Hello\n你好\nGoodbye\n再见")
        #expect(bilingual.map(\.text) == ["Hello", "Goodbye"])
        #expect(bilingual.map(\.translation) == ["你好", "再见"])

        let mixed = LyricLine.parsePlainText(from: "Hello\nAgain\n你好\n再见")
        #expect(mixed.count == 4)
    }

    @Test("a lone line has no end time")
    func lrcSingleLine() {
        let lyrics = LyricLine.parseLRC(from: "[00:05.00]Only")
        #expect(lyrics.count == 1)
        #expect(lyrics[0].endTime == nil)
    }

    @Test("an instrumental gap line keeps its empty text")
    func lrcEmptyText() {
        let lyrics = LyricLine.parseLRC(from: "[00:01.00]Sing\n[00:05.00]\n[00:09.00]Again")
        #expect(lyrics.map(\.text) == ["Sing", "", "Again"])
    }

    @Test("nothing parses from an empty or untimed string")
    func lrcEmpty() {
        #expect(LyricLine.parseLRC(from: "").isEmpty)
        #expect(LyricLine.parseLRC(from: "no timestamps here\nat all").isEmpty)
    }

    // MARK: - SRT

    private let srt = """
        1
        00:00:01,000 --> 00:00:03,500
        Hello
        world

        2
        00:01:02,250 --> 00:01:04,000
        Second
        """

    @Test("SRT blocks give timed lines with multi-line text")
    func srtParses() {
        let lyrics = LyricLine.parseSRT(from: srt)

        #expect(lyrics.count == 2)
        #expect(lyrics[0].text == "Hello\nworld")
        #expect(lyrics[0].startTime == 1.0)
        #expect(lyrics[0].endTime == 3.5)
        #expect(lyrics[1].text == "Second")
        #expect(lyrics[1].startTime == 62.25)
        #expect(lyrics[1].endTime == 64.0)
    }

    @Test("SRT hours count towards the time")
    func srtHours() {
        let lyrics = LyricLine.parseSRT(from: "1\n01:00:00,000 --> 02:30:15,125\nLong film")
        #expect(lyrics.first?.startTime == 3_600)
        #expect(lyrics.first?.endTime == 9_015.125)
    }

    @Test("SRT blocks written out of order come back sorted")
    func srtSorts() {
        let lyrics = LyricLine.parseSRT(from: "2\n00:00:09,000 --> 00:00:10,000\nLater\n\n1\n00:00:01,000 --> 00:00:02,000\nEarlier")
        #expect(lyrics.map(\.text) == ["Earlier", "Later"])
    }

    @Test("SRT with Windows line endings parses the same")
    func srtCRLF() {
        let windows = srt.replacingOccurrences(of: "\n", with: "\r\n")
        #expect(LyricLine.parseSRT(from: windows).map(\.text) == ["Hello\nworld", "Second"])
    }

    @Test("SRT blocks that are incomplete or badly timed are skipped")
    func srtSkipsBadBlocks() {
        let lyrics = LyricLine.parseSRT(from: """
            1
            00:00:01,000 --> 00:00:02,000

            2
            not a time line
            Broken

            3
            00:00:05,000 --> 00:00:06,000
            Good
            """)

        #expect(lyrics.map(\.text) == ["Good"])
        #expect(LyricLine.parseSRT(from: "").isEmpty)
    }

    // MARK: - Model

    @Test("only lyrics with a time are timed")
    func hasTimedLyrics() {
        #expect(![LyricLine(text: "a", startTime: 0), LyricLine(text: "b", startTime: 0)].hasTimedLyrics)
        #expect([LyricLine(text: "a", startTime: 0), LyricLine(text: "b", startTime: 4)].hasTimedLyrics)
        #expect([LyricLine(text: "a", startTime: 0, endTime: 2)].hasTimedLyrics)
        #expect(!Lyrics().hasTimedLyrics)
    }

    @Test("a line survives encoding, and two distinct lines are never equal")
    func lineIdentity() throws {
        let line = LyricLine(text: "Hello", startTime: 1.5, endTime: 3)
        let decoded = try JSONDecoder().decode(LyricLine.self, from: JSONEncoder().encode(line))

        #expect(decoded == line)
        #expect(decoded.text == "Hello")
        #expect(decoded.startTime == 1.5)
        #expect(decoded.endTime == 3)
        #expect(LyricLine(text: "Hello", startTime: 1.5, endTime: 3) != line)
    }
}
