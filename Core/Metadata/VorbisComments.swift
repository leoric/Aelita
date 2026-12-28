//
// VorbisComments
//
// The Vorbis comment block shared by FLAC (`FLACTagWriter`) and Ogg Opus (`OpusTagWriter`):
// parsing, serialising and applying a `TagEdit` or `TrackStats` to the comments.
//
// Comments are handled as `ID3v2Frame`s so that `TagSnapshot` can carry them: `id` is the
// upper-cased field name and `data` the whole "NAME=value" entry as stored. Only the
// comments named in an edit are touched; all others are carried over as they are.
//

import Foundation

enum VorbisComments {
    // MARK: - Parsing and serialising

    /// Parses a Vorbis comment block (vendor, then the comments). Whatever follows the last
    /// comment in `data` (padding, for instance) is not looked at.
    static func parse(_ data: [UInt8]) throws -> (vendor: [UInt8], comments: [ID3v2Frame]) {
        var position = 0

        func length() throws -> Int {
            guard position + 4 <= data.count else { throw TagWriteError.corruptTag }
            let value = (0..<4).reduce(0) { $0 | (Int(data[position + $1]) << (8 * $1)) }
            position += 4
            return value
        }
        func bytes(_ count: Int) throws -> [UInt8] {
            guard count <= data.count - position else { throw TagWriteError.corruptTag }
            defer { position += count }
            return Array(data[position..<position + count])
        }

        let vendor = try bytes(length())
        var comments: [ID3v2Frame] = []
        for _ in 0..<(try length()) {
            let entry = try bytes(length())
            let name = entry.prefix { $0 != UInt8(ascii: "=") }
            comments.append(ID3v2Frame(id: String(decoding: name, as: UTF8.self).uppercased(), flags: 0, data: entry))
        }
        return (vendor, comments)
    }

    // MARK: - Snapshots

    /// Captures the entries named by `keys`, exactly as stored, so that `restore` can put
    /// them back. A key with no entries is captured as empty, so that restoring removes
    /// whatever the edit added under it.
    static func snapshot(of comments: [ID3v2Frame], keys: Set<String>) -> TagSnapshot {
        var snapshot = TagSnapshot(frames: [:])
        for key in keys {
            snapshot.frames[key] = comments.filter { $0.id == key }
        }
        return snapshot
    }

    // MARK: - Applying edits

    /// Every field name an edit may write or remove, including common aliases.
    private static func keys(_ field: String) -> [String] {
        switch field {
        case "ALBUMARTIST": return ["ALBUMARTIST", "ALBUM ARTIST", "ALBUM_ARTIST"]
        case "DATE": return ["DATE", "YEAR"]
        case "PLAYCOUNT": return ["PLAYCOUNT", "PLAY_COUNT"]
        case "LASTPLAYED": return ["LASTPLAYED", "LAST_PLAYED"]
        case "TRACKTOTAL": return ["TRACKTOTAL", "TOTALTRACKS"]
        case "DISCTOTAL": return ["DISCTOTAL", "TOTALDISCS"]
        case "COMPILATION": return ["COMPILATION", "ITUNESCOMPILATION"]
        default: return [field]
        }
    }

    static func touchedKeys(for edit: TagEdit) -> Set<String> {
        var fields: [String] = []
        if edit.title != nil { fields.append("TITLE") }
        if edit.artist != nil { fields.append("ARTIST") }
        if edit.album != nil { fields.append("ALBUM") }
        if edit.albumArtist != nil { fields.append("ALBUMARTIST") }
        if edit.composer != nil { fields.append("COMPOSER") }
        if edit.genre != nil { fields.append("GENRE") }
        if edit.year != nil { fields.append("DATE") }
        // Number and total can share one "3/12" entry, so both are captured together.
        if edit.trackNumber != nil || edit.trackTotal != nil { fields += ["TRACKNUMBER", "TRACKTOTAL"] }
        if edit.discNumber != nil || edit.discTotal != nil { fields += ["DISCNUMBER", "DISCTOTAL"] }
        if edit.compilation != nil { fields.append("COMPILATION") }
        return Set(fields.flatMap { keys($0) })
    }

    static func apply(_ edit: TagEdit, to comments: inout [ID3v2Frame]) {
        set("TITLE", edit.title, in: &comments)
        set("ARTIST", values: edit.artist.map(MultiValueTag.split), in: &comments)
        set("ALBUM", edit.album, in: &comments)
        set("ALBUMARTIST", edit.albumArtist, in: &comments)
        set("COMPOSER", edit.composer, in: &comments)
        set("GENRE", edit.genre, in: &comments)
        set("DATE", edit.year, in: &comments)

        setPair("TRACKNUMBER", "TRACKTOTAL", edit.trackNumber, edit.trackTotal, in: &comments)
        setPair("DISCNUMBER", "DISCTOTAL", edit.discNumber, edit.discTotal, in: &comments)

        if let compilation = edit.compilation {
            set("COMPILATION", compilation ? "1" : "", in: &comments)
            if compilation {
                comments.append(comment("ITUNESCOMPILATION", "1"))
            }
        }
    }

    /// Replaces (or removes, for an empty string) a field and its aliases. `nil` leaves it
    /// alone. The new entry takes the position of the first old one.
    private static func set(_ field: String, _ value: String?, in comments: inout [ID3v2Frame]) {
        set(field, values: value.map { $0.isEmpty ? [] : [$0] }, in: &comments)
    }

    /// Like `set(_:_:in:)`, with one entry per value. No values removes the field.
    private static func set(_ field: String, values: [String]?, in comments: inout [ID3v2Frame]) {
        guard let values else { return }
        let names = keys(field)
        let firstIndex = comments.firstIndex { names.contains($0.id) }
        comments.removeAll { names.contains($0.id) }
        comments.insert(
            contentsOf: values.map { comment(field, $0) },
            at: min(firstIndex ?? comments.count, comments.count)
        )
    }

    /// Writes number and total as two fields, splitting a legacy "3/12" number so that the
    /// part which isn't being edited survives.
    private static func setPair(
        _ numberField: String,
        _ totalField: String,
        _ number: String?,
        _ total: String?,
        in comments: inout [ID3v2Frame]
    ) {
        guard number != nil || total != nil else { return }

        let parts = (value(of: numberField, in: comments) ?? "")
            .split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let oldNumber = parts.first ?? ""
        let oldTotal = value(of: totalField, in: comments) ?? (parts.count > 1 ? parts[1] : "")

        set(numberField, number ?? oldNumber, in: &comments)
        set(totalField, total ?? oldTotal, in: &comments)
    }

    private static func value(of field: String, in comments: [ID3v2Frame]) -> String? {
        for name in keys(field) {
            if let entry = comments.first(where: { $0.id == name }),
               let separator = entry.data.firstIndex(of: UInt8(ascii: "=")) {
                return String(decoding: entry.data[(separator + 1)...], as: UTF8.self)
            }
        }
        return nil
    }

    private static func comment(_ field: String, _ value: String) -> ID3v2Frame {
        ID3v2Frame(id: field, flags: 0, data: Array("\(field)=\(value)".utf8))
    }

    // MARK: - Serialisation

    static func serialize(_ comments: [ID3v2Frame], vendor: [UInt8]) -> [UInt8] {
        func length(_ value: Int) -> [UInt8] {
            (0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) }
        }
        var out = length(vendor.count) + vendor + length(comments.count)
        for comment in comments {
            out += length(comment.data.count) + comment.data
        }
        return out
    }

    // MARK: - Statistics

    /// Writes RATING (20-100), PLAYCOUNT, LASTPLAYED and FAVORITE.
    static func applyStats(_ stats: TrackStats, to comments: inout [ID3v2Frame]) {
        set("RATING", stats.rating.map { (1...5).contains($0) ? String($0 * 20) : "" }, in: &comments)
        set("PLAYCOUNT", stats.playCount.map(String.init), in: &comments)
        set("LASTPLAYED", stats.lastPlayed.map(TrackStats.string), in: &comments)
        set("FAVORITE", stats.isFavorite.map { $0 ? "1" : "0" }, in: &comments)
    }

    static func stats(from comments: [ID3v2Frame]) -> TrackStats {
        TrackStats(
            rating: TrackStats.stars(from: value(of: "RATING", in: comments)),
            playCount: TrackStats.playCount(from: value(of: "PLAYCOUNT", in: comments)),
            lastPlayed: value(of: "LASTPLAYED", in: comments).flatMap(TrackStats.date),
            isFavorite: value(of: "FAVORITE", in: comments).map { $0 == "1" }
        )
    }

    // MARK: - ReplayGain

    static func replayGainFields(in comments: [ID3v2Frame]) -> ReplayGainFields {
        var fields: ReplayGainFields = []
        for (field, name) in ReplayGainTags.replayGainNames where value(of: name, in: comments) != nil {
            fields.insert(field)
        }
        if value(of: ReplayGainTags.soundCheckName.uppercased(), in: comments) != nil { fields.insert(.soundCheck) }
        return fields
    }

    static func applyReplayGain(_ tags: ReplayGainTags, to comments: inout [ID3v2Frame], overwrite: Bool = false) {
        let kept: ReplayGainFields = overwrite ? [] : replayGainFields(in: comments)
        for (field, name, value) in tags.replayGainValues where !kept.contains(field) {
            set(name, value, in: &comments)
        }
        if !kept.contains(.soundCheck) {
            set(ReplayGainTags.soundCheckName.uppercased(), tags.soundCheck, in: &comments)
        }
    }

    // MARK: - Trim

    /// Writes STARTTIME and STOPTIME, replacing any alias of them.
    static func applyTrim(_ trim: TrackTrim, to comments: inout [ID3v2Frame]) {
        comments.removeAll { TrackTrim.allNames.contains($0.id) }
        set("STARTTIME", trim.startMs.map(TrackTrim.tagValue), in: &comments)
        set("STOPTIME", trim.endMs.map(TrackTrim.tagValue), in: &comments)
    }

    static func trim(from comments: [ID3v2Frame]) -> TrackTrim {
        var tags: [String: [String]] = [:]
        for name in TrackTrim.allNames {
            tags[name] = value(of: name, in: comments).map { [$0] }
        }
        return TrackTrim(tags: tags)
    }

    /// Puts the comments captured in `snapshot` back, undoing the write that produced it.
    static func restore(_ snapshot: TagSnapshot, into comments: inout [ID3v2Frame]) {
        comments.removeAll { snapshot.frames.keys.contains($0.id) }
        comments.append(contentsOf: snapshot.frames.values.flatMap { $0 })
    }
}
