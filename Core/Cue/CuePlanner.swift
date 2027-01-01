//
// CuePlanner
//
// Decides, for one scanned folder tree, which virtual tracks its CUE sheets define and
// which audio files must therefore not be imported on their own.
//

import Foundation

struct CueTrackPlan: Equatable {
    let cueURL: URL
    let audioURL: URL
    let sheet: CueSheet
    let track: CueSheet.Track
    /// Where the next track of the same file starts; nil for a file's last track.
    let endMs: Int?
    /// Identity of the virtual track: a path "inside" the sheet, such as `album.cue/03.flac`.
    /// Nothing exists there, so any code that mistakes it for a file fails without harm.
    let url: URL
}

struct CuePlan {
    var tracks: [CueTrackPlan] = []
    /// Audio files represented by `tracks`, or lying next to a sheet in a disc-image format.
    var hidden: Set<String> = []
    var unreadable: [String] = []
}

enum CuePlanner {
    /// Formats used for disc images. In a folder with a working sheet they are never
    /// imported directly.
    static let discImageExtensions: Set<String> = ["ape", "wav", "flac", "wv", "tta"]

    static func plan(
        cueFiles: [URL],
        audioFiles: [URL],
        read: (URL) -> Data? = { try? Data(contentsOf: $0) }
    ) -> CuePlan {
        var plan = CuePlan()
        guard !cueFiles.isEmpty else { return plan }

        var byDirectory: [String: [URL]] = [:]
        for file in audioFiles {
            byDirectory[file.deletingLastPathComponent().path, default: []].append(file)
        }

        var sheets: [(url: URL, sheet: CueSheet, files: [String: URL])] = []
        for cueURL in cueFiles {
            guard let data = read(cueURL), let text = CueSheet.decode(data) else {
                plan.unreadable.append(cueURL.path)
                continue
            }
            let sheet = CueSheet.parse(text)
            // A sheet listing one file per track indexes no disc image. Those files are
            // tracks already, and stay writable.
            guard Dictionary(grouping: sheet.tracks, by: \.fileName).values.contains(where: { $0.count > 1 }) else {
                continue
            }
            var files: [String: URL] = [:]
            let names = Set(sheet.tracks.map(\.fileName))
            for name in names {
                files[name] = resolve(name, of: cueURL, isOnlyFile: names.count == 1, in: byDirectory)
            }
            if !files.isEmpty { sheets.append((cueURL, sheet, files)) }
        }

        // Several sheets can describe one rip (`album.cue`, `album.ape.cue`). The one named
        // after its audio file wins, then the first by path.
        func isNamedAfterAudio(_ entry: (url: URL, sheet: CueSheet, files: [String: URL])) -> Bool {
            let stem = entry.url.deletingPathExtension().lastPathComponent.lowercased()
            return entry.files.values.contains {
                stem == $0.lastPathComponent.lowercased()
                    || stem == $0.deletingPathExtension().lastPathComponent.lowercased()
            }
        }
        sheets.sort {
            let lhs = isNamedAfterAudio($0), rhs = isNamedAfterAudio($1)
            return lhs == rhs ? $0.url.path < $1.url.path : lhs
        }

        var claimed: Set<String> = []
        var directories: Set<String> = []
        for entry in sheets {
            var usedNames: Set<String> = []
            var added: Set<String> = []
            for (index, track) in entry.sheet.tracks.enumerated() {
                guard let audio = entry.files[track.fileName], !claimed.contains(audio.path) else { continue }
                let next = entry.sheet.tracks.dropFirst(index + 1).first { $0.fileName == track.fileName }
                let endMs = next?.startMs
                if let endMs, endMs <= track.startMs { continue }

                let ext = audio.pathExtension.lowercased()
                var name = String(format: "%02d.%@", track.number, ext)
                if !usedNames.insert(name).inserted {
                    name = String(format: "%02d-%d.%@", track.number, index, ext)
                    usedNames.insert(name)
                }
                plan.tracks.append(CueTrackPlan(
                    cueURL: entry.url, audioURL: audio, sheet: entry.sheet, track: track, endMs: endMs,
                    url: URL(fileURLWithPath: entry.url.path + "/" + name, isDirectory: false)
                ))
                added.insert(audio.path)
            }
            guard !added.isEmpty else { continue }
            claimed.formUnion(added)
            directories.insert(entry.url.deletingLastPathComponent().path)
        }

        plan.hidden = claimed
        for directory in directories {
            for file in byDirectory[directory] ?? []
            where discImageExtensions.contains(file.pathExtension.lowercased()) {
                plan.hidden.insert(file.path)
            }
        }
        return plan
    }

    /// Finds the audio file a `FILE` line means. Sheets often still name the `.wav` of the
    /// original rip after it was compressed to FLAC or APE.
    private static func resolve(
        _ name: String, of cueURL: URL, isOnlyFile: Bool, in byDirectory: [String: [URL]]
    ) -> URL? {
        let relative = name.replacingOccurrences(of: "\\", with: "/")
        let components = relative.split(separator: "/").map(String.init)
        guard let fileName = components.last?.lowercased() else { return nil }

        let base = cueURL.deletingLastPathComponent()
        // A relative subfolder is honoured; anything absolute (another machine) is not.
        var directory = base
        if components.count > 1, !relative.hasPrefix("/"), !components[0].hasSuffix(":") {
            for component in components.dropLast() where component != "." && component != ".." {
                directory = directory.appendingPathComponent(component, isDirectory: true)
            }
        }
        let candidates = (byDirectory[directory.path] ?? byDirectory[base.path] ?? [])
            .sorted { $0.path < $1.path }

        if let exact = candidates.first(where: { $0.lastPathComponent.lowercased() == fileName }) {
            return exact
        }
        func stem(_ text: String) -> String { (text as NSString).deletingPathExtension.lowercased() }
        func preferred(_ matches: [URL]) -> URL? {
            matches.first { discImageExtensions.contains($0.pathExtension.lowercased()) } ?? matches.first
        }
        if let match = preferred(candidates.filter { stem($0.lastPathComponent) == stem(fileName) }) {
            return match
        }
        guard isOnlyFile else { return nil }
        let cueStem = stem(cueURL.lastPathComponent)
        return preferred(candidates.filter {
            stem($0.lastPathComponent) == cueStem || $0.lastPathComponent.lowercased() == cueStem
        })
    }
}
