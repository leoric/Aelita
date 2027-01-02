import CryptoKit
import Foundation
import GRDB
import Testing
@testable import Aelita

// A sync removes whatever the server no longer lists, so a bad or partial answer must not
// be mistaken for an empty library.

/// A server answering from `songs`, with its account saved the way connecting saves it.
private final class TestServer {
    var songs: [[String: Any]] = []
    var pageSize = 500
    var failsFromOffset: Int?
    var ignoresOffset = false
    let account: SubsonicAccount
    private let defaults = SavedDefaults(["subsonicAccounts"])

    init() throws {
        KeychainManager.storeOverride = [:]
        let address = try #require(URL(string: "http://stub.invalid:4533"))
        account = SubsonicAccount(address: address, username: "test-\(UUID().uuidString)")
        #expect(account.save(password: "secret"))
        StubNetwork.install { [unowned self] sent in answer(sent) }
    }

    func tearDown() {
        account.remove()
        StubNetwork.remove()
        KeychainManager.storeOverride = nil
        defaults.restore()
    }

    static func song(_ id: String, _ title: String) -> [String: Any] {
        ["id": id, "title": title, "artist": "Artist", "album": "Album", "duration": 100, "suffix": "flac"]
    }

    private func answer(_ sent: StubNetwork.Sent) -> StubNetwork.Reply {
        let offset = Int(sent.query["songOffset"] ?? "") ?? 0
        if let failsFromOffset, offset >= failsFromOffset { return StubNetwork.Reply(status: 500) }
        let page = Array(songs.dropFirst(ignoresOffset ? 0 : offset).prefix(pageSize))
        return .json(["subsonic-response": ["status": "ok", "searchResult3": ["song": page]]])
    }
}

private extension TestLibrary {
    func serverRows(_ column: String, in folder: Folder) throws -> [String] {
        try queue.read { db in
            try String.fetchAll(
                db, sql: "SELECT CAST(\(column) AS TEXT) FROM tracks WHERE folder_id = ? ORDER BY path",
                arguments: [folder.id]
            )
        }
    }
}

extension SharedState {
    @Suite("Subsonic")
    struct SubsonicTests {
        init() { ArtistParser.setLibraryArtists([:]) }

        private func withServer(_ body: (TestServer) async throws -> Void) async throws {
            let server = try TestServer()
            defer { server.tearDown() }
            try await body(server)
        }

        /// A library already holding the server's two songs.
        private func synced(_ server: TestServer) async throws -> (TestLibrary, Folder) {
            server.songs = [TestServer.song("1", "One"), TestServer.song("2", "Two")]
            let library = try TestLibrary()
            let folder = try await library.manager.addSubsonicFolder(server.account)
            try await library.manager.syncSubsonicFolder(folder, account: server.account, hardRefresh: false)
            return (library, folder)
        }

        // MARK: Client

        @Test("requests carry a salted token and encode a plus sign")
        func authentication() throws {
            let client = SubsonicClient(
                baseURL: try #require(URL(string: "http://nas.local/music")), username: "a+b", password: "secret"
            )

            let url = try client.url("ping.view")

            let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            let token = Insecure.MD5.hash(data: Data(("secret" + (query["s"] ?? "")).utf8))
                .map { String(format: "%02x", $0) }.joined()
            #expect(components.path == "/music/rest/ping.view")
            #expect(query["t"] == token)
            #expect(components.percentEncodedQuery?.contains("u=a%2Bb") == true)
            #expect(!url.absoluteString.contains("secret"))
        }

        @Test("only an HTTPS server is held to HTTPS on redirect")
        func redirects() throws {
            let secure = try #require(URL(string: "https://nas.local"))
            let plain = try #require(URL(string: "http://nas.local"))

            #expect(!SubsonicClient.allowsRedirect(from: secure, to: plain))
            #expect(SubsonicClient.allowsRedirect(from: secure, to: secure))
            #expect(SubsonicClient.allowsRedirect(from: plain, to: plain))
        }

        @Test("every page of songs is read")
        func pages() async throws {
            try await withServer { server in
                server.pageSize = 2
                server.songs = (1...5).map { TestServer.song("\($0)", "Song \($0)") }
                let client = try #require(server.account.client)

                let songs = try await client.allSongs()

                #expect(songs.map(\.id) == ["1", "2", "3", "4", "5"])
                #expect(StubNetwork.sent.map { $0.query["songOffset"] } == ["0", "2", "4", "5"])
            }
        }

        @Test("a server that ignores the offset does not loop forever")
        func repeatedPage() async throws {
            try await withServer { server in
                server.songs = [TestServer.song("1", "One")]
                server.ignoresOffset = true
                let client = try #require(server.account.client)

                let songs = try await client.allSongs()

                #expect(songs.count == 1)
            }
        }

        @Test("an error body where audio was expected leaves no file")
        func badDownload() async throws {
            try await withServer { server in
                StubNetwork.install { _ in
                    StubNetwork.Reply(body: Data("{}".utf8), headers: ["Content-Type": "application/json"])
                }
                let client = try #require(server.account.client)
                let destination = server.account.directory.appendingPathComponent("1.flac")

                await #expect(throws: (any Error).self) { try await client.download(songId: "1", to: destination) }

                #expect(!FileManager.default.fileExists(atPath: destination.path))
            }
        }

        // MARK: Sync

        @Test("the server's songs become library tracks")
        func firstSync() async throws {
            try await withServer { server in
                let (library, folder) = try await synced(server)

                #expect(try library.serverRows("title", in: folder) == ["One", "Two"])
                #expect(try library.serverRows("source_ref", in: folder) == ["1", "2"])
                #expect(try library.serverRows("source_type", in: folder) == ["subsonic", "subsonic"])
            }
        }

        @Test("a changed song keeps its track and statistics, and a removed one goes")
        func changes() async throws {
            try await withServer { server in
                let (library, folder) = try await synced(server)
                let firstId = try library.serverRows("id", in: folder).first
                try library.libExec("UPDATE tracks SET play_count = 7 WHERE title = 'One'")
                server.songs = [TestServer.song("1", "Renamed")]

                try await library.manager.syncSubsonicFolder(folder, account: server.account, hardRefresh: false)

                #expect(try library.serverRows("title", in: folder) == ["Renamed"])
                #expect(try library.serverRows("id", in: folder).first == firstId)
                #expect(try library.serverRows("play_count", in: folder) == ["7"])
            }
        }

        @Test("an empty answer removes nothing")
        func emptyAnswer() async throws {
            try await withServer { server in
                let (library, folder) = try await synced(server)
                server.songs = []

                try await library.manager.syncSubsonicFolder(folder, account: server.account, hardRefresh: false)

                #expect(try library.serverRows("title", in: folder) == ["One", "Two"])
            }
        }

        @Test("a failed later page removes nothing")
        func failedPage() async throws {
            try await withServer { server in
                let (library, folder) = try await synced(server)
                server.pageSize = 1
                server.failsFromOffset = 1

                await #expect(throws: (any Error).self) {
                    try await library.manager.syncSubsonicFolder(folder, account: server.account, hardRefresh: false)
                }

                #expect(try library.serverRows("title", in: folder) == ["One", "Two"])
            }
        }
    }
}
