import Foundation
import Testing
@testable import Aelita

@Suite("TTML parsing")
struct TTMLParsingTests {
    private func document(_ body: String, head: String = "") -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
            xmlns:itunes="http://music.apple.com/lyric-ttml-internal">
          <head><metadata>\(head)</metadata></head>
          <body><div>\(body)</div></body>
        </tt>
        """
    }

    @Test("times read in every supported form")
    func times() {
        #expect(TTMLParser.seconds(from: "01:02.500") == 62.5)
        #expect(TTMLParser.seconds(from: "1:00:01") == 3_601)
        #expect(TTMLParser.seconds(from: "12.5s") == 12.5)
        #expect(TTMLParser.seconds(from: "250ms") == 0.25)
        #expect(TTMLParser.seconds(from: "10.000") == 10)
        #expect(TTMLParser.seconds(from: "soon") == nil)
    }

    @Test("words keep their timing and spacing, and formatting whitespace is ignored")
    func words() {
        let lines = TTMLParser.parse(document("""
            <p begin="10.0" end="12.0">
              <span begin="10.0" end="10.5">Hel</span>
              <span begin="10.5" end="11.0">lo</span>
            </p>
            <p begin="13.0" end="14.0"><span begin="13.0" end="13.5">big</span> <span begin="13.5" end="14.0">world</span></p>
            """))

        #expect(lines.map(\.text) == ["Hello", "big world"])
        #expect(lines.map(\.startTime) == [10, 13])
        #expect(lines.first?.words?.map(\.startTime) == [10, 10.5])
        #expect(lines.last?.words?.map(\.text).joined() == "big world")
    }

    @Test("line timing gives plain lines")
    func lineTiming() {
        let lines = TTMLParser.parse(document(#"<p begin="1.0" end="2.0">Whole line</p>"#))

        #expect(lines.map(\.text) == ["Whole line"])
        #expect(lines.first?.words == nil)
        #expect(lines.first?.endTime == 2)
    }

    @Test("translation, romanization and background vocals are separated from the text")
    func roles() {
        let lines = TTMLParser.parse(document("""
            <p begin="20.0" end="25.0"><span begin="20.0" end="22.0">Main</span>\
            <span ttm:role="x-translation">Translated</span><span ttm:role="x-roman">Roman</span>\
            <span ttm:role="x-bg" begin="22.5" end="23.8"><span begin="22.5" end="23.8">(echo)</span></span></p>
            """))

        #expect(lines.first?.text == "Main")
        #expect(lines.first?.translation == "Translated")
        #expect(lines.first?.romanization == "Roman")
        #expect(lines.first?.background?.map(\.text) == ["echo"])
    }

    @Test("translations listed in the head attach by line key")
    func sidecarTranslation() {
        let head = """
            <iTunesMetadata><translations><translation xml:lang="en">
            <text for="L1">From the head</text>
            </translation></translations></iTunesMetadata>
            """
        let lines = TTMLParser.parse(document(#"<p begin="1.0" end="2.0" itunes:key="L1">Line</p>"#, head: head))

        #expect(lines.first?.translation == "From the head")
    }

    @Test("other text and broken XML give nothing")
    func invalid() {
        #expect(!TTMLParser.isTTML("[00:01.00]LRC line"))
        #expect(TTMLParser.parse("<tt><body><p>unclosed").isEmpty)
    }
}
