//
// TrackSource
//
// Where a library track's audio comes from. A track is no longer assumed to be a file:
// `url` is its identity, `playbackURL` is what the engine opens, and only `isWritable`
// tracks may have their file tagged, moved or deleted.
//

import Foundation

enum TrackSource: Equatable, Hashable {
    /// A file of its own.
    case file
    /// A stretch of a disc image, described by a CUE sheet.
    case cue(audioPath: String, startMs: Int, endMs: Int?)
    /// A song on a Subsonic server such as Navidrome, fetched into a local cache to play.
    case subsonic(songId: String)

    var isWritable: Bool { self == .file }

    static let columns = ["source_type", "source_ref", "segment_start_ms", "segment_end_ms"]

    init(type: String?, ref: String?, startMs: Int?, endMs: Int?) {
        switch (type, ref) {
        case let ("cue", ref?): self = .cue(audioPath: ref, startMs: startMs ?? 0, endMs: endMs)
        case let ("subsonic", ref?): self = .subsonic(songId: ref)
        default: self = .file
        }
    }

    var columnValues: (type: String, ref: String?, startMs: Int?, endMs: Int?) {
        switch self {
        case .file: return ("file", nil, nil, nil)
        case let .cue(path, start, end): return ("cue", path, start, end)
        case let .subsonic(id): return ("subsonic", id, nil, nil)
        }
    }
}

/// The part of a file that a virtual track plays.
struct AudioSegment: Equatable {
    var startMs: Int
    var endMs: Int?

    var start: TimeInterval { Double(startMs) / 1000 }
    var end: TimeInterval? { endMs.map { Double($0) / 1000 } }

    /// The segment's length within a file of `fileDuration` seconds.
    func duration(in fileDuration: TimeInterval) -> TimeInterval {
        max(min(end ?? fileDuration, fileDuration) - start, 0)
    }
}

protocol SourcedTrack {
    var url: URL { get }
    var source: TrackSource { get }
}

extension SourcedTrack {
    var isWritable: Bool { source.isWritable }

    /// The local file the engine opens. For a server track it may not be downloaded yet.
    var playbackURL: URL {
        if case let .cue(path, _, _) = source { return URL(fileURLWithPath: path, isDirectory: false) }
        return url
    }

    var segment: AudioSegment? {
        guard case let .cue(_, start, end) = source else { return nil }
        return AudioSegment(startMs: start, endMs: end)
    }

    var isRemote: Bool {
        if case .subsonic = source { return true }
        return false
    }

    /// The folder the track is browsed under.
    var containingDirectory: URL {
        let parent = url.deletingLastPathComponent()
        if case .cue = source { return parent.deletingLastPathComponent() }
        return parent
    }

    /// Whether `next` carries straight on from this track in the same audio file, so that
    /// playback can run across the boundary untouched.
    func isContinued(by next: some SourcedTrack) -> Bool {
        guard case let .cue(path, _, end?) = source,
              case let .cue(nextPath, nextStart, _) = next.source else { return false }
        return path == nextPath && end == nextStart
    }
}

enum VirtualTrackURL {
    /// Recognises a virtual track's identity from the URL alone, for code that has no track.
    static func isVirtual(_ url: URL) -> Bool {
        if RemoteTrackCache.contains(url) { return true }
        let parent = url.deletingLastPathComponent()
        guard parent.pathExtension.lowercased() == "cue" else { return false }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory)
        return !(exists && isDirectory.boolValue)
    }
}
