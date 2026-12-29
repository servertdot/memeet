import Foundation
import Observation
import MeMeetCore

/// Isolated playback store for recorded meeting audio (`.m4a`).
/// Uses `@Observable` so 10 Hz progress ticks only re-render the playback bar
/// and active transcript segment highlight without invalidating `AppState`.
@Observable @MainActor
final class MeetingPlaybackStore {
    var loadedMeetingId: Int64?
    var loadedURL: URL?
    var isPlaying: Bool = false
    var currentTime: Double = 0
    var duration: Double = 0
    var playbackRate: Float = 1.0
    var errorMessage: String?

    @ObservationIgnored
    private let player = MeetingAudioPlayer()

    @ObservationIgnored
    private var isPreviewPlayback: Bool = false

    init() {
        player.onStateChanged = { [weak self] isPlaying, currentTime, duration in
            let callbackURL = self?.player.loadedURL
            Task { @MainActor [weak self] in
                guard let self, !self.isPreviewPlayback else { return }
                guard let currentURL = self.loadedURL, callbackURL == currentURL else { return }
                // Drop stale callbacks whose play state no longer matches the player.
                guard isPlaying == self.player.isPlaying else { return }
                if self.isPlaying != isPlaying {
                    self.isPlaying = isPlaying
                }
                if self.currentTime != currentTime {
                    self.currentTime = currentTime
                }
                if self.duration != duration {
                    self.duration = duration
                }
            }
        }
    }

    func prepare(meetingId: Int64, audioPath: String?) {
        let trimmed = audioPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPath = (trimmed?.isEmpty == false) ? trimmed : nil

        // Keep populated preview state intact during snapshot/preview rendering
        // unless a real audio file for this meeting actually exists on disk.
        if isPreviewPlayback, loadedMeetingId == meetingId {
            if let path = normalizedPath, FileManager.default.fileExists(atPath: path) {
                // Fall through and load the real audio file.
            } else {
                return
            }
        }

        if !isPreviewPlayback,
           let normalizedPath,
           loadedMeetingId == meetingId,
           loadedURL?.path == normalizedPath,
           errorMessage == nil {
            return
        }

        isPreviewPlayback = false
        stop()

        guard let path = normalizedPath, FileManager.default.fileExists(atPath: path) else {
            loadedMeetingId = nil
            loadedURL = nil
            isPlaying = false
            currentTime = 0
            duration = 0
            errorMessage = nil
            return
        }

        let url = URL(fileURLWithPath: path)
        do {
            try player.load(url: url)
            if player.playbackRate != playbackRate {
                player.setRate(playbackRate)
            }
            loadedMeetingId = meetingId
            loadedURL = url
            duration = player.duration
            currentTime = 0
            isPlaying = false
            errorMessage = nil
        } catch {
            loadedMeetingId = nil
            loadedURL = nil
            duration = 0
            currentTime = 0
            isPlaying = false
            errorMessage = error.localizedDescription
        }
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        if isPreviewPlayback {
            isPlaying = true
            return
        }
        guard loadedURL != nil else { return }
        errorMessage = nil
        player.play()
        isPlaying = player.isPlaying
        currentTime = player.currentTime
        duration = player.duration
    }

    func pause() {
        if isPreviewPlayback {
            isPlaying = false
            return
        }
        player.pause()
        isPlaying = false
        currentTime = player.currentTime
    }

    func seek(to seconds: Double, autoPlay: Bool = false) {
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        if isPreviewPlayback {
            currentTime = clamped
            if autoPlay {
                isPlaying = true
            }
            return
        }
        guard loadedURL != nil else { return }
        player.seek(to: clamped)
        currentTime = player.currentTime
        if autoPlay && !player.isPlaying {
            play()
        }
    }

    func setRate(_ rate: Float) {
        let clamped = max(0.5, min(2.0, rate))
        playbackRate = clamped
        if !isPreviewPlayback {
            player.setRate(clamped)
        }
    }

    func stop() {
        if isPreviewPlayback {
            isPlaying = false
            currentTime = 0
            return
        }
        player.stop()
        isPlaying = false
        currentTime = 0
    }

    func isSegmentActive(_ segment: MeetingSegment) -> Bool {
        loadedMeetingId == segment.meetingId
            && (isPlaying || currentTime > 0.05)
            && currentTime >= max(0, segment.startSec - 0.15)
            && currentTime <= segment.endSec + 0.35
    }

    func populatePreviewData(
        meetingId: Int64,
        currentTime: Double,
        duration: Double,
        isPlaying: Bool
    ) {
        player.stop()
        isPreviewPlayback = true
        let safeDuration = max(0, duration)
        let clampedTime = safeDuration > 0
            ? max(0, min(currentTime, safeDuration))
            : max(0, currentTime)
        loadedMeetingId = meetingId
        loadedURL = URL(fileURLWithPath: "/preview/meeting_\(meetingId).m4a")
        self.duration = safeDuration
        self.currentTime = clampedTime
        self.isPlaying = isPlaying
        errorMessage = nil
    }
}
