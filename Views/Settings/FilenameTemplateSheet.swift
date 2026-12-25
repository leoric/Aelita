import SwiftUI

/// Edits the template that "Consolidate library" uses to decide where each file belongs.
struct FilenameTemplateSheet: View {
    @Environment(\.dismiss)
    private var dismiss

    @State private var text: String = LibraryManager.filenameTemplateSource

    private struct Example: Identifiable {
        let id = UUID()
        let fileName: String
        let tags: FilenameTagValues
    }

    private static let examples: [Example] = [
        Example(fileName: "01 Track.flac", tags: FilenameTagValues(
            title: "Subterranean Homesick Alien", artist: "Radiohead", album: "OK Computer",
            albumArtist: "Radiohead", year: "1997", trackNumber: 3
        )),
        Example(fileName: "05 Track.mp3", tags: FilenameTagValues(
            title: "Blackbird", artist: "The Beatles", album: "The Beatles", albumArtist: "The Beatles",
            year: "1968", trackNumber: 11, discNumber: 1
        )),
        Example(fileName: "07 Track.m4a", tags: FilenameTagValues(
            title: "Some Song", artist: "Some Artist", album: "Now That's What I Call Music",
            albumArtist: "Various Artists", year: "2018", trackNumber: 7, discNumber: 2
        )),
        Example(fileName: "loose.mp3", tags: FilenameTagValues(
            title: "Loose Song", artist: "Some Artist", album: "Some Album", albumArtist: "Some Artist"
        ))
    ]

    /// The template on one line: a line break would end up in the folder names.
    private var normalizedText: String {
        text.filter { !$0.isNewline }
    }

    private var parsed: Result<FilenameTemplate, FilenameTemplate.ParseError> {
        do {
            return .success(try FilenameTemplate(normalizedText))
        } catch let error as FilenameTemplate.ParseError {
            return .failure(error)
        } catch {
            return .failure(FilenameTemplate.ParseError(message: error.localizedDescription))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Filename Template")
                .font(.headline)

            Text(
                """
                Decides where Consolidate library puts each file, relative to the library folder \
                it was added from. The file extension is kept.
                """
            )
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: $text)
                .font(.system(size: 12, design: .monospaced))
                .frame(height: 76)
                .padding(4)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.4))
                )

            errorOrPreview

            legend

            HStack {
                Button("Reset to Default") {
                    text = FilenameTemplate.defaultSource
                }
                .disabled(normalizedText == FilenameTemplate.defaultSource)

                Spacer()

                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Button("Save") {
                    save()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(isInvalid)
            }
        }
        .padding(20)
        .frame(width: 600)
    }

    private var isInvalid: Bool {
        if case .failure = parsed { return true }
        return normalizedText.isEmpty
    }

    @ViewBuilder private var errorOrPreview: some View {
        switch parsed {
        case .failure(let error):
            Label(error.message, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundColor(.red)
        case .success(let template):
            VStack(alignment: .leading, spacing: 4) {
                Text("Examples")
                    .font(.system(size: 12, weight: .semibold))
                ForEach(Self.examples) { example in
                    let url = URL(fileURLWithPath: "/" + example.fileName)
                    let stem = url.deletingPathExtension().lastPathComponent
                    Text(template.relativePath(tags: example.tags.lookup(fileStem: stem), originalURL: url))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var legend: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Tags")
                .font(.system(size: 12, weight: .semibold))

            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
                    ForEach(FilenameTemplate.legend, id: \.tag) { entry in
                        legendRow(entry.tag, entry.meaning)
                    }
                    Divider()
                    ForEach(FilenameTemplate.syntaxLegend, id: \.syntax) { entry in
                        legendRow(entry.syntax, entry.meaning)
                    }
                }
                .padding(8)
            }
            .frame(height: 170)
            .background(Color.secondary.opacity(0.08))
            .cornerRadius(6)
        }
    }

    private func legendRow(_ syntax: String, _ meaning: String) -> some View {
        GridRow {
            Text(syntax)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
            Text(meaning)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }

    private func save() {
        // The default is stored as "not set", so it keeps following the app's default.
        if normalizedText == FilenameTemplate.defaultSource {
            UserDefaults.standard.removeObject(forKey: LibraryManager.filenameTemplateKey)
        } else {
            UserDefaults.standard.set(normalizedText, forKey: LibraryManager.filenameTemplateKey)
        }
    }
}

#Preview {
    FilenameTemplateSheet()
}
