import AppKit
import Testing
@testable import Aelita

@MainActor
@Suite("Track deletion prompt")
struct TrackDeletionPromptTests {
    private let folders = [Folder(url: URL(fileURLWithPath: "/Music"))]

    private func track(_ path: String, title: String = "Song") -> Track {
        var track = Track(url: URL(fileURLWithPath: path))
        track.title = title
        return track
    }

    private func prompt(_ paths: [String]) -> NSAlert {
        TrackDeletion.makeAlert(for: paths.map { track($0) }, libraryFolders: folders)
    }

    @Test("each button does what its title says")
    func buttonsMatchActions() {
        let buttons = prompt(["/Music/A/1.mp3"]).buttons
        #expect(buttons.map(\.title) == ["Keep in Finder", "Move to Bin", "Cancel"])
        // AppKit numbers the responses in the order the buttons were added.
        #expect(TrackDeletion.mode(for: .alertFirstButtonReturn) == .keepFiles)
        #expect(TrackDeletion.mode(for: .alertSecondButtonReturn) == .moveToBin)
        #expect(TrackDeletion.mode(for: .alertThirdButtonReturn) == nil)
        #expect(TrackDeletion.mode(for: .cancel) == nil)
    }

    @Test("only Move to Bin is destructive, and it is not the default")
    func safeDefault() throws {
        let buttons = prompt(["/Music/A/1.mp3"]).buttons
        try #require(buttons.count == 3)
        #expect(buttons.map(\.hasDestructiveAction) == [false, true, false])
        #expect(buttons[0].keyEquivalent == "\r")
    }

    @Test("a single track is named and its path shown")
    func singleTrack() {
        let alert = TrackDeletion.makeAlert(
            for: [track("/Music/A/1.mp3", title: "One")],
            libraryFolders: folders
        )
        #expect(alert.messageText == "Delete “One”?")
        #expect(alert.informativeText.contains("/Music/A/1.mp3"))
        #expect(alert.alertStyle == .warning)
    }

    @Test("tracks from one folder raise no extra warning")
    func relatedTracks() {
        let alert = prompt(["/Music/A/1.mp3", "/Music/A/2.mp3"])
        #expect(alert.messageText == "Delete 2 tracks?")
        #expect(alert.informativeText.contains("/Music/A"))
        #expect(!alert.informativeText.contains("unrelated tracks"))
        #expect(alert.alertStyle == .warning)
    }

    @Test("tracks with only the library folder in common are flagged")
    func unrelatedTracks() {
        let alert = prompt(["/Music/A/1.mp3", "/Music/B/2.mp3"])
        #expect(alert.informativeText.contains("unrelated tracks"))
        #expect(alert.alertStyle == .critical)
    }
}
