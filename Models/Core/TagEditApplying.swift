import Foundation

extension TagPlaceholders {
    static var library: TagPlaceholders {
        TagPlaceholders(
            artist: LibraryFilterType.artists.unknownPlaceholder,
            album: LibraryFilterType.albums.unknownPlaceholder,
            composer: LibraryFilterType.composers.unknownPlaceholder,
            genre: LibraryFilterType.genres.unknownPlaceholder,
            year: LibraryFilterType.years.unknownPlaceholder
        )
    }
}

extension Track {
    /// `Track` doesn't carry track/disc totals or the compilation flag, so those stay at
    /// their defaults here and are ignored when the result is read back.
    var tagFields: TagFields {
        TagFields(
            title: title, artist: artist, album: album, albumArtist: albumArtist,
            composer: composer, genre: genre, year: year,
            trackNumber: trackNumber, totalTracks: nil, discNumber: discNumber, totalDiscs: nil,
            compilation: false
        )
    }

    /// This track as it will look after `edit`. Keeps the identity.
    func applying(_ edit: TagEdit) -> Track {
        var track = self
        let fields = edit.applying(
            to: tagFields,
            fallbackTitle: url.deletingPathExtension().lastPathComponent,
            placeholders: .library
        )
        track.title = fields.title
        track.artist = fields.artist
        track.album = fields.album
        track.albumArtist = fields.albumArtist
        track.composer = fields.composer
        track.genre = fields.genre
        track.year = fields.year
        track.trackNumber = fields.trackNumber
        track.discNumber = fields.discNumber
        return track
    }

    /// The same track under a new identity. Table rows are keyed by `id`, and a row whose
    /// `id` is unchanged isn't redrawn, so a visibly changed track needs a new one.
    func renewed() -> Track {
        var track = self
        track.id = UUID()
        return track
    }

    /// Takes over everything the database knows, keeping this instance's identity and
    /// artwork (unless the album changed).
    mutating func adoptDatabaseFields(from other: Track) {
        title = other.title
        artist = other.artist
        album = other.album
        albumArtist = other.albumArtist
        composer = other.composer
        genre = other.genre
        year = other.year
        duration = other.duration
        folderId = other.folderId
        lossless = other.lossless
        codec = other.codec
        bitrate = other.bitrate
        sampleRate = other.sampleRate
        channels = other.channels
        isFavorite = other.isFavorite
        playCount = other.playCount
        lastPlayedDate = other.lastPlayedDate
        rating = other.rating
        trackNumber = other.trackNumber
        discNumber = other.discNumber
        isDuplicate = other.isDuplicate
        dateAdded = other.dateAdded
        if albumId != other.albumId || !hasArtwork {
            setArtworkData(other.albumArtworkData, fingerprint: other.artworkFingerprint)
            artworkReference = other.artworkReference
        }
        albumId = other.albumId
    }

    /// This track with the artwork `old` already had loaded, if it is the same album and
    /// this copy (typically a fresh database row) has none.
    func carryingArtwork(from old: Track) -> Track {
        guard !hasArtwork, albumId == old.albumId, old.hasArtwork else { return self }
        var track = self
        track.setArtworkData(old.albumArtworkData, fingerprint: old.artworkFingerprint)
        track.artworkReference = old.artworkReference
        return track
    }
}

extension FullTrack {
    var tagFields: TagFields {
        TagFields(
            title: title, artist: artist, album: album, albumArtist: albumArtist,
            composer: composer, genre: genre, year: year,
            trackNumber: trackNumber, totalTracks: totalTracks, discNumber: discNumber, totalDiscs: totalDiscs,
            compilation: compilation
        )
    }

    func applying(_ edit: TagEdit) -> FullTrack {
        var track = self
        let fields = edit.applying(
            to: tagFields,
            fallbackTitle: url.deletingPathExtension().lastPathComponent,
            placeholders: .library
        )
        track.title = fields.title
        track.artist = fields.artist
        track.album = fields.album
        track.albumArtist = fields.albumArtist
        track.composer = fields.composer
        track.genre = fields.genre
        track.year = fields.year
        track.trackNumber = fields.trackNumber
        track.totalTracks = fields.totalTracks
        track.discNumber = fields.discNumber
        track.totalDiscs = fields.totalDiscs
        track.compilation = fields.compilation
        return track
    }
}
