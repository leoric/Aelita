import Foundation
import Testing
@testable import Aelita

@Suite("TrackPathAnalysis")
struct TrackPathAnalysisTests {
    private let library = [URL(fileURLWithPath: "/Music")]

    private func analyse(_ paths: [String]) -> TrackPathAnalysis {
        TrackPathAnalysis(trackURLs: paths.map { URL(fileURLWithPath: $0) }, libraryFolderURLs: library)
    }

    @Test("tracks in one album folder share a path inside the library")
    func sameAlbum() {
        let result = analyse(["/Music/A/Album/1.mp3", "/Music/A/Album/2.mp3"])
        #expect(result.commonDirectory == "/Music/A/Album")
        #expect(result.sharesPathInsideLibraryFolder)
    }

    @Test("tracks in sibling folders share only the library folder itself")
    func siblings() {
        let result = analyse(["/Music/A/1.mp3", "/Music/B/2.mp3"])
        #expect(result.commonDirectory == "/Music")
        #expect(!result.sharesPathInsideLibraryFolder)
    }

    @Test("tracks in different top-level folders share nothing")
    func nothingShared() {
        let result = analyse(["/Music/A/1.mp3", "/Volumes/X/2.mp3"])
        #expect(result.commonDirectory == nil)
        #expect(!result.sharesPathInsideLibraryFolder)
    }
}
