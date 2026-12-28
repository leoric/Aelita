import AudioToolbox
import Foundation
import Testing
@testable import Aelita

// Generating ReplayGain rewrites the person's files, so these run it over real, decodable ones.

extension SharedState {
    @Suite("Library ReplayGain")
    struct LibraryReplayGainTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        private func scan(_ names: [String], into files: TaggedFiles, amplitude: Float = 0.1) async throws -> [URL] {
            let urls = names.map { files.directory.appendingPathComponent($0) }
            for url in urls {
                let format = url.pathExtension == "flac" ? kAudioFormatFLAC : kAudioFormatAppleLossless
                try writeTone(to: url, format: format, amplitude: amplitude)
            }
            try await files.library.manager.processBatch(urls.map { (url: $0, folderId: files.library.folderId) })
            return urls
        }

        @MainActor
        private func run(_ files: TaggedFiles, overwrite: Bool = false) async -> ReplayGainRunResult? {
            await files.manager.generateReplayGain(
                options: ReplayGainOptions(overwrite: overwrite),
                mayRewrite: { _ in true },
                didRewrite: { _ in }
            )
        }

        @Test("tags are written once, and again only when overwriting")
        @MainActor
        func writesThenSkips() async throws {
            let files = try TaggedFiles()
            let urls = try await scan(["a.m4a", "b.flac"], into: files)

            let first = await run(files)
            #expect(first == ReplayGainRunResult(written: 2))
            for url in urls {
                #expect(try TagWriter.loadReplayGain(from: url) == .track)
            }
            #expect(files.manager.lastReplayGainOutcome?.hadErrors == false)
            #expect(!files.manager.isGeneratingReplayGain)

            let second = await run(files)
            #expect(second == ReplayGainRunResult(skipped: 2))

            let third = await run(files, overwrite: true)
            #expect(third == ReplayGainRunResult(written: 2))
        }

        @Test("silence is a failure and a vanished file is skipped")
        @MainActor
        func problems() async throws {
            let files = try TaggedFiles()
            _ = try await scan(["silent.m4a"], into: files, amplitude: 0)
            let gone = try await scan(["gone.flac"], into: files)
            try FileManager.default.removeItem(at: gone[0])

            let result = await run(files)

            #expect(result == ReplayGainRunResult(missing: 1, failed: 1))
            #expect(files.manager.lastReplayGainOutcome?.hadErrors == true)
        }

        @Test("a file the player is using is written while playback is suspended")
        @MainActor
        func inUse() async throws {
            let files = try TaggedFiles()
            let urls = try await scan(["a.m4a"], into: files)
            var events: [String] = []

            let result = await files.manager.generateReplayGain(
                options: ReplayGainOptions(),
                mayRewrite: { _ in false },
                didRewrite: { _ in events.append("written") },
                suspendPlayback: {
                    events.append("suspended")
                    return { events.append("resumed") }
                }
            )

            #expect(result == ReplayGainRunResult(written: 1))
            #expect(events == ["suspended", "written", "resumed"])
            #expect(try TagWriter.loadReplayGain(from: urls[0]) == .track)
        }

        @Test("a cancelled run writes nothing more")
        @MainActor
        func cancelled() async throws {
            let files = try TaggedFiles()
            let urls = try await scan(["a.m4a"], into: files)
            let before = try Data(contentsOf: urls[0])

            files.manager.startGeneratingReplayGain(options: ReplayGainOptions())
            let task = try #require(files.manager.replayGainTask)
            files.manager.cancelReplayGain()
            await task.value

            #expect(try Data(contentsOf: urls[0]) == before)
            #expect(files.manager.replayGainTask == nil)
            #expect(!files.manager.isGeneratingReplayGain)
            #expect(files.manager.lastReplayGainOutcome == nil)
        }

        @Test("tracks are grouped by album")
        func grouping() {
            let jobs = LibraryManager.replayGainJobs([
                (path: "/a/1.flac", albumId: 1), (path: "/a/2.wav", albumId: 1),
                (path: "/b.mp3", albumId: nil), (path: "/c.mp3", albumId: nil)
            ])

            #expect(jobs.map(\.urls.count) == [1, 1, 1])
            #expect(jobs.map(\.isAlbum) == [true, false, false])
            #expect(jobs.map(\.unsupported) == [1, 0, 0])
        }

        @Test("an album's tracks share one album gain")
        func albumGain() async throws {
            let files = try TaggedFiles()
            let loud = files.directory.appendingPathComponent("loud.m4a")
            let quiet = files.directory.appendingPathComponent("quiet.flac")
            try writeTone(to: loud, format: kAudioFormatAppleLossless, amplitude: 0.5)
            try writeTone(to: quiet, format: kAudioFormatFLAC, amplitude: 0.1)

            let outcomes = await LibraryManager.measureReplayGain(
                of: ReplayGainJob(urls: [loud, quiet], isAlbum: true), options: ReplayGainOptions()
            )
            let tags = outcomes.compactMap { outcome -> ReplayGainTags? in
                if case .measured(let tags) = outcome.1 { return tags }
                return nil
            }

            #expect(tags.count == 2)
            #expect(tags.first?.albumGain != nil)
            #expect(tags.first?.albumGain == tags.last?.albumGain)
            #expect(tags.first?.trackGain != tags.last?.trackGain)
        }

        @Test("nothing starts while another library job is running")
        @MainActor
        func busy() async throws {
            let files = try TaggedFiles()
            files.manager.isConsolidating = true

            let result = await run(files)

            #expect(result == nil)
        }
    }
}
