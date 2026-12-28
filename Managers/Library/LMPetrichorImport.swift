//
// LibraryManager class extension
//
// The dialogs that lead through a Petrichor import; `PetrichorImport` does the file work.
//

import AppKit

extension LibraryManager {
    private static let petrichorBundleIDs = ["org.Petrichor", "org.Petrichor.debug"]

    @MainActor
    func importFromPetrichor() {
        // The menu item is always enabled, so turn down a second or ill-timed run here.
        guard !isImportingLibrary else { return }
        guard !isScanning, !isConsolidating, !isWritingStatistics, !isGeneratingReplayGain,
              !NotificationManager.shared.isActivityInProgress else {
            showImportAlert(
                String(localized: "Library Is Busy"),
                String(localized: "Try the import again when the current operation has finished.")
            )
            return
        }

        guard !Self.petrichorBundleIDs.contains(where: {
            !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
        }) else {
            showImportAlert(
                String(localized: "Quit Petrichor First"),
                String(localized: "Petrichor must be closed so that its library can be copied safely.")
            )
            return
        }

        guard let folder = choosePetrichorFolder() else { return }
        guard let source = PetrichorImport.databaseURL(in: folder) else {
            showImportError(PetrichorImport.Failure.noLibrary)
            return
        }
        guard confirmReplacingLibrary() else { return }

        isImportingLibrary = true
        NotificationManager.shared.startActivity(String(localized: "Importing Petrichor library..."))
        Task { @MainActor in
            defer { isImportingLibrary = false }
            do {
                let appDirectory = try DatabaseManager.appDirectory()
                let staged = try await Task.detached {
                    try PetrichorImport.stage(from: source, into: appDirectory)
                }.value
                // Stopped before the dialogs: quitting during an activity asks for confirmation.
                NotificationManager.shared.stopActivity()

                let paths = try PetrichorImport.folderPaths(in: staged)
                let bookmarks = requestAccess(to: paths)
                try PetrichorImport.finish(staged: staged, bookmarks: bookmarks, appDirectory: appDirectory)

                offerToQuit(foldersWithoutAccess: paths.count - bookmarks.count)
            } catch {
                NotificationManager.shared.stopActivity()
                Logger.error("Failed to import the Petrichor library: \(error)")
                if let appDirectory = try? DatabaseManager.appDirectory() {
                    PetrichorImport.discardPending(in: appDirectory)
                }
                showImportError(error)
            }
        }
    }

    @MainActor
    private func choosePetrichorFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.showsHiddenFiles = true
        panel.directoryURL = Self.defaultPetrichorFolder
        panel.prompt = String(localized: "Import")
        panel.message = String(localized: "Select the folder that contains petrichor.db")
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Inside the sandbox the home directory is Aelita's container, so ask the system for the real one.
    private static var defaultPetrichorFolder: URL? {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true)
            .appendingPathComponent("Library/Containers/org.Petrichor/Data/Library/Application Support/org.Petrichor")
    }

    /// Gets a bookmark of Aelita's own for each folder. Folders already in this library are
    /// reused; choosing a parent folder covers everything inside it.
    @MainActor
    private func requestAccess(to paths: [String]) -> [String: Data] {
        var bookmarks: [String: Data] = [:]
        for folder in folders {
            if paths.contains(folder.url.path), let data = folder.bookmarkData {
                bookmarks[folder.url.path] = data
            }
        }

        for path in paths where bookmarks[path] == nil {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true)
            panel.prompt = String(localized: "Allow Access")
            panel.message = String(
                localized: "Allow access to \(path), or to a folder that contains it. Cancel skips this folder."
            )
            guard panel.runModal() == .OK, let chosen = panel.url?.standardizedFileURL.path else { continue }

            let prefix = chosen.hasSuffix("/") ? chosen : chosen + "/"
            for covered in paths where covered == chosen || covered.hasPrefix(prefix) {
                do {
                    bookmarks[covered] = try URL(fileURLWithPath: covered, isDirectory: true).bookmarkData(
                        options: [.withSecurityScope],
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    )
                } catch {
                    Logger.warning("Failed to create a bookmark for \(covered): \(error)")
                }
            }
        }
        return bookmarks
    }

    @MainActor
    private func confirmReplacingLibrary() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Replace Your Aelita Library?")
        alert.informativeText = String(localized: """
            The Petrichor library will replace everything in your Aelita library, including playlists, \
            ratings and play history. A copy of the current library is kept as \
            \(PetrichorImport.backupFilename). Petrichor's library is not changed.
            """)
        alert.addButton(withTitle: String(localized: "Replace"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    @MainActor
    private func offerToQuit(foldersWithoutAccess: Int) {
        var message = String(localized: """
            Quit and reopen Aelita to finish the import. Changes made before then will not be in the imported library.
            """)
        if foldersWithoutAccess > 0 {
            message += "\n\n" + String(localized: """
                Folders without access: \(foldersWithoutAccess). To restore access, add them again with \
                File > Library > Add Folder(s) to Library.
                """)
        }

        let alert = NSAlert()
        alert.messageText = String(localized: "Import Ready")
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "Quit Now"))
        alert.addButton(withTitle: String(localized: "Later"))
        if alert.runModal() == .alertFirstButtonReturn {
            NSApp.terminate(nil)
        }
    }

    @MainActor
    private func showImportError(_ error: Error) {
        showImportAlert(String(localized: "Import Failed"), error.localizedDescription)
    }

    @MainActor
    private func showImportAlert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
