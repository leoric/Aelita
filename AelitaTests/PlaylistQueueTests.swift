import Foundation
import Testing
@testable import Aelita

/// The queue edits the app makes on its own side. There is no player attached, so these pin
/// down the queue contents and the cursor, which is where the bookkeeping is easiest to get wrong.
@Suite("Playback queue")
struct PlaylistQueueTests {
    private func tracks(_ titles: String...) -> [Track] {
        titles.map { makeTrack(title: $0) }
    }

    /// A manager whose queue holds `titles`, with the cursor on `index` (-1 for a standby queue).
    private func makeManager(_ titles: [String], at index: Int) -> (PlaylistManager, [Track]) {
        let manager = PlaylistManager()
        let queue = titles.map { makeTrack(title: $0) }
        manager.currentQueue = queue
        manager.currentQueueIndex = index
        return (manager, queue)
    }

    private func titles(_ manager: PlaylistManager) -> [String] {
        manager.currentQueue.map(\.title)
    }

    // MARK: - Restoring and clearing

    @Test("a restored queue installs its tracks, cursor, source and playlist")
    func installRestoredQueue() {
        let manager = PlaylistManager()
        let queue = tracks("a", "b", "c")
        let playlist = Playlist(name: "Mix")

        manager.installRestoredQueue(queue, cursor: 1, source: .playlist, playlist: playlist)

        #expect(titles(manager) == ["a", "b", "c"])
        #expect(manager.currentQueueIndex == 1)
        #expect(manager.currentQueueSource == .playlist)
        #expect(manager.currentPlaylist?.id == playlist.id)
    }

    @Test("a restored queue without a cursor is a standby queue")
    func installRestoredStandbyQueue() {
        let manager = PlaylistManager()
        manager.installRestoredQueue(tracks("a"), cursor: nil, source: .folder, playlist: nil)

        #expect(manager.currentQueueIndex == -1)
        #expect(manager.currentQueueSource == .folder)
        #expect(manager.currentPlaylist == nil)
    }

    @Test("clearing empties the queue and forgets the playlist")
    func clearQueue() {
        let (manager, _) = makeManager(["a", "b"], at: 1)
        manager.currentPlaylist = Playlist(name: "Mix")

        manager.clearQueue()

        #expect(manager.currentQueue.isEmpty)
        #expect(manager.currentQueueIndex == -1)
        #expect(manager.currentPlaylist == nil)
    }

    @Test("a library queue needs a library")
    func libraryQueueWithoutLibrary() {
        let (manager, _) = makeManager(["a"], at: 0)
        manager.createLibraryQueue()
        #expect(titles(manager) == ["a"])
    }

    // MARK: - Play next

    @Test("play next on an empty queue starts it")
    func playNextEmpty() {
        let manager = PlaylistManager()
        manager.playNext(makeTrack(title: "first"))

        #expect(titles(manager) == ["first"])
        #expect(manager.currentQueueIndex == 0)
    }

    @Test("play next goes straight after the playing track")
    func playNextInsertsAfterCursor() {
        let (manager, _) = makeManager(["a", "b", "c", "d"], at: 1)
        manager.playNext(makeTrack(title: "new"))

        #expect(titles(manager) == ["a", "b", "new", "c", "d"])
        #expect(manager.currentQueueIndex == 1)
    }

    @Test("play next moves a track that is already queued after the cursor")
    func playNextMovesLaterTrack() {
        let (manager, queue) = makeManager(["a", "b", "c", "d"], at: 1)
        manager.playNext(queue[3])

        #expect(titles(manager) == ["a", "b", "d", "c"])
        #expect(manager.currentQueueIndex == 1)
    }

    @Test("play next moves a track from before the cursor without losing the playing one")
    func playNextMovesEarlierTrack() {
        let (manager, queue) = makeManager(["a", "b", "c", "d"], at: 1)
        manager.playNext(queue[0])

        #expect(titles(manager) == ["b", "a", "c", "d"])
        #expect(manager.currentQueueIndex == 0)
        #expect(manager.currentQueue[manager.currentQueueIndex].title == "b")
    }

    @Test("play next on the playing track changes nothing")
    func playNextPlayingTrack() {
        let (manager, queue) = makeManager(["a", "b", "c"], at: 1)
        manager.playNext(queue[1])

        #expect(titles(manager) == ["a", "b", "c"])
        #expect(manager.currentQueueIndex == 1)
    }

    @Test("play next on a standby queue puts the track first and keeps it idle")
    func playNextStandby() {
        let (manager, queue) = makeManager(["a", "b", "c"], at: -1)

        manager.playNext(makeTrack(title: "new"))
        #expect(titles(manager) == ["new", "a", "b", "c"])

        manager.playNext(queue[2])
        #expect(titles(manager) == ["c", "new", "a", "b"])
        #expect(manager.currentQueueIndex == -1)
    }

    // MARK: - Add to queue

    @Test("adding to an empty queue starts it")
    func addToEmpty() {
        let manager = PlaylistManager()
        manager.addToQueue(makeTrack(title: "first"))

        #expect(titles(manager) == ["first"])
        #expect(manager.currentQueueIndex == 0)
    }

    @Test("adding appends once and ignores a track that is already queued")
    func addAppends() {
        let (manager, queue) = makeManager(["a", "b"], at: 0)

        manager.addToQueue(makeTrack(title: "c"))
        manager.addToQueue(queue[0])
        manager.addToQueue(queue[1])

        #expect(titles(manager) == ["a", "b", "c"])
        #expect(manager.currentQueueIndex == 0)
    }

    @Test("adding to a standby queue moves an existing track to the end")
    func addStandby() {
        let (manager, queue) = makeManager(["a", "b", "c"], at: -1)

        manager.addToQueue(makeTrack(title: "d"))
        manager.addToQueue(queue[0])

        #expect(titles(manager) == ["b", "c", "d", "a"])
        #expect(manager.currentQueueIndex == -1)
    }

    // MARK: - Removing

    @Test("removing a track before the cursor moves the cursor back with it")
    func removeBeforeCursor() {
        let (manager, _) = makeManager(["a", "b", "c", "d"], at: 2)
        manager.removeFromQueue(at: 0)

        #expect(titles(manager) == ["b", "c", "d"])
        #expect(manager.currentQueueIndex == 1)
        #expect(manager.currentQueue[1].title == "c")
    }

    @Test("removing a track after the cursor leaves the cursor alone")
    func removeAfterCursor() {
        let (manager, _) = makeManager(["a", "b", "c", "d"], at: 1)
        manager.removeFromQueue(at: 3)

        #expect(titles(manager) == ["a", "b", "c"])
        #expect(manager.currentQueueIndex == 1)
    }

    @Test("the playing track and positions outside the queue cannot be removed")
    func removeRefused() {
        let (manager, _) = makeManager(["a", "b", "c"], at: 1)
        manager.removeFromQueue(at: 1)
        manager.removeFromQueue(at: -1)
        manager.removeFromQueue(at: 3)

        #expect(titles(manager) == ["a", "b", "c"])
        #expect(manager.currentQueueIndex == 1)
    }

    @Test("dropping an entry the engine discarded adjusts the cursor")
    func dropEntry() {
        let (before, _) = makeManager(["a", "b", "c", "d"], at: 2)
        before.dropQueueEntry(at: 0)
        #expect(titles(before) == ["b", "c", "d"])
        #expect(before.currentQueueIndex == 1)

        let (after, _) = makeManager(["a", "b", "c", "d"], at: 1)
        after.dropQueueEntry(at: 3)
        #expect(titles(after) == ["a", "b", "c"])
        #expect(after.currentQueueIndex == 1)

        let (current, _) = makeManager(["a", "b", "c"], at: 1)
        current.dropQueueEntry(at: 1)
        #expect(titles(current) == ["a", "c"])
        #expect(current.currentQueueIndex == 1)
    }

    @Test("dropping the last entry while it plays leaves the cursor on the new last one")
    func dropLastCurrentEntry() {
        let (manager, _) = makeManager(["a", "b", "c"], at: 2)
        manager.dropQueueEntry(at: 2)

        #expect(titles(manager) == ["a", "b"])
        #expect(manager.currentQueueIndex == 1)
    }

    @Test("dropping a position outside the queue does nothing")
    func dropOutOfRange() {
        let (manager, _) = makeManager(["a", "b"], at: 0)
        manager.dropQueueEntry(at: 5)
        manager.dropQueueEntry(at: -1)

        #expect(titles(manager) == ["a", "b"])
        #expect(manager.currentQueueIndex == 0)
    }

    // MARK: - Moving

    private func playing(_ manager: PlaylistManager) -> String {
        manager.currentQueue[manager.currentQueueIndex].title
    }

    @Test("moving the playing track takes the cursor with it")
    func movePlayingTrack() {
        let (manager, _) = makeManager(["a", "b", "c", "d", "e"], at: 2)
        manager.moveInQueue(from: 2, to: 4)

        #expect(titles(manager) == ["a", "b", "d", "e", "c"])
        #expect(manager.currentQueueIndex == 4)
        #expect(playing(manager) == "c")
    }

    @Test("moving a played track past the cursor keeps the same track playing")
    func moveEarlierPastCursor() {
        let (manager, _) = makeManager(["a", "b", "c", "d", "e"], at: 2)
        manager.moveInQueue(from: 0, to: 3)

        #expect(titles(manager) == ["b", "c", "d", "a", "e"])
        #expect(playing(manager) == "c")
    }

    @Test("moving an upcoming track before the cursor keeps the same track playing")
    func moveLaterBeforeCursor() {
        let (manager, _) = makeManager(["a", "b", "c", "d", "e"], at: 2)
        manager.moveInQueue(from: 4, to: 1)

        #expect(titles(manager) == ["a", "e", "b", "c", "d"])
        #expect(playing(manager) == "c")
    }

    @Test("moves that do not cross the cursor leave it where it is")
    func moveWithoutCrossing() {
        let (earlier, _) = makeManager(["a", "b", "c", "d", "e"], at: 2)
        earlier.moveInQueue(from: 0, to: 1)
        #expect(titles(earlier) == ["b", "a", "c", "d", "e"])
        #expect(earlier.currentQueueIndex == 2)

        let (later, _) = makeManager(["a", "b", "c", "d", "e"], at: 2)
        later.moveInQueue(from: 3, to: 4)
        #expect(titles(later) == ["a", "b", "c", "e", "d"])
        #expect(later.currentQueueIndex == 2)
    }

    @Test("moves outside the queue or onto the same spot do nothing")
    func moveRefused() {
        let (manager, _) = makeManager(["a", "b", "c"], at: 1)
        manager.moveInQueue(from: -1, to: 1)
        manager.moveInQueue(from: 1, to: 3)
        manager.moveInQueue(from: 3, to: 0)
        manager.moveInQueue(from: 0, to: -1)
        manager.moveInQueue(from: 2, to: 2)

        #expect(titles(manager) == ["a", "b", "c"])
        #expect(manager.currentQueueIndex == 1)
    }

    // MARK: - Jumping and shuffling

    @Test("jumping in the queue removes the track that was playing")
    func playFromQueue() {
        let (manager, _) = makeManager(["a", "b", "c"], at: 0)

        manager.playFromQueue(at: 2)
        #expect(titles(manager) == ["b", "c"])
        #expect(manager.currentQueueIndex == 1)

        manager.playFromQueue(at: 9)
        manager.playFromQueue(at: -1)
        #expect(manager.currentQueueIndex == 1)
    }

    @Test("repeat all keeps played tracks in the queue")
    func repeatAllKeepsPlayed() {
        let (manager, _) = makeManager(["a", "b"], at: 0)
        manager.repeatMode = .all

        manager.playNextTrack()

        #expect(titles(manager) == ["a", "b"])
        #expect(manager.currentQueueIndex == 1)
    }

    @Test("shuffling keeps every track and puts the cursor at the front")
    func shuffle() {
        let names = (1...20).map { "t\($0)" }
        let (manager, _) = makeManager(names, at: 5)

        manager.shuffleCurrentQueue()

        #expect(Set(titles(manager)) == Set(names))
        #expect(manager.currentQueue.count == names.count)
        #expect(manager.currentQueueIndex == 0)
    }

    @Test("shuffling a standby queue does not invent a playing track")
    func shuffleStandby() {
        let (manager, _) = makeManager(["a", "b", "c"], at: -1)
        manager.shuffleCurrentQueue()

        #expect(Set(titles(manager)) == ["a", "b", "c"])
        #expect(manager.currentQueueIndex == -1)
    }

    @Test("shuffling an empty queue does nothing")
    func shuffleEmpty() {
        let manager = PlaylistManager()
        manager.shuffleCurrentQueue()
        #expect(manager.currentQueue.isEmpty)
        #expect(manager.currentQueueIndex == -1)
    }
}
