import Foundation
import Testing
@testable import Aelita

@Suite("Smart playlist field metadata")
struct SmartPlaylistFieldTests {
    // MARK: - SmartField

    @Test("every field has a display name, a unique id and at least one operator")
    func fieldsAreWellFormed() {
        for field in SmartField.allCases {
            #expect(!field.displayName.isEmpty, "\(field)")
            #expect(field.id == field.rawValue)
            #expect(!field.operators.isEmpty, "\(field)")
        }
        #expect(Set(SmartField.allCases.map(\.id)).count == SmartField.allCases.count)
    }

    @Test("fields map to the value kind their editor needs")
    func valueKinds() {
        for field in [SmartField.title, .artist, .album, .albumArtist, .genre, .composer, .filename] {
            #expect(field.valueKind == .text, "\(field)")
        }
        for field in [SmartField.year, .playCount, .rating, .trackNumber, .discNumber] {
            #expect(field.valueKind == .number, "\(field)")
        }
        #expect(SmartField.duration.valueKind == .duration)
        #expect(SmartField.lastPlayedDate.valueKind == .date)
        #expect(SmartField.dateAdded.valueKind == .date)
        #expect(SmartField.isFavorite.valueKind == .boolean)
    }

    @Test("operators follow the value kind, with year restricted to what text storage supports")
    func operators() {
        #expect(SmartField.title.operators.contains(.regex))
        #expect(SmartField.title.operators.contains(.notContains))
        #expect(SmartField.playCount.operators == [.equals, .notEquals, .greaterThan, .greaterThanOrEqual, .lessThan, .lessThanOrEqual])
        #expect(SmartField.year.operators == [.equals, .notEquals, .greaterThan, .lessThan])
        #expect(SmartField.duration.operators.contains(.lessThanOrEqual))
        #expect(SmartField.dateAdded.operators == [.equals, .greaterThan, .lessThan, .inLast, .notInLast])
        #expect(SmartField.isFavorite.operators == [.equals])
    }

    @Test("default values depend on the field kind and, for dates, on relative versus absolute operators")
    func defaultValues() {
        #expect(SmartField.title.defaultValue == "")
        #expect(SmartField.playCount.defaultValue == "")
        #expect(SmartField.duration.defaultValue == "")
        #expect(SmartField.isFavorite.defaultValue == "true")

        #expect(SmartField.dateAdded.defaultValue(for: .inLast) == "7days")
        #expect(SmartField.dateAdded.defaultValue(for: .notInLast) == "7days")

        let absolute = SmartField.dateAdded.defaultValue(for: .equals)
        #expect(SmartPlaylistDate.date(from: absolute) != nil)
        // The first operator for a date field is absolute (`equals`), so the plain default is a calendar day.
        #expect(SmartPlaylistDate.date(from: SmartField.dateAdded.defaultValue) != nil)
    }

    @Test("sortable fields are all real fields")
    func sortableFields() {
        let sortable = SmartField.sortableFields
        #expect(sortable.contains(.dateAdded))
        #expect(sortable.contains(.playCount))
        #expect(!sortable.contains(.isFavorite))
        #expect(Set(sortable).count == sortable.count)
    }

    // MARK: - Condition labels

    @Test("operator labels are never empty and are contextual to the value kind")
    func conditionLabels() {
        let kinds: [SmartFieldValueKind] = [.text, .number, .duration, .date, .boolean]
        let conditions: [SmartPlaylistCriteria.Condition] = [
            .contains, .equals, .startsWith, .endsWith, .regex, .notEquals, .notContains,
            .notStartsWith, .notEndsWith, .greaterThan, .greaterThanOrEqual, .lessThan,
            .lessThanOrEqual, .inLast, .notInLast
        ]
        for kind in kinds {
            for condition in conditions {
                #expect(!condition.displayName(for: kind).isEmpty, "\(condition) / \(kind)")
            }
        }
        // Conditions with no label for a kind fall back to their raw value.
        #expect(SmartPlaylistCriteria.Condition.regex.displayName(for: .number) == "regex")
        #expect(SmartPlaylistCriteria.Condition.inLast.displayName(for: .text) == "inLast")
        // The same condition reads differently per kind.
        let greater = SmartPlaylistCriteria.Condition.greaterThan
        #expect(greater.displayName(for: .duration) != greater.displayName(for: .number))
        #expect(greater.displayName(for: .date) != greater.displayName(for: .number))
    }

    @Test("the operators a field offers read differently from one another in its editor")
    func offeredOperatorLabelsAreDistinct() {
        for field in SmartField.allCases {
            let labels = field.operators.map { $0.displayName(for: field.valueKind) }
            #expect(Set(labels).count == labels.count, "\(field)")
            #expect(labels.allSatisfy { !$0.isEmpty }, "\(field)")
        }
    }

    // MARK: - Regex

    @Test("regex helpers validate and match patterns, treating invalid patterns as no match")
    func regex() {
        #expect(SmartPlaylistRegex.isValid("^abc.*$"))
        #expect(!SmartPlaylistRegex.isValid("("))
        #expect(SmartPlaylistRegex.matches("Hello World", pattern: "World$"))
        #expect(!SmartPlaylistRegex.matches("Hello World", pattern: "^World"))
        #expect(!SmartPlaylistRegex.matches("anything", pattern: "("))
        #expect(SmartPlaylistRegex.matches("", pattern: "^$"))
    }

    // MARK: - Dates

    @Test("absolute dates round-trip as yyyy-MM-dd")
    func absoluteDates() throws {
        let date = try #require(SmartPlaylistDate.date(from: "2024-03-09"))
        #expect(SmartPlaylistDate.string(from: date) == "2024-03-09")
        #expect(SmartPlaylistDate.date(from: "not a date") == nil)
        #expect(SmartPlaylistDate.date(from: "") == nil)
        #expect(SmartPlaylistDate.format == "yyyy-MM-dd")
    }

    @Test("relative periods format and parse as <amount><unit>")
    func relativeDates() throws {
        #expect(SmartPlaylistRelativeDate.string(amount: 4, unit: .weeks) == "4weeks")

        let parsed = try #require(SmartPlaylistRelativeDate.parse("12months"))
        #expect(parsed.amount == 12)
        #expect(parsed.unit == .months)
        #expect(SmartPlaylistRelativeDate.parse("7days")?.unit == .days)
        #expect(SmartPlaylistRelativeDate.parse("1years")?.unit == .years)

        for bad in ["", "days", "0days", "-3days", "7", "7parsecs", "7 days", "abc"] {
            #expect(SmartPlaylistRelativeDate.parse(bad) == nil, "\(bad)")
        }

        for unit in SmartPlaylistRelativeDate.Unit.allCases {
            #expect(!unit.displayName.isEmpty)
            #expect(unit.id == unit.rawValue)
        }
    }

    @Test("a relative cutoff is a rolling window ending at the reference time")
    func relativeCutoff() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let days = try #require(SmartPlaylistRelativeDate.cutoff(amount: 7, unit: .days, from: now))
        let weeks = try #require(SmartPlaylistRelativeDate.cutoff(amount: 1, unit: .weeks, from: now))
        #expect(days < now)
        #expect(days == weeks)

        let calendar = Calendar.current
        #expect(calendar.dateComponents([.day], from: days, to: now).day == 7)

        let months = try #require(SmartPlaylistRelativeDate.cutoff(amount: 2, unit: .months, from: now))
        let years = try #require(SmartPlaylistRelativeDate.cutoff(amount: 1, unit: .years, from: now))
        #expect(months < now)
        #expect(years < months)
    }

    // MARK: - Duration

    @Test("duration text parses H:MM:SS, M:SS and SS into seconds")
    func durationParsing() {
        #expect(SmartPlaylistDuration.seconds(from: "90") == 90)
        #expect(SmartPlaylistDuration.seconds(from: "1:30") == 90)
        #expect(SmartPlaylistDuration.seconds(from: "1:01:01") == 3661)
        #expect(SmartPlaylistDuration.seconds(from: "0") == 0)
        for bad in ["", "abc", "1:2:3:4", "-5", "1:-5", "1.5", ":30", "1::30", "9223372036854775807", "99999999999999999:00"] {
            #expect(SmartPlaylistDuration.seconds(from: bad) == nil, "\(bad)")
        }
    }

    @Test("seconds format as H:MM:SS and clamp negatives to zero")
    func durationFormatting() {
        #expect(SmartPlaylistDuration.text(fromSeconds: 0) == "0:00:00")
        #expect(SmartPlaylistDuration.text(fromSeconds: 59) == "0:00:59")
        #expect(SmartPlaylistDuration.text(fromSeconds: 3661) == "1:01:01")
        #expect(SmartPlaylistDuration.text(fromSeconds: 36000) == "10:00:00")
        #expect(SmartPlaylistDuration.text(fromSeconds: -10) == "0:00:00")
        #expect(SmartPlaylistDuration.text(fromSeconds: 90.9) == "0:01:30")
        #expect(SmartPlaylistDuration.text(fromSeconds: 1e300) == "277777:46:40")
    }

    @Test("formatting and parsing round-trip")
    func durationRoundTrip() {
        for seconds in [0.0, 1, 59, 60, 61, 3599, 3600, 86399] {
            #expect(SmartPlaylistDuration.seconds(from: SmartPlaylistDuration.text(fromSeconds: seconds)) == seconds)
        }
    }
}
