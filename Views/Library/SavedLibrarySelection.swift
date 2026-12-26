import Foundation

/// The Library sidebar entry to reselect on the next launch.
struct SavedLibrarySelection: Codable {
    let filterType: String
    let name: String
    let albumId: Int64?

    private static let key = "librarySelectedItem"

    static func save(_ item: LibraryFilterItem, to defaults: UserDefaults = .standard) {
        // "All" only exists during a search, which doesn't outlive the session.
        guard !item.isAllItem else { return }
        let selection = SavedLibrarySelection(filterType: item.filterType.rawValue, name: item.name, albumId: item.albumId)
        guard let data = try? JSONEncoder().encode(selection) else { return }
        defaults.set(data, forKey: key)
    }

    /// The entry in `items` that was saved, if it is still there.
    static func match(in items: [LibraryFilterItem], from defaults: UserDefaults = .standard) -> LibraryFilterItem? {
        guard let data = defaults.data(forKey: key),
              let saved = try? JSONDecoder().decode(SavedLibrarySelection.self, from: data) else { return nil }

        let sameName = items.filter { $0.filterType.rawValue == saved.filterType && $0.name == saved.name }
        // Album ids tell same-titled albums apart. A rebuilt library renumbers them, so fall back to the title.
        return sameName.first { $0.albumId == saved.albumId } ?? sameName.first
    }
}
