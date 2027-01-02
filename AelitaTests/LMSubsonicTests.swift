import CryptoKit
import Foundation
import GRDB
import Testing
@testable import Aelita

// Connecting and editing a server: a login is saved only once it has worked, and an edit
// says how many tracks it would cost before anything changes.

/// Servers told apart by host name, which check the login as a real one does.
private final class FakeServers {
    var password = "secret"
    /// Song IDs by host.
    var songs: [String: [String]] = ["old.invalid": ["1", "2"]]
    let username = "test-\(UUID().uuidString)"
    let library: TestLibrary
    let manager: LibraryManager
    private let defaults = SavedDefaults(["subsonicAccounts"])

    init() throws {
        ArtistParser.setLibraryArtists([:])
        KeychainManager.storeOverride = [:]
        library = try TestLibrary()
        manager = library.libraryManager()
        StubNetwork.install { [unowned self] sent in answer(sent) }
    }

    func tearDown() {
        SubsonicAccount.all.filter { $0.username == username }.forEach { $0.remove() }
        StubNetwork.remove()
        KeychainManager.storeOverride = nil
        defaults.restore()
    }

    var accounts: [SubsonicAccount] { SubsonicAccount.all.filter { $0.username == username } }

    var serverFolders: [Folder] {
        library.manager.getAllFolders().filter { RemoteTrackCache.contains($0.url) }
    }

    func titles() throws -> [String] {
        try library.queue.read { db in
            try String.fetchAll(db, sql: "SELECT title FROM tracks WHERE source_type = 'subsonic' ORDER BY title")
        }
    }

    /// Connecting and saving an edit start a sync without waiting for it.
    @MainActor
    func synced(_ expected: [String]) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if (try? titles()) == expected, !library.manager.isScanning { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    private func answer(_ sent: StubNetwork.Sent) -> StubNetwork.Reply {
        let token = Insecure.MD5.hash(data: Data((password + (sent.query["s"] ?? "")).utf8))
            .map { String(format: "%02x", $0) }.joined()
        guard sent.query["t"] == token else {
            let error: [String: Any] = ["code": 40, "message": "Wrong username or password"]
            return .json(["subsonic-response": ["status": "failed", "error": error]])
        }
        let ids = songs[sent.url.host ?? ""] ?? []
        let offset = Int(sent.query["songOffset"] ?? "") ?? 0
        let page: [[String: Any]] = ids.dropFirst(offset).map {
            ["id": $0, "title": "Song \($0)", "artist": "Artist", "album": "Album", "suffix": "flac"]
        }
        return .json(["subsonic-response": ["status": "ok", "searchResult3": ["song": page]]])
    }
}

extension SharedState {
    @Suite("Subsonic servers")
    @MainActor
    struct LMSubsonicTests {
        private func withServers(_ body: @MainActor (FakeServers) async throws -> Void) async throws {
            let servers = try FakeServers()
            defer { servers.tearDown() }
            try await body(servers)
        }

        /// Connected to the old server, with its two songs in the library.
        private func connect(_ servers: FakeServers) async throws -> Folder {
            try await servers.manager.connectSubsonic(
                address: "http://old.invalid", username: servers.username, password: "secret"
            )
            let synced = await servers.synced(["Song 1", "Song 2"])
            try #require(synced)
            return try #require(servers.serverFolders.first)
        }

        @Test("connecting saves the login, adds the server's folder and syncs it")
        func connects() async throws {
            try await withServers { servers in
                let folder = try await connect(servers)

                let account = try #require(servers.accounts.first)
                #expect(account.password == "secret")
                #expect(folder.url.lastPathComponent == account.key)
                #expect(folder.name == account.displayName)
            }
        }

        @Test("a failed login saves nothing")
        func failedLogin() async throws {
            try await withServers { servers in
                await #expect(throws: (any Error).self) {
                    try await servers.manager.connectSubsonic(
                        address: "http://old.invalid", username: servers.username, password: "wrong"
                    )
                }

                #expect(servers.accounts.isEmpty)
                #expect(servers.serverFolders.isEmpty)
                #expect(KeychainManager.storeOverride?.isEmpty == true)
            }
        }

        @Test("connecting again replaces the password without adding a second folder")
        func reconnects() async throws {
            try await withServers { servers in
                _ = try await connect(servers)
                servers.password = "changed"
                servers.songs["old.invalid"] = ["1", "2", "3"]

                try await servers.manager.connectSubsonic(
                    address: "http://old.invalid", username: servers.username, password: "changed"
                )
                let synced = await servers.synced(["Song 1", "Song 2", "Song 3"])

                #expect(synced)
                #expect(servers.accounts.map(\.password) == ["changed"])
                #expect(servers.serverFolders.count == 1)
            }
        }

        @Test("checking an edit counts the tracks it would cost and changes nothing")
        func checkEdit() async throws {
            try await withServers { servers in
                let folder = try await connect(servers)
                servers.songs["new.invalid"] = ["2", "9"]

                let edit = try await servers.manager.checkSubsonicEdit(
                    of: folder, address: "http://new.invalid", username: servers.username, password: ""
                )

                #expect(edit.missingTracks == 1)
                #expect(edit.totalTracks == 2)
                #expect(edit.password == "secret", "an empty password keeps the saved one")
                #expect(servers.accounts.map(\.address.host) == ["old.invalid"])
                #expect(try servers.titles() == ["Song 1", "Song 2"])
            }
        }

        @Test("an edit with a wrong password is refused")
        func wrongPasswordEdit() async throws {
            try await withServers { servers in
                let folder = try await connect(servers)

                await #expect(throws: (any Error).self) {
                    try await servers.manager.checkSubsonicEdit(
                        of: folder, address: "http://old.invalid", username: servers.username, password: "wrong"
                    )
                }

                #expect(servers.accounts.map(\.password) == ["secret"])
            }
        }

        @Test("saving an edit keeps the account key, renames the folder and syncs the new server")
        func applyEdit() async throws {
            try await withServers { servers in
                let folder = try await connect(servers)
                let key = try #require(servers.accounts.first).key
                servers.songs["new.invalid"] = ["2", "9"]
                let edit = try await servers.manager.checkSubsonicEdit(
                    of: folder, address: "http://new.invalid", username: servers.username, password: ""
                )

                try await servers.manager.applySubsonicEdit(edit)
                let synced = await servers.synced(["Song 2", "Song 9"])

                #expect(synced)
                #expect(servers.accounts.map(\.key) == [key])
                #expect(servers.accounts.map(\.address.host) == ["new.invalid"])
                #expect(servers.serverFolders.map(\.id) == [folder.id])
                #expect(servers.serverFolders.map(\.name) == [edit.account.displayName])
            }
        }
    }
}
