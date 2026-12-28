import SwiftUI

/// The options for "Generate and write ReplayGain tags", opened from Settings > Library.
struct GenerateReplayGainSheet: View {
    let libraryManager: LibraryManager

    @Environment(\.dismiss)
    private var dismiss

    /// Off every time the sheet opens, as it replaces values in the person's files.
    @State private var overwrite = false
    @State private var truePeak = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Generate ReplayGain")
                .font(.headline)

            option(
                "Overwrite existing tags",
                isOn: $overwrite,
                detail: "When off, only missing tags are added, and tracks that have them all are not scanned."
            )
            option(
                "True peak scan",
                isOn: $truePeak,
                detail: "Upsamples audio before looking for peaks, for more accurate results."
            )

            Text("Loudness is measured with ITU-R BS.1770. This changes your music files.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Generate") {
                    let options = ReplayGainOptions(overwrite: overwrite, truePeak: truePeak)
                    dismiss()
                    libraryManager.startGeneratingReplayGain(options: options)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func option(_ title: LocalizedStringKey, isOn: Binding<Bool>, detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(title, isOn: isOn)
                .toggleStyle(.checkbox)
            Text(detail)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
