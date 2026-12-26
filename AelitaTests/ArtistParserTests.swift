import Foundation
import Testing
@testable import Aelita

extension SharedState {
    @Suite("ArtistParser")
    struct ArtistParserTests {
        private static let role = TrackArtist.Role.artist
        private static let unknown = "Unknown Artist"

        init() { ArtistParser.setLibraryArtists([:]) }

        private func parse(_ value: String, role: String? = nil) -> [String] {
            ArtistParser.parse(value, unknownPlaceholder: Self.unknown, role: role)
        }

        @Test("several artists keep their tag order")
        func orderIsKept() {
            #expect(parse("Delta; Alpha; Charlie; Bravo") == ["Delta", "Alpha", "Charlie", "Bravo"])
        }

        // MARK: - normalizeArtistName

        @Test("normalisation lowercases, trims and collapses whitespace")
        func normaliseBasics() {
            #expect(ArtistParser.normalizeArtistName("BEATLES") == "beatles")
            #expect(ArtistParser.normalizeArtistName("  The   Who  ") == "the who")
            #expect(ArtistParser.normalizeArtistName("") == "")
        }

        @Test("spacing around a hyphen does not matter")
        func normaliseHyphens() {
            let expected = ArtistParser.normalizeArtistName("Jay-Z")
            #expect(ArtistParser.normalizeArtistName("Jay - Z") == expected)
            #expect(ArtistParser.normalizeArtistName("Jay- Z") == expected)
            #expect(ArtistParser.normalizeArtistName("Jay -Z") == expected)
        }

        @Test("dotted initials match their undotted form")
        func normaliseInitials() {
            #expect(ArtistParser.normalizeArtistName("R.E.M.") == ArtistParser.normalizeArtistName("REM"))
        }

        @Test("normalisation is stable when applied repeatedly")
        func normaliseIsRepeatable() {
            let once = ArtistParser.normalizeArtistName("  Some   Band - Name ")
            #expect(ArtistParser.normalizeArtistName(once) == once)
            #expect(ArtistParser.normalizeArtistName("  Some   Band - Name ") == once)
        }

        // MARK: - parse without any lookup

        @Test("an empty or blank string is the placeholder", arguments: ["", "   ", "\t"])
        func blankIsPlaceholder(value: String) {
            #expect(parse(value) == [Self.unknown])
        }

        @Test("a custom placeholder is honoured")
        func customPlaceholder() {
            #expect(ArtistParser.parse("", unknownPlaceholder: "Unknown Composer", role: nil) == ["Unknown Composer"])
        }

        @Test("a single name is returned trimmed")
        func singleName() {
            #expect(parse("Beatles") == ["Beatles"])
            #expect(parse("  Beatles ") == ["Beatles"])
        }

        @Test("a slash without spaces is part of the name")
        func bareSlash() {
            #expect(parse("AC/DC") == ["AC/DC"])
        }

        @Test("unambiguous separators split", arguments: [
            ("A feat. B", ["A", "B"]),
            ("A ft. B", ["A", "B"]),
            ("A featuring B", ["A", "B"]),
            ("A; B", ["A", "B"]),
            ("A、B", ["A", "B"]),
            ("A FEAT. B", ["A", "B"]),
            ("A feat. B ft. C", ["A", "B", "C"])
        ])
        func highConfidenceSeparators(value: String, expected: [String]) {
            #expect(Set(parse(value)) == Set(expected))
        }

        @Test("ambiguous separators split when no lookup says otherwise", arguments: [
            ("A & B", ["A", "B"]),
            ("A and B", ["A", "B"]),
            ("A, B", ["A", "B"]),
            ("A / B", ["A", "B"]),
            ("A vs. B", ["A", "B"]),
            ("A vs B", ["A", "B"]),
            ("A with B", ["A", "B"]),
            ("A x B", ["A", "B"]),
            ("A feat. B & C", ["A", "B", "C"])
        ])
        func ambiguousSeparators(value: String, expected: [String]) {
            #expect(Set(parse(value)) == Set(expected))
        }

        @Test("variants of one artist collapse to a single entry")
        func collapsesVariants() {
            #expect(parse("A; a").count == 1)
            #expect(parse("A; A").count == 1)
        }

        @Test("the longer spelling of a variant wins")
        func longerSpellingWins() {
            #expect(parse("REM; R.E.M.") == ["R.E.M."])
        }

        @Test("placeholders inside a list are dropped, unless nothing else is left")
        func placeholdersInList() {
            #expect(parse("Unknown Artist; Bob") == ["Bob"])
            #expect(parse("Unknown Artist; Unknown Artist") == [Self.unknown])
        }

        // MARK: - parse with a library lookup

        @Test("known names keep their separators")
        func knownNamesAreNotSplit() {
            ArtistParser.setLibraryArtists([Self.role: ["mumford & sons": "Mumford & Sons"]])
            defer { ArtistParser.setLibraryArtists([:]) }

            #expect(parse("Mumford & Sons", role: Self.role) == ["Mumford & Sons"])
        }

        @Test("a known name next to a separator-delimited guest")
        func knownNameWithGuest() {
            ArtistParser.setLibraryArtists([Self.role: ["mumford & sons": "Mumford & Sons"]])
            defer { ArtistParser.setLibraryArtists([:]) }

            let result = parse("Mumford & Sons feat. Baaba Maal", role: Self.role)
            #expect(Set(result) == ["Mumford & Sons", "Baaba Maal"])
        }

        @Test("a bare slash inside a known name is respected, and unknown neighbours are still split off")
        func knownSlashName() {
            ArtistParser.setLibraryArtists([Self.role: ["ac/dc": "AC/DC"]])
            defer { ArtistParser.setLibraryArtists([:]) }

            #expect(parse("AC/DC", role: Self.role) == ["AC/DC"])
            #expect(Set(parse("AC/DC & Queen", role: Self.role)) == ["AC/DC", "Queen"])
        }

        @Test("known aliases resolve to their canonical spelling")
        func aliasResolution() {
            ArtistParser.setLibraryArtists([Self.role: ["p!nk": "Pink"]])
            defer { ArtistParser.setLibraryArtists([:]) }

            #expect(parse("P!nk", role: Self.role) == ["Pink"])
        }

        @Test("lookups are per role")
        func lookupsArePerRole() {
            ArtistParser.setLibraryArtists([Self.role: ["mumford & sons": "Mumford & Sons"]])
            defer { ArtistParser.setLibraryArtists([:]) }

            #expect(Set(parse("Mumford & Sons", role: TrackArtist.Role.composer)) == ["Mumford", "Sons"])
        }

        @Test("replacing the lookup invalidates earlier results")
        func lookupChangeInvalidatesCache() {
            defer { ArtistParser.setLibraryArtists([:]) }

            #expect(Set(parse("Mumford & Sons", role: Self.role)) == ["Mumford", "Sons"])
            ArtistParser.setLibraryArtists([Self.role: ["mumford & sons": "Mumford & Sons"]])
            #expect(parse("Mumford & Sons", role: Self.role) == ["Mumford & Sons"])
            ArtistParser.setLibraryArtists([:])
            #expect(Set(parse("Mumford & Sons", role: Self.role)) == ["Mumford", "Sons"])
        }

        @Test("setting the same lookup twice is harmless")
        func settingTwice() {
            defer { ArtistParser.setLibraryArtists([:]) }
            let lookup = [Self.role: ["mumford & sons": "Mumford & Sons"]]
            ArtistParser.setLibraryArtists(lookup)
            ArtistParser.setLibraryArtists(lookup)
            #expect(parse("Mumford & Sons", role: Self.role) == ["Mumford & Sons"])
        }

        @Test("isKnownArtist consults the library lookup after normalising")
        func isKnownArtist() {
            ArtistParser.setLibraryArtists([Self.role: ["mumford & sons": "Mumford & Sons"]])
            defer { ArtistParser.setLibraryArtists([:]) }

            #expect(ArtistParser.isKnownArtist("Mumford & Sons"))
            #expect(ArtistParser.isKnownArtist("MUMFORD & SONS"))
            #expect(ArtistParser.isKnownArtist("Nobody At All") == false)
            #expect(ArtistParser.isKnownArtist("") == false)
        }
    }
}

// MARK: - String.components(separatedBy:options:)

@Suite("String component splitting")
struct StringComponentTests {
    @Test("splits on every occurrence")
    func splitsEverywhere() {
        #expect("a-B-c".components(separatedBy: "-", options: []) == ["a", "B", "c"])
    }

    @Test("can ignore case")
    func caseInsensitive() {
        #expect("aXbxc".components(separatedBy: "x", options: .caseInsensitive) == ["a", "b", "c"])
        #expect("aXbxc".components(separatedBy: "x", options: []) == ["aXb", "c"])
    }

    @Test("a string without the separator comes back whole")
    func noSeparator() {
        #expect("abc".components(separatedBy: ";", options: []) == ["abc"])
    }

    @Test("a leading separator yields an empty first component")
    func leadingSeparator() {
        #expect(";ab".components(separatedBy: ";", options: []) == ["", "ab"])
    }

    @Test("a trailing separator does not yield a trailing empty component")
    func trailingSeparator() {
        #expect("ab;".components(separatedBy: ";", options: []) == ["ab"])
    }

    @Test("an empty string has no components")
    func emptyString() {
        #expect("".components(separatedBy: ";", options: []).isEmpty)
    }

    @Test("multi-character separators work")
    func multiCharacterSeparator() {
        #expect("a feat. b feat. c".components(separatedBy: " feat. ", options: []) == ["a", "b", "c"])
    }
}
