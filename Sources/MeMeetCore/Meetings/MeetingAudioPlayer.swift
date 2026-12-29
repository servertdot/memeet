import Foundation
@preconcurrency import AVFoundation

/// Lightweight, thread-safe `.m4a`/audio playback controller for recorded meetings
/// with variable playback speed, seeking, and 10 Hz progress callbacks.
public final class MeetingAudioPlayer: @unchecked Sendable {
    private final class DelegateProxy: NSObject, AVAudioPlayerDelegate {
        weak var owner: MeetingAudioPlayer?

        func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
            owner?.handlePlaybackFinished()
        }

        func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
            owner?.handlePlaybackFinished()
        }
    }

    private let lock = NSLock()
    private let timerQueue = DispatchQueue(label: "com.memeet.meeting.audioplayer.timer", qos: .utility)
    private let delegateProxy = DelegateProxy()

    private var player: AVAudioPlayer?
    private var progressTimer: DispatchSourceTimer?
    private var _playbackRate: Float = 1.0
    private var _loadedURL: URL?
    private var _onStateChanged: ((_ isPlaying: Bool, _ currentTime: Double, _ duration: Double) -> Void)?

    public var onStateChanged: ((_ isPlaying: Bool, _ currentTime: Double, _ duration: Double) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onStateChanged
        }
        set {
            lock.lock()
            _onStateChanged = newValue
            lock.unlock()
        }
    }

    public var isPlaying: Bool {
        lock.lock()
        defer { lock.unlock() }
        return player?.isPlaying ?? false
    }

    public var currentTime: Double {
        lock.lock()
        defer { lock.unlock() }
        return player?.currentTime ?? 0
    }

    public var duration: Double {
        lock.lock()
        defer { lock.unlock() }
        return player?.duration ?? 0
    }

    public var playbackRate: Float {
        lock.lock()
        defer { lock.unlock() }
        return _playbackRate
    }

    public var loadedURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return _loadedURL
    }

    public init() {
        delegateProxy.owner = self
    }

    deinit {
        lock.lock()
        stopTimerLocked()
        player?.delegate = nil
        player?.stop()
        player = nil
        lock.unlock()
    }

    public func load(url: URL) throws {
        let newPlayer = try AVAudioPlayer(contentsOf: url)
        newPlayer.enableRate = true
        newPlayer.delegate = delegateProxy

        let snapshot: (Bool, Double, Double, ((Bool, Double, Double) -> Void)?) = {
            lock.lock()
            defer { lock.unlock() }
            stopTimerLocked()
            player?.delegate = nil
            player?.stop()

            newPlayer.rate = _playbackRate
            newPlayer.prepareToPlay()
            player = newPlayer
            _loadedURL = url
            return (false, 0, newPlayer.duration, _onStateChanged)
        }()

        snapshot.3?(snapshot.0, snapshot.1, snapshot.2)
    }

    public func play() {
        let snapshot: (Bool, Double, Double, ((Bool, Double, Double) -> Void)?)? = {
            lock.lock()
            defer { lock.unlock() }
            guard let player else { return nil }
            if player.duration > 0 && player.currentTime >= player.duration - 0.05 {
                player.currentTime = 0
            }
            player.rate = _playbackRate
            let started = player.play()
            if started {
                startTimerLocked()
            } else {
                stopTimerLocked()
            }
            return (player.isPlaying, player.currentTime, player.duration, _onStateChanged)
        }()

        if let s = snapshot {
            s.3?(s.0, s.1, s.2)
        }
    }

    public func pause() {
        let snapshot: (Bool, Double, Double, ((Bool, Double, Double) -> Void)?)? = {
            lock.lock()
            defer { lock.unlock() }
            stopTimerLocked()
            guard let player else { return nil }
            player.pause()
            return (false, player.currentTime, player.duration, _onStateChanged)
        }()

        if let s = snapshot {
            s.3?(s.0, s.1, s.2)
        }
    }

    public func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func seek(to seconds: Double) {
        let snapshot: (Bool, Double, Double, ((Bool, Double, Double) -> Void)?)? = {
            lock.lock()
            defer { lock.unlock() }
            guard let player else { return nil }
            let clamped = max(0, min(seconds, max(0, player.duration)))
            player.currentTime = clamped
            return (player.isPlaying, clamped, player.duration, _onStateChanged)
        }()

        if let s = snapshot {
            s.3?(s.0, s.1, s.2)
        }
    }

    public func setRate(_ rate: Float) {
        let clampedRate = max(0.5, min(2.0, rate))
        let snapshot: (Bool, Double, Double, ((Bool, Double, Double) -> Void)?)? = {
            lock.lock()
            defer { lock.unlock() }
            _playbackRate = clampedRate
            guard let player else { return nil }
            player.rate = clampedRate
            return (player.isPlaying, player.currentTime, player.duration, _onStateChanged)
        }()

        if let s = snapshot {
            s.3?(s.0, s.1, s.2)
        }
    }

    public func stop() {
        let snapshot: (Bool, Double, Double, ((Bool, Double, Double) -> Void)?)? = {
            lock.lock()
            defer { lock.unlock() }
            stopTimerLocked()
            guard let player else { return nil }
            player.stop()
            player.currentTime = 0
            return (false, 0, player.duration, _onStateChanged)
        }()

        if let s = snapshot {
            s.3?(s.0, s.1, s.2)
        }
    }

    // MARK: - Progress Timer & Delegate Handling

    private func startTimerLocked() {
        stopTimerLocked()
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            self?.handleTimerTick()
        }
        progressTimer = timer
        timer.resume()
    }

    private func stopTimerLocked() {
        if let timer = progressTimer {
            timer.setEventHandler {}
            timer.cancel()
            progressTimer = nil
        }
    }

    private func handleTimerTick() {
        let snapshot: (Bool, Double, Double, ((Bool, Double, Double) -> Void)?)? = {
            lock.lock()
            defer { lock.unlock() }
            guard let player else {
                stopTimerLocked()
                return nil
            }
            let playing = player.isPlaying
            let current = player.currentTime
            let dur = player.duration
            if !playing {
                stopTimerLocked()
            }
            return (playing, current, dur, _onStateChanged)
        }()

        if let s = snapshot {
            s.3?(s.0, s.1, s.2)
        }
    }

    private func handlePlaybackFinished() {
        let snapshot: (Bool, Double, Double, ((Bool, Double, Double) -> Void)?)? = {
            lock.lock()
            defer { lock.unlock() }
            stopTimerLocked()
            guard let player else { return nil }
            return (false, 0, player.duration, _onStateChanged)
        }()

        if let s = snapshot {
            s.3?(s.0, s.1, s.2)
        }
    }
}
