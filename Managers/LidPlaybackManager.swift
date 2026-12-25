//
// LidPlaybackManager class
//
// Pauses playback when the MacBook lid is closed and resumes it when the display
// wakes again. Without this, a Mac that does a maintenance wake (DarkWake) with the
// lid shut keeps the player "playing" with the display off: the progress keeps
// ticking past the end of the track, and the player is unusable when the lid opens.
//
// Mirrors the logic of the sleep-music daemon:
//  - pause only if the lid is actually closed (display sleep with the lid open, e.g.
//    an external monitor setup, does nothing);
//  - resume only on *display* wake, never on DarkWake, which would restart playback
//    and keep the Mac awake;
//  - resume only if what we paused is still the current item and still paused.
//

import AppKit
import Foundation
import IOKit

class LidPlaybackManager: NSObject {
    static let pauseOnLidCloseKey = "pauseOnLidClose"
    static let resumeOnLidOpenKey = "resumeOnLidOpen"

    /// What we paused, so resume can verify the player is still in the state we left it.
    private enum PausedItem: Equatable {
        case track(URL)
        case station(Int64?)
    }

    private let playbackManager: PlaybackManager
    private var pausedItem: PausedItem?

    init(playbackManager: PlaybackManager) {
        self.playbackManager = playbackManager
        super.init()

        let center = NSWorkspace.shared.notificationCenter
        // System sleep and display sleep both fire on lid close; the second one finds
        // nothing playing and must leave `pausedItem` alone.
        center.addObserver(self, selector: #selector(handleSleep),
                           name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(handleSleep),
                           name: NSWorkspace.screensDidSleepNotification, object: nil)
        // Display wake only. didWakeNotification also fires for DarkWake.
        center.addObserver(self, selector: #selector(handleDisplayWake),
                           name: NSWorkspace.screensDidWakeNotification, object: nil)
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    // MARK: - Handlers

    @objc
    private func handleSleep(_ notification: Notification) {
        guard UserDefaults.standard.bool(forKey: Self.pauseOnLidCloseKey) else { return }
        guard Self.isLidClosed() else {
            Logger.info("Lid open, not pausing for sleep")
            return
        }
        guard playbackManager.isPlaying || playbackManager.isBuffering else { return }

        if let station = playbackManager.currentStation {
            pausedItem = .station(station.id)
            playbackManager.stopStation()
        } else if let track = playbackManager.currentTrack {
            pausedItem = .track(track.url)
            playbackManager.togglePlayPause()
        } else {
            return
        }
        Logger.info("Lid closed, paused playback")
    }

    @objc
    private func handleDisplayWake(_ notification: Notification) {
        guard let paused = pausedItem else { return }
        pausedItem = nil

        guard UserDefaults.standard.bool(forKey: Self.resumeOnLidOpenKey) else { return }
        guard !playbackManager.isPlaying, !playbackManager.isBuffering else {
            Logger.info("Display woke, playback already running; not resuming")
            return
        }

        switch paused {
        case .station(let id):
            guard let station = playbackManager.currentStation, station.id == id else {
                Logger.info("Display woke, station changed since pause; not resuming")
                return
            }
            playbackManager.playStation(station)
        case .track(let url):
            guard playbackManager.currentTrack?.url == url, playbackManager.currentStation == nil else {
                Logger.info("Display woke, track changed since pause; not resuming")
                return
            }
            playbackManager.togglePlayPause()
        }
        Logger.info("Display woke, resumed playback")
    }

    // MARK: - Lid state

    /// Reads `AppleClamshellState` from the power-management root domain. Absent on
    /// desktop Macs, which therefore never count as closed.
    static func isLidClosed() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(service) }

        let property = IORegistryEntryCreateCFProperty(
            service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue()
        return (property as? Bool) ?? false
    }
}
