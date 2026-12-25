//
// DatabaseManager class extension
//
// This extension contains methods for updating individual tracks based on user
// interaction events like marking as favorite, play count, last played, etc.
//

import Foundation
import GRDB

extension DatabaseManager {
    /// Updates a track's lyrics in extended_metadata
    func updateTrackLyrics(for fullTrack: FullTrack, lyrics: String) async throws {
        guard fullTrack.trackId != nil else {
            throw DatabaseError.invalidTrackId
        }
        
        var updatedTrack = fullTrack
        var extendedMetadata = updatedTrack.extendedMetadata ?? ExtendedMetadata()
        extendedMetadata.lyrics = lyrics
        updatedTrack.extendedMetadata = extendedMetadata
        
        let trackToSave = updatedTrack
        try await dbQueue.write { db in
            try trackToSave.update(db)
        }
    }
}
