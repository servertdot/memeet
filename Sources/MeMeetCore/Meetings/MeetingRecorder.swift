import Foundation
import Accelerate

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
    private struct AutoLIDChannelBuffer {
        static let rmsThreshold: Float = 0.006
        static let maxPreRollSamples: Int = 4_000     // 0.25 s @ 16 kHz
        static let targetSpeechSamples: Int = 12_000  // 0.75 s @ 16 kHz
        static let maxBufferedSamples: Int = 48_000   // 3.0 s hard cap

        var preRoll: [Float] = []
        var speechBuffer: [Float] = []
        var speechSamplesCount: Int = 0
        var speechStarted: Bool = false
        var bufferStartSec: Double = 0

        mutating func reset() {
            preRoll.removeAll(keepingCapacity: false)
            speechBuffer.removeAll(keepingCapacity: false)
            speechSamplesCount = 0
            speechStarted = false
            bufferStartSec = 0
        }
    }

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
    private var activeEngine: TinyASREngine?
    private var activeContextPhrases: [String] = []
    private var autoLIDEnabled = false
    private var autoLIDFallbackLanguage = "en"
    private var sharedDetectedLanguage: String?
    private var meSession: TinyASRSession?
    private var remoteSession: TinyASRSession?
    private var meLIDBuffer = AutoLIDChannelBuffer()
    private var remoteLIDBuffer = AutoLIDChannelBuffer()
    private var meSessionOffsetSec: Double = 0
    private var remoteSessionOffsetSec: Double = 0
    private var meCommittedWordCount = 0
    private var remoteCommittedWordCount = 0
    private var activeCorrections: [CorrectionPair] = []
    private var savedProfiles: [SpeakerProfile] = []
    private var speakerEmbedder: SpeakerEmbedder?
    private var audioWriter: MeetingAudioWriter?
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

    /// Pure, testable Auto-LID resolver: invokes `detector` on `samples` and validates membership
    /// in `supportedLanguages`, falling back cleanly to `fallback` (or the first supported language).
    public static func resolveAutoLanguage(
        samples: [Float],
        detector: ([Float]) -> String?,
        supportedLanguages: [String],
        fallback: String
    ) -> String {
        if !samples.isEmpty,
           let rawDetected = detector(samples)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawDetected.isEmpty {
            if supportedLanguages.contains(rawDetected) {
                return rawDetected
            }
            if let matched = supportedLanguages.first(where: { $0.caseInsensitiveCompare(rawDetected) == .orderedSame }) {
                return matched
            }
        }
        if supportedLanguages.contains(fallback) {
            return fallback
        }
        if let matchedFallback = supportedLanguages.first(where: { $0.caseInsensitiveCompare(fallback) == .orderedSame }) {
            return matchedFallback
        }
        return supportedLanguages.first ?? fallback
    }

    /// Offline re-transcription & WeSpeaker re-diarization pipeline for a recorded meeting audio file (`.m4a`/`.wav`/etc.).
    public static func retranscribeMeetingAudio(
        url: URL,
        meetingId: Int64,
        engine: TinyASREngine,
        language: String,
        contextPhrases: [String],
        corrections: [CorrectionPair],
        speakerEmbedder: SpeakerEmbedder?,
        savedProfiles: [SpeakerProfile]
    ) throws -> [MeetingSegment] {
        let samples = try MeetingAudioStore.decodeAudioFileTo16kMono(url: url)
        guard !samples.isEmpty else { return [] }

        let preferredFallback = L10n.language == .russian ? "ru" : "en"
        let fallbackLang = engine.languages.contains(preferredFallback)
            ? preferredFallback
            : (engine.languages.first ?? "en")

        let resolvedLang: String
        if language == "auto" {
            let lidWindow = extractSpeechWindowForLID(samples: samples, maxSamples: 16_000 * 5)
            resolvedLang = resolveAutoLanguage(
                samples: lidWindow,
                detector: { engine.detectLanguage(samples: $0)?.language },
                supportedLanguages: engine.languages,
                fallback: fallbackLang
            )
        } else if engine.languages.contains(language) {
            resolvedLang = language
        } else {
            resolvedLang = fallbackLang
        }

        let session = try engine.makeSession(language: resolvedLang, beam: 4, lowCPU: false)
        if !contextPhrases.isEmpty {
            session.setContextPhrases(contextPhrases, score: 1.45)
        }

        let chunkSize = 5_120 // 320 ms @ 16 kHz
        var committedWordCount = 0
        var nextTempId: Int64 = 1
        var segments: [MeetingSegment] = []

        func appendCommitted(from update: TranscriptUpdate) {
            let words = update.committedWords
            guard words.count > committedWordCount else { return }
            let newWords = Array(words[committedWordCount...])
            committedWordCount = words.count

            let rawJoined = ASRWord.joinWords(newWords)
            guard !rawJoined.isEmpty else { return }

            let corrected = DiffLearningEngine.applyCorrections(to: rawJoined, pairs: corrections)
            let startSec = max(0, newWords.first?.start ?? 0)
            let endSec = max(startSec, newWords.last?.end ?? startSec)

            var embedding: [Float]? = nil
            if let embedder = speakerEmbedder {
                let startSample = max(0, min(samples.count, Int(startSec * 16_000.0)))
                let endSample = max(startSample, min(samples.count, Int(endSec * 16_000.0)))
                if endSample > startSample {
                    let clip = Array(samples[startSample..<endSample])
                    embedding = embedder.extractEmbedding(samples: clip)
                }
            }

            let segment = MeetingSegment(
                id: nextTempId,
                meetingId: meetingId,
                channel: .remote,
                speakerClusterId: "spk_1",
                speakerProfileId: nil,
                speakerLabel: MeetingChannel.remote.defaultSpeakerLabel,
                startSec: startSec,
                endSec: endSec,
                rawText: corrected.text,
                embedding: embedding
            )
            nextTempId += 1
            segments.append(segment)
        }

        var offset = 0
        while offset < samples.count {
            let end = min(offset + chunkSize, samples.count)
            let chunk = Array(samples[offset..<end])
            let update = session.push(samples: chunk)
            appendCommitted(from: update)
            offset = end
        }

        let finalUpdate = session.finish()
        appendCommitted(from: finalUpdate)

        guard !segments.isEmpty else { return [] }

        // Run offline WeSpeaker agglomerative clustering & saved profile matching
        let diarizer = SpeakerDiarizer()
        let refined = diarizer.refinePostMeeting(segments: segments, savedProfiles: savedProfiles)
        if !refined.isEmpty {
            let byId = Dictionary(uniqueKeysWithValues: refined.map { ($0.segmentId, $0) })
            for i in segments.indices {
                if let assignment = byId[segments[i].id] {
                    segments[i].speakerClusterId = assignment.clusterId
                    segments[i].speakerLabel = assignment.label
                    segments[i].speakerProfileId = assignment.profileId
                }
            }
        }

        // Reset temporary clustering IDs back to 0 for clean database persistence
        for i in segments.indices {
            segments[i].id = 0
        }

        return segments
    }

    public func start(
        meetingId: Int64,
        engine: TinyASREngine,
        language: String,
        contextPhrases: [String],
        corrections: [CorrectionPair],
        speakerEmbedder: SpeakerEmbedder? = nil,
        savedProfiles: [SpeakerProfile] = [],
        preferredMicUID: String? = nil,
        targetAppBundleIds: Set<String> = [],
        saveAudioURL: URL? = nil
    ) throws {
        stop(discardPending: true)

        self.meetingId = meetingId
        self.startedUptime = ProcessInfo.processInfo.systemUptime
        self.activeEngine = engine
        self.activeContextPhrases = contextPhrases
        self.activeCorrections = corrections
        self.speakerEmbedder = speakerEmbedder
        self.savedProfiles = savedProfiles
        self.meCommittedWordCount = 0
        self.remoteCommittedWordCount = 0
        self.meSessionOffsetSec = 0
        self.remoteSessionOffsetSec = 0
        self.echoDeduplicator.reset()
        self.diarizer.reset()

        stateLock.lock()
        self.paused = false
        self.micMuted = false
        self.systemAudioMuted = false
        self.sharedDetectedLanguage = nil
        stateLock.unlock()

        self.pausedAccumulatedSec = 0
        self.pauseStartedUptime = nil

        meQueue.sync {
            self.meSession = nil
            self.meLIDBuffer.reset()
        }
        remoteQueue.sync {
            self.remoteSession = nil
            self.remoteLIDBuffer.reset()
            self.remoteAudioBuffer.removeAll(keepingCapacity: true)
            self.remoteAudioBaseSample = 0
        }

        // Apply device & per-app audio routing from Contract 1B
        micCapture.preferredDeviceUID = preferredMicUID
        systemTap.targetAppBundleIds = targetAppBundleIds

        if let saveAudioURL {
            self.audioWriter = try? MeetingAudioWriter(outputURL: saveAudioURL)
        } else {
            self.audioWriter = nil
        }

        let preferredFallback = L10n.language == .russian ? "ru" : "en"
        let fallbackLang = engine.languages.contains(preferredFallback)
            ? preferredFallback
            : (engine.languages.first ?? "en")

        if language == "auto" {
            self.autoLIDEnabled = true
            self.autoLIDFallbackLanguage = fallbackLang
        } else {
            self.autoLIDEnabled = false
            self.autoLIDFallbackLanguage = fallbackLang
            let resolvedLang = engine.languages.contains(language) ? language : fallbackLang

            let meSess = try engine.makeSession(language: resolvedLang, beam: 4, lowCPU: false)
            let remSess = try engine.makeSession(language: resolvedLang, beam: 4, lowCPU: false)

            if !contextPhrases.isEmpty {
                meSess.setContextPhrases(contextPhrases, score: 1.45)
                remSess.setContextPhrases(contextPhrases, score: 1.45)
            }

            meQueue.sync { self.meSession = meSess }
            remoteQueue.sync { self.remoteSession = remSess }
        }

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
            meQueue.sync {
                self.meSession = nil
                self.meLIDBuffer.reset()
            }
            remoteQueue.sync {
                self.remoteSession = nil
                self.remoteLIDBuffer.reset()
            }
            _ = audioWriter?.finish()
            audioWriter = nil
            activeEngine = nil
            return
        }

        if !discardPending {
            let group = DispatchGroup()
            group.enter()
            meQueue.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                self.flushChannelOnStopLocked(channel: .me)
            }
            group.enter()
            remoteQueue.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                self.flushChannelOnStopLocked(channel: .remote)
            }
            _ = group.wait(timeout: .now() + 4.0)
        } else {
            meQueue.sync {
                self.meSession = nil
                self.meLIDBuffer.reset()
            }
            remoteQueue.sync {
                self.remoteSession = nil
                self.remoteLIDBuffer.reset()
            }
        }

        _ = audioWriter?.finish()
        audioWriter = nil
        activeEngine = nil

        onPartialText?(.me, "")
        onPartialText?(.remote, "")
        onAudioLevel?(.me, 0)
        onAudioLevel?(.remote, 0)
    }

    private func handleAudio(channel: MeetingChannel, samples: [Float]) {
        // Persist raw dual-channel audio concurrently when meeting audio recording is enabled
        audioWriter?.append(channel: channel, samples: samples)

        let queue = channel == .me ? meQueue : remoteQueue
        queue.async { [weak self] in
            guard let self, self.shouldCapture(channel: channel) else { return }

            if let sess = (channel == .me ? self.meSession : self.remoteSession) {
                self.pushSamples(channel: channel, session: sess, samples: samples)
                return
            }

            guard self.autoLIDEnabled else { return }
            self.bufferAndDetectAutoLIDLocked(channel: channel, samples: samples)
        }
    }

    private func bufferAndDetectAutoLIDLocked(channel: MeetingChannel, samples: [Float]) {
        let rms = Self.computeRMS(samples)
        let isSpeech = rms >= AutoLIDChannelBuffer.rmsThreshold
        let nowRel = max(0, ProcessInfo.processInfo.systemUptime - startedUptime - pausedAccumulatedSec)

        if channel == .me {
            if !meLIDBuffer.speechStarted {
                if isSpeech {
                    meLIDBuffer.speechStarted = true
                    let preRollTrimmed: [Float]
                    if meLIDBuffer.preRoll.count > AutoLIDChannelBuffer.maxPreRollSamples {
                        preRollTrimmed = Array(meLIDBuffer.preRoll.suffix(AutoLIDChannelBuffer.maxPreRollSamples))
                    } else {
                        preRollTrimmed = meLIDBuffer.preRoll
                    }
                    meLIDBuffer.preRoll.removeAll(keepingCapacity: false)
                    meLIDBuffer.speechBuffer = preRollTrimmed + samples
                    meLIDBuffer.speechSamplesCount = samples.count
                    meLIDBuffer.bufferStartSec = max(0, nowRel - Double(meLIDBuffer.speechBuffer.count) / 16_000.0)
                } else {
                    meLIDBuffer.preRoll.append(contentsOf: samples)
                    if meLIDBuffer.preRoll.count > AutoLIDChannelBuffer.maxPreRollSamples {
                        meLIDBuffer.preRoll.removeFirst(meLIDBuffer.preRoll.count - AutoLIDChannelBuffer.maxPreRollSamples)
                    }
                    return
                }
            } else {
                meLIDBuffer.speechBuffer.append(contentsOf: samples)
                if isSpeech {
                    meLIDBuffer.speechSamplesCount += samples.count
                }
            }

            if meLIDBuffer.speechSamplesCount >= AutoLIDChannelBuffer.targetSpeechSamples
                || meLIDBuffer.speechBuffer.count >= AutoLIDChannelBuffer.maxBufferedSamples {
                initializeAutoLIDSessionLocked(channel: .me, forceFallback: false)
            }
        } else {
            if !remoteLIDBuffer.speechStarted {
                if isSpeech {
                    remoteLIDBuffer.speechStarted = true
                    let preRollTrimmed: [Float]
                    if remoteLIDBuffer.preRoll.count > AutoLIDChannelBuffer.maxPreRollSamples {
                        preRollTrimmed = Array(remoteLIDBuffer.preRoll.suffix(AutoLIDChannelBuffer.maxPreRollSamples))
                    } else {
                        preRollTrimmed = remoteLIDBuffer.preRoll
                    }
                    remoteLIDBuffer.preRoll.removeAll(keepingCapacity: false)
                    remoteLIDBuffer.speechBuffer = preRollTrimmed + samples
                    remoteLIDBuffer.speechSamplesCount = samples.count
                    remoteLIDBuffer.bufferStartSec = max(0, nowRel - Double(remoteLIDBuffer.speechBuffer.count) / 16_000.0)
                } else {
                    remoteLIDBuffer.preRoll.append(contentsOf: samples)
                    if remoteLIDBuffer.preRoll.count > AutoLIDChannelBuffer.maxPreRollSamples {
                        remoteLIDBuffer.preRoll.removeFirst(remoteLIDBuffer.preRoll.count - AutoLIDChannelBuffer.maxPreRollSamples)
                    }
                    return
                }
            } else {
                remoteLIDBuffer.speechBuffer.append(contentsOf: samples)
                if isSpeech {
                    remoteLIDBuffer.speechSamplesCount += samples.count
                }
            }

            if remoteLIDBuffer.speechSamplesCount >= AutoLIDChannelBuffer.targetSpeechSamples
                || remoteLIDBuffer.speechBuffer.count >= AutoLIDChannelBuffer.maxBufferedSamples {
                initializeAutoLIDSessionLocked(channel: .remote, forceFallback: false)
            }
        }
    }

    private func initializeAutoLIDSessionLocked(channel: MeetingChannel, forceFallback: Bool) {
        guard let engine = activeEngine else { return }

        let bufferedSamples: [Float]
        let startOffset: Double
        if channel == .me {
            bufferedSamples = meLIDBuffer.speechBuffer
            startOffset = meLIDBuffer.bufferStartSec
            meLIDBuffer.reset()
        } else {
            bufferedSamples = remoteLIDBuffer.speechBuffer
            startOffset = remoteLIDBuffer.bufferStartSec
            remoteLIDBuffer.reset()
        }
        guard !bufferedSamples.isEmpty else { return }

        stateLock.lock()
        let fallback = sharedDetectedLanguage ?? autoLIDFallbackLanguage
        stateLock.unlock()

        let resolvedLang: String
        if forceFallback {
            resolvedLang = engine.languages.contains(fallback) ? fallback : (engine.languages.first ?? fallback)
        } else {
            resolvedLang = Self.resolveAutoLanguage(
                samples: bufferedSamples,
                detector: { engine.detectLanguage(samples: $0)?.language },
                supportedLanguages: engine.languages,
                fallback: fallback
            )
            stateLock.lock()
            if sharedDetectedLanguage == nil {
                sharedDetectedLanguage = resolvedLang
            }
            stateLock.unlock()
        }

        guard let newSession = try? engine.makeSession(language: resolvedLang, beam: 4, lowCPU: false) else {
            return
        }
        if !activeContextPhrases.isEmpty {
            newSession.setContextPhrases(activeContextPhrases, score: 1.45)
        }

        if channel == .me {
            meSessionOffsetSec = startOffset
            meSession = newSession
        } else {
            remoteSessionOffsetSec = startOffset
            remoteSession = newSession
        }

        // Replay the buffered opening audio in 320 ms chunks so zero opening words are lost
        let chunkSize = 5_120
        var offset = 0
        while offset < bufferedSamples.count {
            let end = min(offset + chunkSize, bufferedSamples.count)
            let chunk = Array(bufferedSamples[offset..<end])
            pushSamples(channel: channel, session: newSession, samples: chunk)
            offset = end
        }
    }

    private func flushChannelOnStopLocked(channel: MeetingChannel) {
        if channel == .me {
            if meSession == nil && autoLIDEnabled && !meLIDBuffer.speechBuffer.isEmpty {
                initializeAutoLIDSessionLocked(channel: .me, forceFallback: true)
            }
            if let sess = meSession {
                let update = sess.finish()
                drainCommitted(channel: .me, update: update)
                meSession = nil
            }
            meLIDBuffer.reset()
        } else {
            if remoteSession == nil && autoLIDEnabled && !remoteLIDBuffer.speechBuffer.isEmpty {
                initializeAutoLIDSessionLocked(channel: .remote, forceFallback: true)
            }
            if let sess = remoteSession {
                let update = sess.finish()
                drainCommitted(channel: .remote, update: update)
                remoteSession = nil
            }
            remoteLIDBuffer.reset()
        }
    }

    private func pushSamples(channel: MeetingChannel, session: TinyASRSession, samples: [Float]) {
        if channel == .remote {
            remoteAudioBuffer.append(contentsOf: samples)
            if remoteAudioBuffer.count > maxRemoteRingSamples {
                let drop = remoteAudioBuffer.count - maxRemoteRingSamples
                remoteAudioBuffer.removeFirst(drop)
                remoteAudioBaseSample += drop
            }
        }
        let update = session.push(samples: samples)
        drainCommitted(channel: channel, update: update)
        onPartialText?(channel, update.partialText)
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
        let nowRel = max(0, ProcessInfo.processInfo.systemUptime - startedUptime - pausedAccumulatedSec)
        let sessionOffset = channel == .me ? meSessionOffsetSec : remoteSessionOffsetSec
        let rawStart = newWords.first?.start
        let rawEnd = newWords.last?.end
        let startSec = rawStart.map { $0 + sessionOffset } ?? max(0, nowRel - 1.0)
        let endSec = rawEnd.map { $0 + sessionOffset } ?? nowRel

        var clusterId = "me"
        var speakerLabel = channel.defaultSpeakerLabel
        var profileId: Int64? = nil
        var embedding: [Float]? = nil

        if channel == .remote {
            echoDeduplicator.recordRemote(text: corrected.text, startSec: startSec, endSec: endSec)

            if let embedder = speakerEmbedder,
               let clip = sliceRemoteAudio(startSec: rawStart ?? max(0, startSec - sessionOffset),
                                           endSec: rawEnd ?? max(0, endSec - sessionOffset)) {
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

    private static func computeRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        return rms
    }

    private static func extractSpeechWindowForLID(samples: [Float], maxSamples: Int) -> [Float] {
        guard !samples.isEmpty else { return [] }
        let frameSize = 320 // 20 ms @ 16 kHz
        let totalFrames = samples.count / frameSize
        guard totalFrames > 0 else { return Array(samples.prefix(maxSamples)) }

        var speech: [Float] = []
        speech.reserveCapacity(min(samples.count, maxSamples))

        for f in 0..<totalFrames {
            let start = f * frameSize
            let end = start + frameSize
            var rms: Float = 0
            samples.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    vDSP_rmsqv(base.advanced(by: start), 1, &rms, vDSP_Length(frameSize))
                }
            }
            if rms >= AutoLIDChannelBuffer.rmsThreshold {
                speech.append(contentsOf: samples[start..<end])
                if speech.count >= maxSamples {
                    break
                }
            }
        }

        return speech.count >= 4_800 ? speech : Array(samples.prefix(maxSamples))
    }
}
