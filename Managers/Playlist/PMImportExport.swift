//
// PlaylistManager class extension
//
// This extension contains methods for importing and exporting playlists: M3U files for
// regular playlists, and TOML files that carry a smart playlist's rules.
//

import AppKit
import Foundation
import UniformTypeIdentifiers

// MARK: - Import/Export Result Types

enum M3UImportError: Error, LocalizedError {
    case fileReadFailed(filename: String)
    case invalidFormat(filename: String)
    case emptyFile(filename: String)
    
    var errorDescription: String? {
        switch self {
        case .fileReadFailed(let filename):
            return "Could not read file '\(filename)'"
        case .invalidFormat(let filename):
            return "File '\(filename)' has invalid M3U format"
        case .emptyFile(let filename):
            return "File '\(filename)' contains no tracks"
        }
    }
}

enum SmartPlaylistImportError: Error, LocalizedError {
    case invalid(filename: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .invalid(let filename, let reason):
            return String(localized: "Could not import '\(filename)': \(reason)")
        }
    }
}

/// How smart playlists are written when exporting.
enum SmartPlaylistExportFormat: String, CaseIterable, Identifiable {
    /// The rules, as a TOML file that imports back as a smart playlist.
    case rules
    /// The songs the playlist currently holds, as an M3U file.
    case songs

    var id: String { rawValue }
}

/// What to do when an exported file's name is already taken in the destination folder.
enum ExportConflictPolicy {
    /// Overwrite the existing file.
    case replace
    /// Leave the existing file alone and write the new one under a numbered name ("Mix 2.toml").
    case keepBoth
}

struct PlaylistImportResult {
    let playlistName: String
    let totalTracksInFile: Int
    let tracksAdded: Int
    let tracksMissing: [String]
    let error: Error?
    /// Smart playlists hold rules, not files, so one that matches nothing yet still imported.
    var isSmartPlaylist = false
    
    var isSuccess: Bool {
        error == nil && (isSmartPlaylist || tracksAdded > 0)
    }
    
    var hasWarnings: Bool {
        error == nil && !tracksMissing.isEmpty && tracksAdded > 0
    }
    
    var isCompleteFailure: Bool {
        error != nil || (tracksAdded == 0 && totalTracksInFile > 0)
    }
}

struct BulkImportResult {
    let results: [PlaylistImportResult]
    
    var totalFiles: Int { results.count }
    var successful: Int { results.filter { $0.isSuccess && !$0.hasWarnings }.count }
    var withWarnings: Int { results.filter { $0.hasWarnings }.count }
    var failed: Int { results.filter { $0.isCompleteFailure }.count }
    var totalTracksImported: Int { results.reduce(0) { $0 + $1.tracksAdded } }
    var totalTracksMissing: Int { results.reduce(0) { $0 + $1.tracksMissing.count } }
}

struct PlaylistExportResult {
    let playlistName: String
    let error: Error?
    
    var isSuccess: Bool { error == nil }
}

struct BulkExportResult {
    let results: [PlaylistExportResult]
    
    var totalPlaylists: Int { results.count }
    var successful: Int { results.filter { $0.isSuccess }.count }
    var failed: [(playlist: String, error: Error)] {
        results.filter { !$0.isSuccess }.compactMap { result in
            guard let error = result.error else { return nil }
            return (result.playlistName, error)
        }
    }
}

private enum M3UFormat {
    static let header = "#EXTM3U"
    static let infoPrefix = "#EXTINF:"
    static let commentPrefix = "#"
    static let lineEnding = "\r\n"
}

// MARK: - PlaylistManager Extension

extension PlaylistManager {
    // MARK: - Import
    
    func importPlaylists(from urls: [URL]) async -> BulkImportResult {
        let existingNames = await fetchExistingPlaylistNames()
        var usedNames = Set(existingNames.map { $0.lowercased() })
        var results: [PlaylistImportResult] = []
        
        for url in urls {
            let didStartAccess = url.startAccessingSecurityScopedResource()
            let result = await importSinglePlaylist(from: url, usedNames: usedNames)
            results.append(result)
            
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
            
            usedNames.insert(result.playlistName.lowercased())
        }
        
        return BulkImportResult(results: results)
    }
    
    private func fetchExistingPlaylistNames() async -> [String] {
        await MainActor.run { playlists.map { $0.name } }
    }
    
    private func importSinglePlaylist(from url: URL, usedNames: Set<String>) async -> PlaylistImportResult {
        let basePlaylistName = url.deletingPathExtension().lastPathComponent
        let sourceDirectory = url.deletingLastPathComponent()
        
        let fileContent = (try? String(contentsOf: url, encoding: .utf8)) ??
                          (try? String(contentsOf: url, encoding: .isoLatin1))
        
        guard let content = fileContent else {
            Logger.error("Failed to read '\(url.lastPathComponent)' (tried UTF-8 and Latin-1)")
            return PlaylistImportResult(
                playlistName: basePlaylistName,
                totalTracksInFile: 0,
                tracksAdded: 0,
                tracksMissing: [],
                error: M3UImportError.fileReadFailed(filename: url.lastPathComponent)
            )
        }
        
        if url.pathExtension.lowercased() == SmartPlaylistTOML.fileExtension {
            return await processSmartPlaylistTOML(
                content,
                fallbackName: basePlaylistName,
                filename: url.lastPathComponent,
                usedNames: usedNames
            )
        }

        return await processM3UContent(
            content,
            playlistName: basePlaylistName,
            usedNames: usedNames,
            sourceDirectory: sourceDirectory
        )
    }

    /// Create a smart playlist from a TOML file. `tracksAdded` reports how many library songs
    /// the rules match right now.
    private func processSmartPlaylistTOML(
        _ content: String,
        fallbackName: String,
        filename: String,
        usedNames: Set<String>
    ) async -> PlaylistImportResult {
        let document: SmartPlaylistTOML.Document
        do {
            document = try SmartPlaylistTOML.decode(content, fallbackName: fallbackName)
        } catch {
            let reason = error.localizedDescription
            Logger.error("Failed to import smart playlist '\(filename)': \(reason)")
            return PlaylistImportResult(
                playlistName: fallbackName,
                totalTracksInFile: 0,
                tracksAdded: 0,
                tracksMissing: [],
                error: SmartPlaylistImportError.invalid(filename: filename, reason: reason),
                isSmartPlaylist: true
            )
        }

        let uniqueName = generateUniquePlaylistName(baseName: document.name, existingNames: usedNames)
        let matchCount = await countMatches(for: document.criteria)

        await MainActor.run {
            _ = createSmartPlaylist(name: uniqueName, criteria: document.criteria)
        }

        return PlaylistImportResult(
            playlistName: uniqueName,
            totalTracksInFile: 0,
            tracksAdded: matchCount,
            tracksMissing: [],
            error: nil,
            isSmartPlaylist: true
        )
    }
    
    private func processM3UContent(
        _ content: String,
        playlistName: String,
        usedNames: Set<String>,
        sourceDirectory: URL? = nil
    ) async -> PlaylistImportResult {
        let trackPaths = parseM3UContent(content)
        
        guard !trackPaths.isEmpty else {
            Logger.error("Empty M3U file: \(playlistName)")
            return PlaylistImportResult(
                playlistName: playlistName,
                totalTracksInFile: 0,
                tracksAdded: 0,
                tracksMissing: [],
                error: M3UImportError.emptyFile(filename: "\(playlistName).m3u")
            )
        }
        
        let matchResult = await matchTracksToLibrary(
            trackPaths: trackPaths,
            sourceDirectory: sourceDirectory
        )
        
        guard !matchResult.matchedTracks.isEmpty else {
            Logger.error("Import failed - '\(playlistName)': 0/\(trackPaths.count) tracks found in library")
            return PlaylistImportResult(
                playlistName: playlistName,
                totalTracksInFile: trackPaths.count,
                tracksAdded: 0,
                tracksMissing: matchResult.unmatchedPaths,
                error: nil
            )
        }
        
        if !matchResult.unmatchedPaths.isEmpty {
            let sample = matchResult.unmatchedPaths.prefix(3).joined(separator: ", ")
            let more = matchResult.unmatchedPaths.count > 3 ? " (+\(matchResult.unmatchedPaths.count - 3) more)" : ""
            let message = """
                Partial import - '\(playlistName)': \(matchResult.matchedTracks.count)/\(trackPaths.count) \
                tracks. Missing: \(sample)\(more)
                """
            Logger.warning(message)
        }
        
        let uniquePlaylistName = generateUniquePlaylistName(baseName: playlistName, existingNames: usedNames)

        // Populate album artwork on matched tracks before creating the playlist
        // so that the collage artwork and gradient are available immediately
        var mutableTracks = matchResult.matchedTracks
        libraryManager?.databaseManager.populateAlbumArtworkForTracks(&mutableTracks)
        let tracksWithArtwork = mutableTracks

        await MainActor.run {
            _ = createPlaylist(name: uniquePlaylistName, tracks: tracksWithArtwork)
        }
        
        return PlaylistImportResult(
            playlistName: uniquePlaylistName,
            totalTracksInFile: trackPaths.count,
            tracksAdded: matchResult.matchedTracks.count,
            tracksMissing: matchResult.unmatchedPaths,
            error: nil
        )
    }
    
    private func parseM3UContent(_ content: String) -> [String] {
        content.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix(M3UFormat.commentPrefix) }
    }
    
    private func matchTracksToLibrary(
        trackPaths: [String],
        sourceDirectory: URL? = nil
    ) async -> (matchedTracks: [Track], unmatchedPaths: [String]) {
        guard let dbManager = libraryManager?.databaseManager else {
            return ([], trackPaths)
        }
        
        var matchedTracks: [Track] = []
        var unmatchedPaths: [String] = []
        
        for originalPath in trackPaths {
            let pathVariations = generatePathVariations(originalPath, sourceDirectory: sourceDirectory)
            
            var matched = false
            for path in pathVariations {
                if let track = await dbManager.findTrackByPath(path) {
                    matchedTracks.append(track)
                    matched = true
                    break
                }
            }
            
            if !matched {
                unmatchedPaths.append(originalPath)
            }
        }
        
        if !unmatchedPaths.isEmpty {
            // Taken from the normalized path: a Windows or URL-encoded line has no usable
            // last component as written.
            func fileName(_ path: String) -> String {
                (generatePathVariations(path)[0] as NSString).lastPathComponent
            }
            let filenames = unmatchedPaths.map(fileName)
            let filenameMap = await dbManager.findTracksByFilenames(filenames)
            
            var stillUnmatched: [String] = []
            for path in unmatchedPaths {
                let filename = fileName(path).lowercased()
                if let track = filenameMap[filename] {
                    matchedTracks.append(track)
                } else {
                    stillUnmatched.append(path)
                }
            }
            unmatchedPaths = stillUnmatched
        }
        
        return (matchedTracks, unmatchedPaths)
    }
    
    /// Generates possible path variations for M3U import matching
    private func generatePathVariations(_ path: String, sourceDirectory: URL? = nil) -> [String] {
        var normalized = path
        
        for scheme in ["file://", "smb://", "afp://", "nfs://"] where normalized.lowercased().hasPrefix(scheme) {
            normalized = String(normalized.dropFirst(scheme.count))
            break
        }
        
        // Handle Windows-style UNC paths (leading double-slash, e.g. server/share)
        if normalized.hasPrefix("//") {
            normalized = "/Volumes" + String(normalized.dropFirst(1))
        }
        
        normalized = normalized.replacingOccurrences(of: "\\", with: "/")
        
        // URL decode
        normalized = normalized.removingPercentEncoding ?? normalized
        
        var variations = [normalized]
        
        if normalized.hasPrefix("/Volumes/") {
            variations.append(String(normalized.dropFirst(8)))
        } else if normalized.hasPrefix("/") && !normalized.hasPrefix("/Users/") {
            variations.append("/Volumes" + normalized)
        } else if !normalized.hasPrefix("/"), let sourceDirectory {
            var relativePath = normalized
            while relativePath.hasPrefix("./") {
                relativePath = String(relativePath.dropFirst(2))
            }
            let resolved = sourceDirectory.appendingPathComponent(relativePath).standardizedFileURL.path
            variations.insert(resolved, at: 0)
        }
        
        return variations
    }
    
    private func generateUniquePlaylistName(baseName: String, existingNames: Set<String>) -> String {
        guard existingNames.contains(baseName.lowercased()) else {
            return baseName
        }
        
        let baseNameLower = baseName.lowercased()
        let highestNumber = existingNames.reduce(1) { currentMax, name in
            guard name.hasPrefix(baseNameLower + " ") else { return currentMax }
            let suffix = String(name.dropFirst(baseNameLower.count + 1))
            return max(currentMax, Int(suffix) ?? 0)
        }
        
        return "\(baseName) \(highestNumber + 1)"
    }
    
    // MARK: - Export
    
    func exportPlaylists(
        _ playlists: [Playlist],
        to directoryURL: URL,
        smartFormat: SmartPlaylistExportFormat = .rules,
        conflictPolicy: ExportConflictPolicy = .keepBoth
    ) async -> BulkExportResult {
        var results: [PlaylistExportResult] = []
        
        // Playlists whose names collide with each other never share a file; with `.keepBoth`
        // they also steer clear of files already in the folder.
        let fileNames = exportFileNames(
            for: playlists,
            smartFormat: smartFormat,
            avoidingFilesIn: conflictPolicy == .keepBoth ? directoryURL : nil
        )
        
        for (playlist, fileName) in zip(playlists, fileNames) {
            let fileURL = directoryURL.appendingPathComponent(fileName)
            let result: PlaylistExportResult
            if usesRulesFile(playlist, smartFormat: smartFormat), let criteria = playlist.smartCriteria {
                result = exportSmartPlaylistRules(playlist, criteria: criteria, to: fileURL)
            } else {
                result = await exportSinglePlaylist(playlist, to: fileURL)
            }
            results.append(result)
        }
        
        return BulkExportResult(results: results)
    }
    
    /// Smart playlists exported as rules are written as TOML; everything else as M3U.
    private func usesRulesFile(_ playlist: Playlist, smartFormat: SmartPlaylistExportFormat) -> Bool {
        playlist.type == .smart && smartFormat == .rules && playlist.smartCriteria != nil
    }
    
    /// The file name each playlist would be exported under, in the same order. Names that
    /// would collide (same name, or names that only differ in case) get a number, and so do
    /// names already taken in `directory` when one is given.
    func exportFileNames(
        for playlists: [Playlist],
        smartFormat: SmartPlaylistExportFormat,
        avoidingFilesIn directory: URL? = nil
    ) -> [String] {
        var taken = Set<String>()
        
        func isTaken(_ name: String) -> Bool {
            if taken.contains(name.lowercased()) { return true }
            guard let directory else { return false }
            return FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
        }
        
        return playlists.map { playlist in
            let sanitized = FilesystemUtils.sanitizeFilename(playlist.name)
            let base = sanitized.isEmpty ? "Playlist" : sanitized
            let ext = usesRulesFile(playlist, smartFormat: smartFormat) ? SmartPlaylistTOML.fileExtension : "m3u"
            
            var name = "\(base).\(ext)"
            var number = 2
            while isTaken(name) {
                name = "\(base) \(number).\(ext)"
                number += 1
            }
            taken.insert(name.lowercased())
            return name
        }
    }
    
    private func exportSmartPlaylistRules(
        _ playlist: Playlist,
        criteria: SmartPlaylistCriteria,
        to fileURL: URL
    ) -> PlaylistExportResult {
        let content = SmartPlaylistTOML.encode(name: playlist.name, criteria: criteria)
        do {
            try content.write(to: fileURL, atomically: true, encoding: .utf8)
            return PlaylistExportResult(playlistName: playlist.name, error: nil)
        } catch {
            Logger.error("Failed to export '\(playlist.name)': \(error)")
            return PlaylistExportResult(playlistName: playlist.name, error: error)
        }
    }
    
    private func exportSinglePlaylist(_ playlist: Playlist, to fileURL: URL) async -> PlaylistExportResult {
        let tracks = await tracksForExport(playlist)
        
        let m3uContent = generateM3UContent(for: tracks)
        
        do {
            try FilesystemUtils.writeM3UFile(content: m3uContent, to: fileURL)
            return PlaylistExportResult(
                playlistName: playlist.name,
                error: nil
            )
        } catch {
            Logger.error("Failed to export '\(playlist.name)': \(error)")
            return PlaylistExportResult(
                playlistName: playlist.name,
                error: error
            )
        }
    }
    
    // MARK: - Export a Single Playlist

    /// Ask where to save one playlist and write it there: as its rules (TOML) when `format` is
    /// `.rules` and the playlist is a smart one, otherwise as an M3U file of its songs. The save
    /// panel itself asks before replacing an existing file.
    func showExportPlaylistPanel(for playlist: Playlist, as format: SmartPlaylistExportFormat) {
        // Menu actions are plain closures, so hop to the main actor for the panel.
        Task { @MainActor in
            presentExportPlaylistPanel(for: playlist, as: format)
        }
    }

    @MainActor
    private func presentExportPlaylistPanel(for playlist: Playlist, as format: SmartPlaylistExportFormat) {
        let rulesCriteria = usesRulesFile(playlist, smartFormat: format) ? playlist.smartCriteria : nil
        let fileExtension = rulesCriteria == nil ? "m3u" : SmartPlaylistTOML.fileExtension

        let panel = NSSavePanel()
        panel.title = String(localized: "Export Playlist")
        panel.prompt = String(localized: "Export")
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [UTType(filenameExtension: fileExtension)].compactMap { $0 }
        panel.nameFieldStringValue = FilesystemUtils.sanitizeFilename(DefaultPlaylists.displayName(for: playlist))
            + "." + fileExtension

        panel.begin { [weak self] response in
            guard response == .OK, let fileURL = panel.url, let self else { return }

            NotificationManager.shared.startActivity(String(localized: "Exporting playlist..."))
            Task {
                let result: PlaylistExportResult
                if let rulesCriteria {
                    result = self.exportSmartPlaylistRules(playlist, criteria: rulesCriteria, to: fileURL)
                } else {
                    result = await self.exportSinglePlaylist(playlist, to: fileURL)
                }

                await MainActor.run {
                    NotificationManager.shared.stopActivity()
                    if let error = result.error {
                        NotificationManager.shared.addMessage(
                            .error,
                            String(localized: "Failed to export '\(playlist.name)': \(error.localizedDescription)")
                        )
                    } else {
                        NotificationManager.shared.addMessage(
                            .info,
                            String(localized: "Exported '\(playlist.name)' to \(fileURL.lastPathComponent)")
                        )
                    }
                }
            }
        }
    }

    /// The tracks to write for `playlist`. A smart playlist loads its tracks the first time it
    /// is opened, so one that has not been opened yet is loaded here rather than exported empty.
    func tracksForExport(_ playlist: Playlist) async -> [Track] {
        if !playlist.tracks.isEmpty { return playlist.tracks }

        if playlist.type == .smart {
            await loadSmartPlaylistTracks(playlist)
            return await MainActor.run {
                playlists.first { $0.id == playlist.id }?.tracks ?? []
            }
        }

        return await MainActor.run { getPlaylistTracks(playlist) }
    }

    private func generateM3UContent(for tracks: [Track]) -> String {
        var lines = [M3UFormat.header]
        
        for track in tracks {
            let durationSeconds = Int(track.duration)
            let artistTitle = "\(track.artist) - \(track.title)"
            lines.append("\(M3UFormat.infoPrefix)\(durationSeconds),\(artistTitle)")
            lines.append(track.url.path)
        }
        
        return lines.joined(separator: M3UFormat.lineEnding)
    }
}
