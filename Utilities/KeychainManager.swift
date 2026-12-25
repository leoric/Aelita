import AppKit
import Foundation
import Security

enum KeychainManager {
    enum Keys {
        // Named after the bundle ID, so release and dev builds don't fight over one item.
        static let listenBrainzToken = "\(AppInfo.bundleIdentifier).listenbrainz.token"
    }
    
    /// Set by tests to keep values in memory, so that the person's sign-ins are never touched.
    /// Only serialized tests may change it.
    nonisolated(unsafe) static var storeOverride: [String: String]?

    // MARK: - Save
    
    @discardableResult
    static func save(key: String, value: String) -> Bool {
        guard let data = value.data(using: .utf8) else {
            Logger.error("KeychainManager: Failed to encode value for key: \(key)")
            return false
        }
        
        if storeOverride != nil {
            storeOverride?[key] = value
            return true
        }

        // Delete existing item first
        remove(key: key)
        
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        
        let status = SecItemAdd(query as CFDictionary, nil)
        
        if status == errSecSuccess {
            Logger.info("KeychainManager: Saved value for key: \(key)")
            return true
        } else {
            Logger.error("KeychainManager: Failed to save value for key: \(key), status: \(status)")
            // The old item survived the delete above: another build of the app owns it.
            if status == errSecDuplicateItem { askUserToRemove(key: key) }
            return false
        }
    }
    
    // MARK: - Retrieve
    
    static func retrieve(key: String) -> String? {
        if let storeOverride { return storeOverride[key] }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        
        return value
    }
    
    // MARK: - Delete
    
    @discardableResult
    static func delete(key: String) -> Bool {
        if storeOverride != nil {
            storeOverride?[key] = nil
            return true
        }

        let status = remove(key: key)

        if status == errSecSuccess || status == errSecItemNotFound {
            Logger.info("KeychainManager: Deleted key: \(key)")
            return true
        } else {
            Logger.error("KeychainManager: Failed to delete key: \(key), status: \(status)")
            if status == errSecInvalidOwnerEdit { askUserToRemove(key: key) }
            return false
        }
    }

    @discardableResult
    private static func remove(key: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key
        ]

        return SecItemDelete(query as CFDictionary)
    }

    // MARK: - Items owned by another build

    /// The Keychain only lets the signature that created an item replace or delete it, and an
    /// ad-hoc signature changes with every build. Only the user can remove such an item.
    private static func askUserToRemove(key: String) {
        let command = "security delete-generic-password -a \(key)"

        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Remove an old Keychain item")
            alert.informativeText = String(localized: """
                Aelita can't change a Keychain item saved by another build. Run this command in Terminal, \
                then try again:

                \(command)
                """)
            alert.addButton(withTitle: String(localized: "Copy Command"))
            alert.addButton(withTitle: String(localized: "Close"))

            if alert.runModal() == .alertFirstButtonReturn {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }
        }
    }
}

// MARK: - ListenBrainz Token

/// Keeps the ListenBrainz token in an owner-only plaintext file next to the database,
/// or in the Keychain if the user chose that.
enum ListenBrainzTokenStore {
    static let useKeychainKey = "listenBrainzTokenInKeychain"
    private static let filename = "listenbrainz-token"

    /// Set by tests so that the person's token file is never touched.
    /// Only serialized tests may change it.
    nonisolated(unsafe) static var fileOverride: URL?

    static var usesKeychain: Bool {
        UserDefaults.standard.bool(forKey: useKeychainKey)
    }

    private static var fileURL: URL? {
        fileOverride ?? (try? DatabaseManager.appDirectory())?.appendingPathComponent(filename)
    }

    static func load() -> String? {
        usesKeychain ? KeychainManager.retrieve(key: KeychainManager.Keys.listenBrainzToken) : loadFile()
    }

    @discardableResult
    static func save(_ token: String) -> Bool {
        usesKeychain
            ? KeychainManager.save(key: KeychainManager.Keys.listenBrainzToken, value: token)
            : saveFile(token)
    }

    @discardableResult
    static func delete() -> Bool {
        usesKeychain ? KeychainManager.delete(key: KeychainManager.Keys.listenBrainzToken) : deleteFile()
    }

    /// Switches where the token is kept, moving a saved one. On failure nothing changes.
    @discardableResult
    static func setUsesKeychain(_ useKeychain: Bool) -> Bool {
        guard useKeychain != usesKeychain else { return true }
        let key = KeychainManager.Keys.listenBrainzToken

        if let token = load() {
            if useKeychain {
                guard KeychainManager.save(key: key, value: token) else { return false }
                guard deleteFile() else {
                    KeychainManager.delete(key: key)
                    return false
                }
            } else {
                guard saveFile(token) else { return false }
                guard KeychainManager.delete(key: key) else {
                    deleteFile()
                    return false
                }
            }
        }

        UserDefaults.standard.set(useKeychain, forKey: useKeychainKey)
        return true
    }

    /// Earlier builds always used the Keychain. Moves such a token to the file once,
    /// as long as the user has not chosen where to keep it.
    static func migrateFromKeychainIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: useKeychainKey) == nil,
              !(defaults.string(forKey: "listenBrainzUsername") ?? "").isEmpty,
              loadFile() == nil,
              let token = KeychainManager.retrieve(key: KeychainManager.Keys.listenBrainzToken),
              saveFile(token) else { return }

        KeychainManager.delete(key: KeychainManager.Keys.listenBrainzToken)
        defaults.set(false, forKey: useKeychainKey)
    }

    // MARK: File

    private static func loadFile() -> String? {
        guard let url = fileURL,
              let contents = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let token = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// Writes a new 600 file and renames it into place, so the token is never readable by others.
    private static func saveFile(_ token: String) -> Bool {
        guard let url = fileURL else { return false }
        let temporary = url.appendingPathExtension("tmp")
        try? FileManager.default.removeItem(at: temporary)

        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard descriptor >= 0 else {
            Logger.error("ListenBrainzTokenStore: Failed to create the token file, errno: \(errno)")
            return false
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)

        do {
            // The umask may have removed owner bits from the mode given to open().
            guard fchmod(descriptor, mode_t(0o600)) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            try handle.write(contentsOf: Data(token.utf8))
            try handle.close()
            guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            return true
        } catch {
            Logger.error("ListenBrainzTokenStore: Failed to save the token file: \(error)")
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
    }

    @discardableResult
    private static func deleteFile() -> Bool {
        guard let url = fileURL else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch CocoaError.fileNoSuchFile {
            return true
        } catch {
            Logger.error("ListenBrainzTokenStore: Failed to delete the token file: \(error)")
            return false
        }
    }
}
