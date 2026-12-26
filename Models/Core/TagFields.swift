import Foundation

/// The tag-backed values of a track as the library stores them.
struct TagFields: Equatable {
    var title: String
    var artist: String
    var album: String
    var albumArtist: String?
    var composer: String
    var genre: String
    var year: String
    var trackNumber: Int?
    var totalTracks: Int?
    var discNumber: Int?
    var totalDiscs: Int?
    var compilation: Bool
}

/// What the library shows for a tag that is missing: its "Unknown X" stand-ins.
struct TagPlaceholders {
    var artist: String
    var album: String
    var composer: String
    var genre: String
    var year: String
}

extension TagEdit {
    /// The values `fields` will have once this edit is written and the file is read back.
    ///
    /// Mirrors what re-importing a retagged file produces, so the UI can show the result
    /// before the file is touched: an emptied tag falls back to the placeholder (the file
    /// name for the title), a number that can't be read leaves the old one in place.
    func applying(to fields: TagFields, fallbackTitle: String, placeholders: TagPlaceholders) -> TagFields {
        var out = fields

        func text(_ edit: String?, _ current: String, empty: String) -> String {
            guard let edit else { return current }
            let trimmed = edit.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? empty : trimmed
        }
        func number(_ edit: String?, _ current: Int?) -> Int? {
            guard let edit else { return current }
            let trimmed = edit.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            return Int(trimmed) ?? current
        }

        out.title = text(title, fields.title, empty: fallbackTitle)
        out.artist = text(artist.map(MultiValueTag.normalized), fields.artist, empty: placeholders.artist)
        out.album = text(album, fields.album, empty: placeholders.album)
        out.composer = text(composer, fields.composer, empty: placeholders.composer)
        out.genre = text(genre, fields.genre, empty: placeholders.genre)
        out.year = text(year, fields.year, empty: placeholders.year)
        if let albumArtist {
            let trimmed = albumArtist.trimmingCharacters(in: .whitespacesAndNewlines)
            out.albumArtist = trimmed.isEmpty ? nil : trimmed
        }
        out.trackNumber = number(trackNumber, fields.trackNumber)
        out.totalTracks = number(trackTotal, fields.totalTracks)
        out.discNumber = number(discNumber, fields.discNumber)
        out.totalDiscs = number(discTotal, fields.totalDiscs)
        if let compilation { out.compilation = compilation }
        return out
    }
}
