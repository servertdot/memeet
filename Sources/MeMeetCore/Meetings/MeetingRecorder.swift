import Foundation

/// Suppresses acoustic echo bleed when remote speaker audio leaks from loudspeakers into the microphone.
public final class EchoDeduplicator: @unchecked Sendable {
    private struct RecentUtterance {
        let normalizedTokens: Set<String>
        let normalizedText: String
        let startSec: Double
        let endSec: Double
    }

    private let lock = NSLock()
    private var recentRemote: [RecentUtterance] = []
    private let windowSec: Double
    private let similarityThreshold: Double

    public init(windowSec: Double = 3.0, similarityThreshold: Double = 0.65) {
        self.windowSec = windowSec
        self.similarityThreshold = similarityThreshold
    }

    public func recordRemote(text: String, startSec: Double, endSec: Double) {
        let tokens = Self.tokenize(text)
        guard !tokens.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        recentRemote.append(RecentUtterance(
            normalizedTokens: tokens,
            normalizedText: Self.normalize(text),
            startSec: startSec,
            endSec: endSec
        ))
        // Keep last 40 remote utterances
        if recentRemote.count > 40 {
            recentRemote.removeFirst(recentRemote.count - 40)
        }
    }

    /// Returns true if the mic (`me`) utterance closely matches a recent remote utterance within the echo window.
    public func isLikelyEchoOfRemote(text: String, startSec: Double, endSec: Double) -> Bool {
        let tokens = Self.tokenize(text)
        guard !tokens.isEmpty else { return false }
        let normText = Self.normalize(text)

        lock.lock()
        defer { lock.unlock() }

        for remote in recentRemote.reversed() {
            // Check temporal overlap or close proximity (mic captures speaker bleed slightly after or during playback)
            let withinTime = (startSec <= remote.endSec + windowSec) && (endSec >= remote.startSec - windowSec)
            guard withinTime else { continue }

            if normText == remote.normalizedText {
                return true
            }
            if normText.count >= 8 && (remote.normalizedText.contains(normText) || normText.contains(remote.normalizedText)) {
                return true
            }

            let overlap = tokens.intersection(remote.normalizedTokens).count
            let denom = min(tokens.count, remote.normalizedTokens.count)
            if denom > 0 && Double(overlap) / Double(denom) >= similarityThreshold {
                return true
            }
        }
        return false
    }

    public func reset() {
        lock.lock()
        recentRemote.removeAll()
        lock.unlock()
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func tokenize(_ text: String) -> Set<String> {
        Set(
            text.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 2 }
        )
    }
}

/// Orchestrates dual-channel live meeting transcription:
/// - Channel A (`me`): Microphone (`MicCapture`) -> `TinyASRSession`
/// - Channel B (`remote`): System Audio (`SystemAudioTap`) -> `TinyASRSession`
/// Both channels share one loaded `TinyASREngine` instance and synchronize timestamps to a shared monotonic clock.
public final class MeetingRecorder: @unchecked Sendable {
    public var onCommittedSegment: ((MeetingSegment) -> Void)?
    public var onPartialText: ((MeetingChannel, String) -> Void)?
    public var onAudioLevel: ((MeetingChannel, Float) -> Void)?
    public var onSystemAudioStatus: ((Bool, String?) -> Void)?

    private let micCapture = MicCapture()
    private let systemTap = SystemAudioTap()
    private let echoDeduplicator = EchoDeduplicator()
    private let diarizer = SpeakerDiarizer()

    private let meQueue = DispatchQueue(label: "com.memeet.meeting.me", qos: .userInteractive)
    private let remoteQueue = DispatchQueue(label: "com.memeet.meeting.remote", qos: .userInteractive)

    private let stateLock = NSLock()
    private var meetingId: Int64 = 0
    private var startedUptime: TimeInterval = 0
    private var meSession: TinyASRSession?
    private var remoteSession: TinyASRSession?
    private var meCommittedWordCount = 0
    private var remoteCommittedWordCount = 0
    private var activeCorrections: [CorrectionPair] = []
    private var savedProfiles: [SpeakerProfile] = []
    private var speakerEmbedder: SpeakerEmbedder?
    private var isRecording = false
    private var paused = false
    private var micMuted = false
    private var systemAudioMuted = false
    private var pausedAccumulatedSec: TimeInterval = 0
    private var pauseStartedUptime: TimeInterval?

    public var isPaused: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return paused
    }

    public var isMicMuted: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return micMuted
    }

    public var isSystemAudioMuted: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return systemAudioMuted
    }

    public func isChannelMuted(_ channel: MeetingChannel) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        switch channel {
        case .me: return micMuted
        case .remote: return systemAudioMuted
        }
    }

    public func shouldCapture(channel: MeetingChannel) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !paused else { return false }
        switch channel {
        case .me: return !micMuted
        case .remote: return !systemAudioMuted
        }
    }

    // Rolling audio ring buffer for remote channel (~45 s @ 16 kHz) so we can slice exact speech clips for WeSpeaker
    private var remoteAudioBuffer: [Float] = []
    private var remoteAudioBaseSample: Int = 0
    private let maxRemoteRingSamples: Int = 16_000 * 45

    public init() {}

    public func start(
        meetingId: Int64,
        engine: TinyASREngine,
        language: String,
        contextPhrases: [String],
        corrections: [CorrectionPair],
        speakerEmbedder: SpeakerEmbedder? = nil,
        savedProfiles: [SpeakerProfile] = []
    ) throws {
        stop(discardPending: true)

        self.meetingId = meetingId
        self.startedUptime = ProcessInfo.processInfo.systemUptime
        self.activeCorrections = corrections
        self.speakerEmbedder = speakerEmbedder
        self.savedProfiles = savedProfiles
        self.meCommittedWordCount = 0
        self.remoteCommittedWordCount = 0
        self.echoDeduplicator.reset()
        self.diarizer.reset()
        stateLock.lock()
        self.paused = false
        self.micMuted = false
        self.systemAudioMuted = false
        stateLock.unlock()
        self.pausedAccumulatedSec = 0
        self.pauseStartedUptime = nil
        remoteQueue.sync {
            self.remoteAudioBuffer.removeAll(keepingCapacity: true)
            self.remoteAudioBaseSample = 0
        }

        let fallbackLang = L10n.language == .russian ? "ru" : "en"
        let resolvedLang = (language == "auto" || !engine.languages.contains(language))
            ? (engine.languages.contains(fallbackLang) ? fallbackLang : (engine.languages.first ?? "en"))
            : language

        let meSess = try engine.makeSession(language: resolvedLang, beam: 4, lowCPU: false)
        let remSess = try engine.makeSession(language: resolvedLang, beam: 4, lowCPU: false)

        if !contextPhrases.isEmpty {
            meSess.setContextPhrases(contextPhrases, score: 1.45)
            remSess.setContextPhrases(contextPhrases, score: 1.45)
        }

        meQueue.sync { self.meSession = meSess }
        remoteQueue.sync { self.remoteSession = remSess }

        // Wire Microphone -> Channel A ("Me")
        micCapture.onWaveformBars = { [weak self] bars in
            guard let self, self.shouldCapture(channel: .me) else { return }
            let avg = bars.isEmpty ? 0 : bars.reduce(0, +) / Float(bars.count)
            self.onAudioLevel?(.me, avg)
        }
        micCapture.onAudioChunk = { [weak self] samples in
            guard let self, self.shouldCapture(channel: .me) else { return }
            self.handleAudio(channel: .me, samples: samples)
        }

        // Wire System Audio Process Tap -> Channel B ("Speaker")
        systemTap.onLevel = { [weak self] level in
            guard let self, self.shouldCapture(channel: .remote) else { return }
            self.onAudioLevel?(.remote, level)
        }
        systemTap.onAudioChunk = { [weak self] samples in
            guard let self, self.shouldCapture(channel: .remote) else { return }
            self.handleAudio(channel: .remote, samples: samples)
        }

        try micCapture.start()

        do {
            try systemTap.start()
            onSystemAudioStatus?(true, nil)
        } catch {
            // Continue recording microphone cleanly even if System Audio permission isn't granted yet
            onSystemAudioStatus?(false, error.localizedDescription)
        }

        stateLock.lock()
        isRecording = true
        stateLock.unlock()
    }

    public func setPaused(_ pause: Bool) {
        stateLock.lock()
        let changed = pause != paused
        if isRecording && changed {
            paused = pause
        }
        let active = isRecording
        stateLock.unlock()

        guard active, changed else { return }
        if pause {
            pauseStartedUptime = ProcessInfo.processInfo.systemUptime
            onPartialText?(.me, "")
            onPartialText?(.remote, "")
            onAudioLevel?(.me, 0)
            onAudioLevel?(.remote, 0)
            meQueue.async { [weak self] in
                self?.onPartialText?(.me, "")
                self?.onAudioLevel?(.me, 0)
            }
            remoteQueue.async { [weak self] in
                self?.onPartialText?(.remote, "")
                self?.onAudioLevel?(.remote, 0)
            }
        } else if let pStart = pauseStartedUptime {
            pausedAccumulatedSec += max(0, ProcessInfo.processInfo.systemUptime - pStart)
            pauseStartedUptime = nil
        }
    }

    public func setMicMuted(_ muted: Bool) {
        stateLock.lock()
        let changed = muted != micMuted
        micMuted = muted
        stateLock.unlock()

        guard changed, muted else { return }
        onPartialText?(.me, "")
        onAudioLevel?(.me, 0)
        meQueue.async { [weak self] in
            self?.onPartialText?(.me, "")
            self?.onAudioLevel?(.me, 0)
        }
    }

    public func setSystemAudioMuted(_ muted: Bool) {
        stateLock.lock()
        let changed = muted != systemAudioMuted
        systemAudioMuted = muted
        stateLock.unlock()

        guard changed, muted else { return }
        onPartialText?(.remote, "")
        onAudioLevel?(.remote, 0)
        remoteQueue.async { [weak self] in
            self?.onPartialText?(.remote, "")
            self?.onAudioLevel?(.remote, 0)
        }
    }

    public func stop(discardPending: Bool = false) {
        micCapture.stop()
        systemTap.stop()
        stateLock.lock()
        let wasRecording = isRecording
        isRecording = false
        paused = false
        micMuted = false
        systemAudioMuted = false
        stateLock.unlock()

        guard wasRecording else {
            meQueue.sync { self.meSession = nil }
            remoteQueue.sync { self.remoteSession = nil }
            return
        }

        if !discardPending {
            let group = DispatchGroup()
            group.enter()
            meQueue.async { [weak self] in
                defer { group.leave() }
                guard let self, let sess = self.meSession else { return }
                let update = sess.finish()
                self.drainCommitted(channel: .me, update: update)
                self.meSession = nil
            }
            group.enter()
            remoteQueue.async { [weak self] in
                defer { group.leave() }
                guard let self, let sess = self.remoteSession else { return }
                let update = sess.finish()
                self.drainCommitted(channel: .remote, update: update)
                self.remoteSession = nil
            }
            _ = group.wait(timeout: .now() + 4.0)
        } else {
            meQueue.sync { self.meSession = nil }
            remoteQueue.sync { self.remoteSession = nil }
        }

        onPartialText?(.me, "")
        onPartialText?(.remote, "")
        onAudioLevel?(.me, 0)
        onAudioLevel?(.remote, 0)
    }

    private func handleAudio(channel: MeetingChannel, samples: [Float]) {
        let queue = channel == .me ? meQueue : remoteQueue
        queue.async { [weak self] in
            guard let self, self.shouldCapture(channel: channel) else { return }
            if channel == .remote {
                self.remoteAudioBuffer.append(contentsOf: samples)
                if self.remoteAudioBuffer.count > self.maxRemoteRingSamples {
                    let drop = self.remoteAudioBuffer.count - self.maxRemoteRingSamples
                    self.remoteAudioBuffer.removeFirst(drop)
                    self.remoteAudioBaseSample += drop
                }
            }
            let sess = channel == .me ? self.meSession : self.remoteSession
            guard let sess else { return }

            let update = sess.push(samples: samples)
            self.drainCommitted(channel: channel, update: update)
            self.onPartialText?(channel, update.partialText)
        }
    }

    private func sliceRemoteAudio(startSec: Double, endSec: Double) -> [Float]? {
        let startSample = max(0, Int(startSec * 16_000.0))
        let endSample = max(startSample, Int(endSec * 16_000.0))
        let localStart = max(0, startSample - remoteAudioBaseSample)
        let localEnd = min(remoteAudioBuffer.count, endSample - remoteAudioBaseSample)
        guard localEnd > localStart else { return nil }
        return Array(remoteAudioBuffer[localStart..<localEnd])
    }

    private func drainCommitted(channel: MeetingChannel, update: TranscriptUpdate) {
        let words = update.committedWords
        let prevCount = channel == .me ? meCommittedWordCount : remoteCommittedWordCount
        guard words.count > prevCount else { return }

        let newWords = Array(words[prevCount...])
        if channel == .me {
            meCommittedWordCount = words.count
        } else {
            remoteCommittedWordCount = words.count
        }

        let rawJoined = ASRWord.joinWords(newWords)
        guard !rawJoined.isEmpty else { return }

        let corrected = DiffLearningEngine.applyCorrections(to: rawJoined, pairs: activeCorrections)
        let nowRel = max(0, ProcessInfo.processInfo.systemUptime - startedUptime)
        let startSec = newWords.first?.start ?? max(0, nowRel - 1.0)
        let endSec = newWords.last?.end ?? nowRel

        var clusterId = "me"
        var speakerLabel = channel.defaultSpeakerLabel
        var profileId: Int64? = nil
        var embedding: [Float]? = nil

        if channel == .remote {
            echoDeduplicator.recordRemote(text: corrected.text, startSec: startSec, endSec: endSec)

            if let embedder = speakerEmbedder,
               let clip = sliceRemoteAudio(startSec: startSec, endSec: endSec) {
                embedding = embedder.extractEmbedding(samples: clip)
            }
            let assigned = diarizer.assignOnline(
                embedding: embedding,
                durationSec: max(0, endSec - startSec),
                savedProfiles: savedProfiles
            )
            clusterId = assigned.clusterId
            speakerLabel = assigned.label
            profileId = assigned.profileId
        } else if echoDeduplicator.isLikelyEchoOfRemote(text: corrected.text, startSec: startSec, endSec: endSec) {
            return
        }

        let segment = MeetingSegment(
            meetingId: meetingId,
            channel: channel,
            speakerClusterId: clusterId,
            speakerProfileId: profileId,
            speakerLabel: speakerLabel,
            startSec: startSec,
            endSec: endSec,
            rawText: corrected.text,
            embedding: embedding
        )
        onCommittedSegment?(segment)
    }
}
