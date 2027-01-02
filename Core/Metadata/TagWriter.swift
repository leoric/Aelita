//
// TagWriter
//
// Picks the native writer for a file, so that callers don't care about the format.
//

import Foundation

protocol NativeTagWriter {
    static func supports(url: URL) -> Bool
    static func apply(_ edit: TagEdit, to url: URL) throws -> TagSnapshot
    static func applyStats(_ stats: TrackStats, to url: URL) throws
    static func readStats(from url: URL) throws -> TrackStats
    static func applyTrim(_ trim: TrackTrim, to url: URL) throws
    static func readTrim(from url: URL) throws -> TrackTrim
    static func readReplayGain(from url: URL) throws -> ReplayGainFields
    static func applyReplayGain(_ tags: ReplayGainTags, to url: URL, overwrite: Bool) throws
    static func restore(_ snapshot: TagSnapshot, to url: URL) throws
    static func hasArtwork(at url: URL) throws -> Bool
    static func applyArtwork(_ cover: CoverImage, to url: URL) throws
}

extension ID3v2TagWriter: NativeTagWriter {}
extension FLACTagWriter: NativeTagWriter {}
extension M4ATagWriter: NativeTagWriter {}
extension OpusTagWriter: NativeTagWriter {}

enum TagWriter {
    private static var writers: [any NativeTagWriter.Type] {
        [ID3v2TagWriter.self, FLACTagWriter.self, M4ATagWriter.self, OpusTagWriter.self]
    }

    private static func writer(for url: URL) -> (any NativeTagWriter.Type)? {
        // The one gate every tag, rating, trim and ReplayGain write passes through.
        guard !VirtualTrackURL.isVirtual(url) else { return nil }
        return writers.first { $0.supports(url: url) }
    }

    private static func requiredWriter(for url: URL) throws -> any NativeTagWriter.Type {
        guard let writer = writer(for: url) else {
            throw TagWriteError.unsupportedFormat(url.pathExtension)
        }
        return writer
    }

    static func supports(url: URL) -> Bool {
        writer(for: url) != nil
    }

    static func apply(_ edit: TagEdit, to url: URL) throws -> TagSnapshot {
        try requiredWriter(for: url).apply(edit, to: url)
    }

    static func applyStats(_ stats: TrackStats, to url: URL) throws {
        try requiredWriter(for: url).applyStats(stats, to: url)
    }

    static func loadStats(from url: URL) throws -> TrackStats {
        try requiredWriter(for: url).readStats(from: url)
    }

    static func applyTrim(_ trim: TrackTrim, to url: URL) throws {
        try requiredWriter(for: url).applyTrim(trim, to: url)
    }

    static func loadTrim(from url: URL) throws -> TrackTrim {
        try requiredWriter(for: url).readTrim(from: url)
    }

    static func loadReplayGain(from url: URL) throws -> ReplayGainFields {
        try requiredWriter(for: url).readReplayGain(from: url)
    }

    /// Adds the values the file doesn't have, or all of them when `overwrite` is set.
    static func applyReplayGain(_ tags: ReplayGainTags, to url: URL, overwrite: Bool = false) throws {
        try requiredWriter(for: url).applyReplayGain(tags, to: url, overwrite: overwrite)
    }

    static func hasArtwork(at url: URL) throws -> Bool {
        try requiredWriter(for: url).hasArtwork(at: url)
    }

    /// Replaces the front cover, keeping other pictures where the format tells them apart.
    static func applyArtwork(_ cover: CoverImage, to url: URL) throws {
        try requiredWriter(for: url).applyArtwork(cover, to: url)
    }

    static func restore(_ snapshot: TagSnapshot, to url: URL) throws {
        try requiredWriter(for: url).restore(snapshot, to: url)
    }
}
