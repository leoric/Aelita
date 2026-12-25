import Foundation
import GRDB
import Testing
@testable import Aelita

// The station directory is untrusted input: what it lists must not be able to point the app
// at this machine or the local network.

private func entry(_ name: String, _ url: String, favicon: String = "") -> [String: Any] {
    ["name": name, "url_resolved": url, "stationuuid": UUID().uuidString, "favicon": favicon,
     "tags": "jazz, news", "bitrate": 128]
}

extension SharedState {
    @Suite("Station directory")
    @MainActor
    struct StationDirectoryTests {
        private func withDirectory(
            _ answer: @escaping (StubNetwork.Sent) -> StubNetwork.Reply,
            _ body: @MainActor (TestLibrary, InternetRadioManager) async throws -> Void
        ) async throws {
            let library = try TestLibrary()
            let radio = InternetRadioManager.shared
            await radio.cancelDownloadsAndWait()
            await radio.cancelStationLoads()
            radio.clearLoadedStations()
            radio.databaseManagerOverride = library.manager
            StubNetwork.install(answer)
            do {
                try await body(library, radio)
            } catch {
                Issue.record(error)
            }
            await radio.cancelDownloadsAndWait()
            await radio.cancelStationLoads()
            radio.clearLoadedStations()
            radio.databaseManagerOverride = nil
            StubNetwork.remove()
        }

        private func names(_ library: TestLibrary) throws -> [String] {
            try library.queue.read { db in
                try String.fetchAll(db, sql: "SELECT name FROM internet_radio ORDER BY name")
            }
        }

        @Test("only public streams are kept, without duplicates, and each gets artwork")
        func download() async throws {
            let payload = [
                entry("Good", "https://stream.example.org/a", favicon: "https://img.example.org/a.png"),
                entry("Also good", "https://stream.example.org/b"),
                entry("Repeat", "https://stream.example.org/a"),
                entry("Loopback", "http://127.0.0.1/s"),
                entry("Localhost", "http://localhost/s"),
                entry("Router", "http://192.168.1.1/s"),
                entry("Private", "http://10.0.0.5/s"),
                entry("IPv6 loopback", "http://[::1]/s"),
                entry("", "https://stream.example.org/noname")
            ]
            try await withDirectory({ request in
                request.url.host == "img.example.org" ? .init(status: 404) : .list(payload)
            }) { library, radio in
                _ = await radio.downloadTopStations()

                let kept = try names(library)
                #expect(kept == ["Also good", "Good"])
                let dressed = await waitUntil(timeout: 10) {
                    (try? library.libInt("SELECT COUNT(*) FROM internet_radio WHERE artwork_data IS NOT NULL")) == 2
                }
                #expect(dressed)
            }
        }

        @Test("an unreadable or failing directory adds nothing")
        func badDirectory() async throws {
            for reply in [StubNetwork.Reply(status: 503), .init(body: Data("<html>".utf8))] {
                try await withDirectory({ _ in reply }) { library, radio in
                    _ = await radio.downloadTopStations()

                    let kept = try names(library)
                    #expect(kept.isEmpty)
                }
            }
        }

        @Test("stations can be saved, loaded, edited and deleted")
        func editing() async throws {
            try await withDirectory({ _ in .init(status: 404) }) { library, radio in
                let saved = try #require(
                    await radio.save(RadioStation(name: "Mine", streamURL: "https://stream.example.org/m"))
                )
                let kept = try names(library)
                #expect(kept == ["Mine"])

                radio.clearLoadedStations()
                radio.loadStations()
                let loaded = await waitUntil { radio.stations.map(\.name) == ["Mine"] }
                #expect(loaded)

                radio.creditPlay(saved)
                let counted = await waitUntil {
                    (try? library.libInt("SELECT play_count FROM internet_radio")) == 1
                }
                #expect(counted)

                await radio.delete([saved])
                let remaining = try names(library)
                #expect(remaining.isEmpty)
                // The list is read again in the background.
                let emptied = await waitUntil { radio.stations.isEmpty }
                #expect(emptied)
            }
        }
    }
}
