//
// SmartPlaylistTOML
//
// Reads and writes a smart playlist's rules as a TOML file, so playlists can be shared,
// backed up and edited by hand. Only the rules travel: a smart playlist finds its songs by
// running them against the library it lives in.
//
// Import applies the checks the smart playlist editor applies, so a file can never create
// a playlist the editor would not offer (unknown fields, operators that do not suit the
// field, values of the wrong kind, invalid regular expressions).
//

import Foundation

enum SmartPlaylistTOMLError: Error, LocalizedError, Equatable {
    case syntax(line: Int, message: String)
    case invalid(String)
    case unsupportedVersion(Int)

    var errorDescription: String? {
        switch self {
        case .syntax(let line, let message):
            return String(localized: "Not valid TOML (line \(line): \(message))")
        case .invalid(let message):
            return message
        case .unsupportedVersion(let version):
            return String(localized: "Made by a newer version of Aelita (file format \(version))")
        }
    }
}

enum SmartPlaylistTOML {
    static let fileExtension = "toml"
    static let currentVersion = 1
    private static let maxGroupDepth = 16

    struct Document: Equatable {
        let name: String
        let criteria: SmartPlaylistCriteria
    }

    // MARK: - Export

    static func encode(name: String, criteria: SmartPlaylistCriteria) -> String {
        var lines = headerComment()
        lines.append("")
        lines.append("version = \(currentVersion)")
        lines.append("name = \(quote(name))")
        lines.append("match = \(quote(criteria.matchType.rawValue))")
        if let limit = criteria.limit { lines.append("limit = \(limit)") }
        if let sortBy = criteria.sortBy { lines.append("sort_by = \(quote(sortBy))") }
        lines.append("sort_ascending = \(criteria.sortAscending)")
        lines.append("auto_update = \(criteria.autoUpdate)")
        for rule in criteria.rules {
            appendRule(rule, path: "rules", to: &lines)
        }
        for group in criteria.groups {
            appendGroup(group, path: "groups", to: &lines)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func appendGroup(_ group: SmartPlaylistCriteria.RuleGroup, path: String, to lines: inout [String]) {
        lines.append("")
        lines.append("[[\(path)]]")
        lines.append("match = \(quote(group.matchType.rawValue))")
        for rule in group.rules {
            appendRule(rule, path: "\(path).rules", to: &lines)
        }
        for child in group.groups {
            appendGroup(child, path: "\(path).groups", to: &lines)
        }
    }

    private static func appendRule(_ rule: SmartPlaylistCriteria.Rule, path: String, to lines: inout [String]) {
        lines.append("")
        lines.append("[[\(path)]]")
        lines.append("field = \(quote(rule.field))")
        lines.append("condition = \(quote(rule.condition.rawValue))")
        lines.append("value = \(valueLiteral(for: rule))")
    }

    /// The rule value as the most natural TOML type for its field: numbers and booleans
    /// bare, durations as H:MM:SS (as the editor shows them), everything else as a string.
    private static func valueLiteral(for rule: SmartPlaylistCriteria.Rule) -> String {
        guard let field = SmartField(rawValue: rule.field) else { return quote(rule.value) }
        switch field.valueKind {
        case .boolean where rule.value == "true" || rule.value == "false":
            return rule.value
        case .number where Int(rule.value) != nil:
            return rule.value
        case .duration:
            if let seconds = Double(rule.value) {
                return quote(SmartPlaylistDuration.text(fromSeconds: seconds))
            }
            return quote(rule.value)
        default:
            return quote(rule.value)
        }
    }

    /// A TOML basic string.
    private static func quote(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    result += String(format: "\\u%04X", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }

    /// The comment block at the top of every exported file, saying what the file is and
    /// how to edit it. The field and operator lists come from `SmartField`, so they cannot
    /// drift from what import accepts.
    private static func headerComment() -> [String] {
        var lines = [
            "# Aelita smart playlist",
            "#",
            "# This file describes a smart playlist: a saved search over your music library. It holds",
            "# the rules only, not the tracks. Importing it (File > Import Playlists) creates a smart",
            "# playlist that finds its tracks by running these rules against the library it is imported",
            "# into, so it works on any machine, whatever files that library contains.",
            "#",
            "# Lines starting with # are comments and are ignored. The file can be edited by hand.",
            "#",
            "# Top-level keys",
            "#   version         Version of this file format (currently \(currentVersion)).",
            "#   name            Name of the playlist.",
            "#   match           \"all\": a track must match every rule. \"any\": at least one rule is enough.",
            "#   limit           Keep at most this many tracks. Leave it out for no limit.",
            "#   sort_by         Which tracks are kept when limit is set, and their order: \(sortKeys.joined(separator: ", ")).",
            "#   sort_ascending  true: lowest or oldest first. false: highest or newest first.",
            "#   auto_update     true: the playlist follows library changes. false: filled once, then frozen.",
            "#",
            "# Rules",
            "#   Each [[rules]] table is one test, with the keys field, condition and value.",
            "#   A [[groups]] table is a nested set of tests with its own \"match\". Its tests are written",
            "#   as [[groups.rules]]; to nest deeper use [[groups.groups]] and [[groups.groups.rules]].",
            "#",
            "# Fields, the conditions each accepts and the value it expects"
        ]

        var order: [String] = []
        var groups: [String: (fields: [String], kind: SmartFieldValueKind, conditions: [String])] = [:]
        for field in SmartField.allCases {
            let conditions = field.operators.map(\.rawValue)
            let key = "\(field.valueKind)|\(conditions.joined(separator: ","))"
            if groups[key] == nil {
                order.append(key)
                groups[key] = ([], field.valueKind, conditions)
            }
            groups[key]?.fields.append(field.rawValue)
        }
        for key in order {
            guard let group = groups[key] else { continue }
            lines.append("#   \(group.fields.joined(separator: ", "))")
            lines.append("#       conditions: \(group.conditions.joined(separator: ", "))")
            lines.append("#       value:      \(valueHint(for: group.kind))")
        }
        return lines
    }

    private static func valueHint(for kind: SmartFieldValueKind) -> String {
        switch kind {
        case .text: return "text (a regular expression for the \"regex\" condition)"
        case .number: return "a whole number"
        case .duration: return "H:MM:SS or M:SS, e.g. \"3:30\" (or a number of seconds)"
        case .date: return "\"yyyy-MM-dd\", or with inLast / notInLast a period such as \"4weeks\" (days, weeks, months, years)"
        case .boolean: return "true or false"
        }
    }

    /// `sort_by` values the playlist backend understands.
    private static var sortKeys: [String] {
        SmartField.sortableFields.map(\.rawValue) + ["filename"]
    }

    // MARK: - Import

    /// Parse a smart playlist file. `fallbackName` is used when the file has no `name`.
    static func decode(_ text: String, fallbackName: String) throws -> Document {
        let root: [String: TOMLValue]
        do {
            root = try TOMLParser.parse(text)
        } catch let error as TOMLParseError {
            throw SmartPlaylistTOMLError.syntax(line: error.line, message: error.message)
        }

        if let versionValue = root["version"] {
            guard case .integer(let version) = versionValue, version >= 1 else {
                throw invalid("version must be a whole number, 1 or higher")
            }
            if version > currentVersion { throw SmartPlaylistTOMLError.unsupportedVersion(version) }
        }

        let name = try string(root, "name", context: "") ?? ""
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)

        let body = try decodeGroup(root, context: "", depth: 0)
        guard countRules(rules: body.rules, groups: body.groups) > 0 else {
            throw invalid(String(localized: "The file has no rules. Add at least one [[rules]] table."))
        }

        var limit: Int?
        if let value = try int(root, "limit", context: "") {
            guard value >= 1 else { throw invalid(String(localized: "limit must be 1 or higher")) }
            limit = value
        }

        var sortBy: String?
        if let value = try string(root, "sort_by", context: "") {
            guard sortKeys.contains(value) else {
                throw invalid(String(localized: "sort_by '\(value)' is not one of: \(sortKeys.joined(separator: ", "))"))
            }
            sortBy = value
        }

        let sortAscending = try bool(root, "sort_ascending", context: "") ?? true
        let autoUpdate = try bool(root, "auto_update", context: "") ?? true

        let criteria = SmartPlaylistCriteria(
            matchType: body.matchType,
            rules: body.rules,
            groups: body.groups,
            limit: limit,
            sortBy: sortBy,
            sortAscending: sortAscending,
            autoUpdate: autoUpdate
        )
        return Document(name: trimmedName.isEmpty ? fallbackName : trimmedName, criteria: criteria)
    }

    private static func decodeGroup(
        _ table: [String: TOMLValue],
        context: String,
        depth: Int
    ) throws -> SmartPlaylistCriteria.RuleGroup {
        guard depth <= maxGroupDepth else {
            throw invalid(String(localized: "Groups are nested more than \(maxGroupDepth) levels deep"))
        }

        var matchType = SmartPlaylistCriteria.MatchType.all
        if let value = try string(table, "match", context: context) {
            guard let parsed = SmartPlaylistCriteria.MatchType(rawValue: value) else {
                throw invalid(String(localized: "\(lead(context))match must be \"all\" or \"any\", not '\(value)'"))
            }
            matchType = parsed
        }

        var rules: [SmartPlaylistCriteria.Rule] = []
        for (index, ruleTable) in try tables(table, "rules", context: context).enumerated() {
            rules.append(try decodeRule(ruleTable, context: join(context, "rules #\(index + 1)")))
        }

        var groups: [SmartPlaylistCriteria.RuleGroup] = []
        for (index, groupTable) in try tables(table, "groups", context: context).enumerated() {
            groups.append(try decodeGroup(groupTable, context: join(context, "groups #\(index + 1)"), depth: depth + 1))
        }

        return SmartPlaylistCriteria.RuleGroup(matchType: matchType, rules: rules, groups: groups)
    }

    private static func decodeRule(_ table: [String: TOMLValue], context: String) throws -> SmartPlaylistCriteria.Rule {
        guard let fieldName = try string(table, "field", context: context) else {
            throw invalid(String(localized: "\(lead(context))field is missing"))
        }
        guard let field = SmartField(rawValue: fieldName) else {
            let known = SmartField.allCases.map(\.rawValue).joined(separator: ", ")
            throw invalid(String(localized: "\(lead(context))unknown field '\(fieldName)'. Fields: \(known)"))
        }

        guard let conditionName = try string(table, "condition", context: context) else {
            throw invalid(String(localized: "\(lead(context))condition is missing"))
        }
        guard let condition = SmartPlaylistCriteria.Condition(rawValue: conditionName), field.operators.contains(condition) else {
            let allowed = field.operators.map(\.rawValue).joined(separator: ", ")
            throw invalid(String(localized: "\(lead(context))'\(conditionName)' cannot be used with \(fieldName). Use one of: \(allowed)"))
        }

        guard let raw = table["value"] else {
            throw invalid(String(localized: "\(lead(context))value is missing"))
        }
        let value = try decodeValue(raw, field: field, condition: condition, context: context)
        return SmartPlaylistCriteria.Rule(field: field.rawValue, condition: condition, value: value)
    }

    /// Convert a TOML value to the string the rule stores, checking it suits the field.
    private static func decodeValue(
        _ raw: TOMLValue,
        field: SmartField,
        condition: SmartPlaylistCriteria.Condition,
        context: String
    ) throws -> String {
        let wrongType = invalid(String(localized: "\(lead(context))value has the wrong type for \(field.rawValue)"))

        switch field.valueKind {
        case .text:
            let text: String
            switch raw {
            case .string(let value): text = value
            case .integer(let value): text = String(value)
            case .double(let value): text = String(value)
            case .bool(let value): text = String(value)
            default: throw wrongType
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw invalid(String(localized: "\(lead(context))value is empty")) }
            if condition == .regex, !SmartPlaylistRegex.isValid(trimmed) {
                throw invalid(String(localized: "\(lead(context))'\(trimmed)' is not a valid regular expression"))
            }
            return trimmed

        case .number:
            switch raw {
            case .integer(let value):
                return String(value)
            case .string(let value):
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard Int(trimmed) != nil else { throw invalid(String(localized: "\(lead(context))'\(trimmed)' is not a whole number")) }
                return trimmed
            default:
                throw wrongType
            }

        case .duration:
            switch raw {
            case .integer(let value) where value >= 0:
                return String(value)
            case .string(let value):
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let seconds = SmartPlaylistDuration.seconds(from: trimmed) else {
                    throw invalid(String(localized: "\(lead(context))'\(trimmed)' is not a duration like \"3:30\""))
                }
                return String(Int(seconds))
            default:
                throw wrongType
            }

        case .date:
            guard case .string(let value) = raw else { throw wrongType }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let isPeriod = SmartPlaylistRelativeDate.parse(trimmed) != nil
            let isDay = SmartPlaylistDate.date(from: trimmed) != nil
            // Relative operators need a period. The others take a day; a period is also
            // accepted there because the built-in Recently Played playlist stores one.
            guard condition.isRelativeDate ? isPeriod : (isDay || isPeriod) else {
                let expected = condition.isRelativeDate ? "a period such as \"4weeks\"" : "a date like \"2024-01-31\""
                throw invalid(String(localized: "\(lead(context))'\(trimmed)' is not \(expected)"))
            }
            return trimmed

        case .boolean:
            switch raw {
            case .bool(let value):
                return String(value)
            case .string(let value) where value == "true" || value == "false":
                return value
            default:
                throw wrongType
            }
        }
    }

    // MARK: - Table access

    private static func countRules(rules: [SmartPlaylistCriteria.Rule], groups: [SmartPlaylistCriteria.RuleGroup]) -> Int {
        rules.count + groups.reduce(0) { $0 + countRules(rules: $1.rules, groups: $1.groups) }
    }

    private static func tables(_ table: [String: TOMLValue], _ key: String, context: String) throws -> [[String: TOMLValue]] {
        switch table[key] {
        case nil:
            return []
        case .array(let items)?:
            return try items.map { (item: TOMLValue) throws -> [String: TOMLValue] in
                guard case .table(let child) = item else {
                    throw invalid(String(localized: "\(lead(context))\(key) must be written as [[\(key)]] tables"))
                }
                return child
            }
        default:
            throw invalid(String(localized: "\(lead(context))\(key) must be written as [[\(key)]] tables, with double brackets"))
        }
    }

    private static func string(_ table: [String: TOMLValue], _ key: String, context: String) throws -> String? {
        switch table[key] {
        case nil: return nil
        case .string(let value)?: return value
        default: throw invalid(String(localized: "\(lead(context))\(key) must be text"))
        }
    }

    private static func int(_ table: [String: TOMLValue], _ key: String, context: String) throws -> Int? {
        switch table[key] {
        case nil: return nil
        case .integer(let value)?: return value
        default: throw invalid(String(localized: "\(lead(context))\(key) must be a whole number"))
        }
    }

    private static func bool(_ table: [String: TOMLValue], _ key: String, context: String) throws -> Bool? {
        switch table[key] {
        case nil: return nil
        case .bool(let value)?: return value
        default: throw invalid(String(localized: "\(lead(context))\(key) must be true or false"))
        }
    }

    private static func invalid(_ message: String) -> SmartPlaylistTOMLError {
        .invalid(message)
    }

    private static func join(_ context: String, _ part: String) -> String {
        context.isEmpty ? part : "\(context) > \(part)"
    }

    /// "rules #2: " style lead-in for error messages, empty at the top level.
    private static func lead(_ context: String) -> String {
        context.isEmpty ? "" : "\(context): "
    }
}
