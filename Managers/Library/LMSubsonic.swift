//
// LibraryManager class extension
//
// Connecting a Subsonic server (Navidrome) as a music source.
//

import Foundation

extension LibraryManager {
    /// Checks the login, adds the server as a library folder and syncs it. Connecting again
    /// with the same address and user replaces the password and syncs.
    func connectSubsonic(address: String, username: String, password: String) async throws {
        guard let url = SubsonicClient.baseURL(from: address) else { throw SubsonicError.invalidAddress }
        try await SubsonicClient(baseURL: url, username: username, password: password).ping()

        let account = SubsonicAccount(address: url, username: username)
        guard account.save(password: password) else {
            throw SubsonicError.server("The password couldn't be saved to the keychain")
        }
        let folder = try await databaseManager.addSubsonicFolder(account)
        await MainActor.run {
            folders = databaseManager.getAllFolders()
            refreshFolder(folder)
        }
    }
}
