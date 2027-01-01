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

    /// New login details for a connected server, checked but not yet saved.
    struct SubsonicEdit {
        let folder: Folder
        let account: SubsonicAccount
        let password: String
        /// Library tracks the server no longer has under the same ID; a sync removes them.
        let missingTracks: Int
        let totalTracks: Int
    }

    /// Logs in with the new details and compares the server's songs with the library's.
    /// An empty `password` keeps the saved one.
    func checkSubsonicEdit(
        of folder: Folder, address: String, username: String, password: String
    ) async throws -> SubsonicEdit {
        guard let url = SubsonicClient.baseURL(from: address) else { throw SubsonicError.invalidAddress }
        guard let current = SubsonicAccount.owning(folder.url),
              let secret = password.isEmpty ? current.password : password else {
            throw SubsonicError.server("Enter the password")
        }
        let client = SubsonicClient(baseURL: url, username: username, password: secret)
        try await client.ping()
        let onServer = Set(try await client.allSongs().map(\.fileName))
        let inLibrary = try await databaseManager.subsonicFileNames(in: folder)

        return SubsonicEdit(
            folder: folder,
            account: current.updating(address: url, username: username),
            password: secret,
            missingTracks: inLibrary.subtracting(onServer).count,
            totalTracks: inLibrary.count
        )
    }

    /// Saves checked details, renames the folder to match and syncs it.
    func applySubsonicEdit(_ edit: SubsonicEdit) async throws {
        guard edit.account.save(password: edit.password) else {
            throw SubsonicError.server("The password couldn't be saved to the keychain")
        }
        try await databaseManager.renameFolder(edit.folder, to: edit.account.displayName)
        await MainActor.run {
            folders = databaseManager.getAllFolders()
            if let folder = folders.first(where: { $0.id == edit.folder.id }) {
                refreshFolder(folder)
            }
        }
    }
}
