import Foundation
import Testing
@testable import Aelita

// What is sent to ListenBrainz, and when nothing may be sent at all.
// The token is kept in memory or a temporary file, so the person's sign-in is never touched.

private func song(duration: Double = 200) -> Track {
    var track = Track(url: URL(fileURLWithPath: "/music/song.mp3"))
    track.title = "Song & Dance"
    track.artist = "Artist"
    track.album = "Album"
    track.duration = duration
    return track
}

private final class Accounts {
    private let saved = SavedDefaults([
        "listenBrainzEnabled", "listenBrainzUsername", ListenBrainzTokenStore.useKeychainKey
    ])
    let tokenFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    init(listenBrainz: Bool = false) {
        KeychainManager.storeOverride = [:]
        ListenBrainzTokenStore.fileOverride = tokenFile
        UserDefaults.standard.removeObject(forKey: ListenBrainzTokenStore.useKeychainKey)
        UserDefaults.standard.removeObject(forKey: "listenBrainzUsername")
        if listenBrainz { ListenBrainzTokenStore.save("token") }
        UserDefaults.standard.set(listenBrainz, forKey: "listenBrainzEnabled")
        StubNetwork.install { _ in .json(["status": "ok"]) }
    }

    func tearDown() {
        StubNetwork.remove()
        KeychainManager.storeOverride = nil
        ListenBrainzTokenStore.fileOverride = nil
        try? FileManager.default.removeItem(at: tokenFile)
        saved.restore()
    }
}

extension SharedState {
    @Suite("Scrobbling")
    struct ScrobblingTests {
        @Test("with no account connected, nothing is sent")
        func signedOut() async throws {
            let accounts = Accounts()
            defer { accounts.tearDown() }
            let manager = ScrobbleManager()

            manager.trackStarted(song())
            manager.trackListened(song(), startedAt: Date())
            try await Task.sleep(for: .milliseconds(200))

            #expect(StubNetwork.sent.isEmpty)
        }

        @Test("ListenBrainz gets the playing notice and the finished listen, with the token")
        func listenBrainz() async throws {
            let accounts = Accounts(listenBrainz: true)
            defer { accounts.tearDown() }
            let manager = ScrobbleManager()

            manager.trackStarted(song())
            manager.trackListened(song(), startedAt: Date(timeIntervalSince1970: 1_700_000_000))
            let sent = await waitUntil { StubNetwork.sent.count == 2 }

            #expect(sent)
            #expect(StubNetwork.sent.allSatisfy { $0.method == "POST" })
            #expect(StubNetwork.sent.allSatisfy { $0.headers["Authorization"] == "Token token" })
            let types = try StubNetwork.sent.map {
                try #require(JSONSerialization.jsonObject(with: $0.body) as? [String: Any])["listen_type"] as? String
            }
            #expect(Set(types) == ["playing_now", "single"])
        }

        @Test("a token is accepted only if the server says it is valid")
        func tokenCheck() async throws {
            let accounts = Accounts()
            defer { accounts.tearDown() }

            StubNetwork.install { _ in .json(["valid": true, "user_name": "me"]) }
            #expect(try await ListenBrainzClient().userName(forToken: "t") == "me")

            StubNetwork.install { _ in .json(["valid": false]) }
            #expect(try await ListenBrainzClient().userName(forToken: "t") == nil)

            StubNetwork.install { _ in .init(body: Data("<html>".utf8)) }
            await #expect(throws: (any Error).self) {
                _ = try await ListenBrainzClient().userName(forToken: "t")
            }
        }

        @Test("by default the token is kept in a file only its owner can read")
        func tokenFile() throws {
            let accounts = Accounts(listenBrainz: true)
            defer { accounts.tearDown() }

            let attributes = try FileManager.default.attributesOfItem(atPath: accounts.tokenFile.path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            #expect(try String(contentsOf: accounts.tokenFile, encoding: .utf8) == "token")
            #expect(KeychainManager.retrieve(key: KeychainManager.Keys.listenBrainzToken) == nil)
        }

        @Test("changing where the token is kept moves it")
        func moveToken() {
            let accounts = Accounts(listenBrainz: true)
            defer { accounts.tearDown() }

            #expect(ListenBrainzTokenStore.setUsesKeychain(true))
            #expect(!FileManager.default.fileExists(atPath: accounts.tokenFile.path))
            #expect(ListenBrainzTokenStore.load() == "token")

            #expect(ListenBrainzTokenStore.setUsesKeychain(false))
            #expect(KeychainManager.retrieve(key: KeychainManager.Keys.listenBrainzToken) == nil)
            #expect(ListenBrainzTokenStore.load() == "token")
        }

        @Test("a token saved by an earlier build moves from the Keychain to the file")
        func migration() {
            let accounts = Accounts()
            defer { accounts.tearDown() }
            UserDefaults.standard.set("me", forKey: "listenBrainzUsername")
            KeychainManager.save(key: KeychainManager.Keys.listenBrainzToken, value: "old")

            ListenBrainzTokenStore.migrateFromKeychainIfNeeded()

            #expect(ListenBrainzTokenStore.load() == "old")
            #expect(KeychainManager.retrieve(key: KeychainManager.Keys.listenBrainzToken) == nil)
        }
    }
}
