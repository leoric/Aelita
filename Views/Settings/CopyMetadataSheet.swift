import SwiftUI

/// The options for "Copy metadata from library to files", opened from Settings > Library.
struct CopyMetadataSheet: View {
    let libraryManager: LibraryManager

    @Environment(\.dismiss)
    private var dismiss

    @State private var options: MetadataCopyOptions

    init(libraryManager: LibraryManager, options: MetadataCopyOptions = MetadataCopyOptions()) {
        self.libraryManager = libraryManager
        _options = State(initialValue: options)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Copy metadata from library to files")
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Copy rating", isOn: $options.rating)
                caption("Favorites are copied too. Both replace what the files hold.")
            }
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Copy play stats", isOn: $options.playStats)
                caption("Play count and last played. A higher count or later date in a file is kept.")
            }
            Toggle("Copy album artwork", isOn: $options.artwork)

            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Overwrite existing artwork", isOn: $options.overwriteArtwork)
                    caption("Existing cover files and embedded front covers are replaced and can't be restored.")
                }
                Picker("Where to put artwork", selection: $options.destination) {
                    Text("File in album folder").tag(MetadataCopyOptions.ArtworkDestination.albumFolder)
                    Text("Every track's tag").tag(MetadataCopyOptions.ArtworkDestination.trackTags)
                }
                .pickerStyle(.menu)
                .fixedSize()
            }
            .padding(.leading, 20)
            .disabled(!options.artwork)

            caption("Artwork is saved as JPEG. This changes your music files or folders.")

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Copy") {
                    let chosen = options.effective
                    dismiss()
                    libraryManager.forceWriteStatistics(options: chosen)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(options.isEmpty)
            }
        }
        .toggleStyle(.checkbox)
        .padding(20)
        .frame(width: 420)
    }

    private func caption(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
