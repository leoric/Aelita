import Foundation
import Testing
@testable import Aelita

@Suite("Listen tracking and ListenBrainz payload")
struct ListenSessionTests {
    private let origin = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeTrack() -> Track {
        var track = Track(url: URL(fileURLWithPath: "/music/song.mp3"))
        track.title = "Song"
        track.artist = "Artist"
        track.album = "Album"
        track.duration = 100
        return track
    }

    private func play(_ session: inout ListenSession, from start: Int, seconds: Int) {
        for second in start...(start + seconds) {
            session.sample(position: Double(second), at: origin.addingTimeInterval(Double(second)))
        }
    }

    @Test("Submits once, at half the track, stamped with the start")
    func submitsAtHalf() {
        var session = ListenSession(track: makeTrack(), entryId: .fresh())
        play(&session, from: 0, seconds: 49)
        // The claims mutate the session, and older Swift Testing can't call a mutating member
        // inside `#expect`, so each one is made first.
        let early = session.claimSubmission(length: 100)
        #expect(!early)
        play(&session, from: 50, seconds: 0)
        let atHalf = session.claimSubmission(length: 100)
        #expect(atHalf)
        let again = session.claimSubmission(length: 100)
        #expect(!again)
        #expect(session.startedAt == origin)
    }

    @Test("Long tracks need only four minutes")
    func capsAtFourMinutes() {
        var session = ListenSession(track: makeTrack(), entryId: .fresh())
        play(&session, from: 0, seconds: 240)
        let claimed = session.claimSubmission(length: 3600)
        #expect(claimed)
    }

    @Test("Seeking forward does not count as listening")
    func ignoresSeeks() {
        var session = ListenSession(track: makeTrack(), entryId: .fresh())
        play(&session, from: 0, seconds: 5)
        session.sample(position: 90, at: origin.addingTimeInterval(6))
        #expect(session.heard == 5)

        // Even after a long gap, once the jump has been announced.
        session.interrupt()
        session.sample(position: 99, at: origin.addingTimeInterval(600))
        #expect(session.heard == 5)
    }

    @Test("Play count rule: share or four minutes, within the limits")
    func playCountRule() {
        let rule = PlayCountRule(percent: 10)
        #expect(rule == PlayCountRule(percent: 50))
        #expect(!rule.isMet(heard: 49, length: 100))
        #expect(rule.isMet(heard: 50, length: 100))
        #expect(rule.isMet(heard: 240, length: 3600))
        #expect(!rule.isMet(heard: 10, length: 0))
    }

    @Test("A play is counted once per listen")
    func countsOnce() {
        var session = ListenSession(track: makeTrack(), entryId: .fresh())
        let rule = PlayCountRule(percent: 50)
        play(&session, from: 0, seconds: 50)
        let first = session.claimPlayCount(length: 100, rule: rule)
        #expect(first)
        let second = session.claimPlayCount(length: 100, rule: rule)
        #expect(!second)
    }

    @Test("Only a finished listen carries a time")
    func payloadTimes() throws {
        let single = ListenBrainzClient.payload(for: makeTrack(), type: .single, startedAt: origin)
        let listen = try #require((single["payload"] as? [[String: Any]])?.first)
        #expect(listen["listened_at"] as? Int == 1_700_000_000)

        let playing = ListenBrainzClient.payload(for: makeTrack(), type: .playingNow, startedAt: origin)
        let notice = try #require((playing["payload"] as? [[String: Any]])?.first)
        #expect(notice["listened_at"] == nil)
        #expect(playing["listen_type"] as? String == "playing_now")
    }
}
