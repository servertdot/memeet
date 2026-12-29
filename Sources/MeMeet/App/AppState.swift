import Foundation
import SwiftUI
import AppKit
import UniformTypeIdentifiers
@preconcurrency import AVFoundation
import MeMeetCore

/// Owns the serial ASR queue and active streaming session state outside `@MainActor`,
/// preventing data races between audio callbacks and UI state.
final class ASRSessionWorker: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.memeet.asr", qos: .userInteractive)

    private var engine: TinyASREngine?
    private var speakerEmbedder: SpeakerEmbedder?
    private var semanticEmbedder: SemanticEmbedder?
    private var intentRouter: LocalIntentRouter?
    private var session: TinyASRSession?
    private var autoLangBuffer: [Float] = []
    private var recordAudioBuffer: [Float] = []
    private var shouldRecordAudio: Bool = false
    private var maxRecordAudioSamples: Int = 0
    private var bufferOnlyMode: Bool = false
    private var contextPhrases: [String] = []
    private var contextSnapshot = SmartContextSnapshot()
    private var activeLanguage: String = "ru"
    private var generation: UInt64 = 0
    private var cancelling = false
    private var isLiveSession = false
    private var liveAutoSpeechDetected = false

    func setEngine(_ engine: TinyASREngine) {
        queue.async {
            self.engine = engine
        }
    }

    func currentEngine() -> TinyASREngine? {
        queue.sync { self.engine }
    }

    func currentEmbedder() -> SpeakerEmbedder? {
        queue.sync { self.speakerEmbedder }
    }

    func currentSemanticEmbedder() -> SemanticEmbedder? {
        queue.sync { self.semanticEmbedder }
    }

    func currentIntentRouter() -> LocalIntentRouter? {
        queue.sync { self.intentRouter }
    }

    func loadModels(
        asrFile: String = "en-ru-uk.tzf",
        completion: @escaping @Sendable (Result<(TinyASREngine, String, Bool, Bool), Error>) -> Void
    ) {
        queue.async {
            let trimmedFile = asrFile.trimmingCharacters(in: .whitespacesAndNewlines)
            let requestedFile = trimmedFile.isEmpty ? "en-ru-uk.tzf" : trimmedFile
            guard let paths = ModelManager.locateModels(asrFile: requestedFile)
                ?? (requestedFile != "en-ru-uk.tzf" ? ModelManager.locateModels(asrFile: "en-ru-uk.tzf") : nil)
            else {
                completion(.failure(TinyASRError.modelNotFound(L10n.tr(
                    "Run scripts/download-models.sh to download \(requestedFile) and silero_vad.onnx",
                    ru: "Запустите scripts/download-models.sh для загрузки \(requestedFile) и silero_vad.onnx"
                ))))
                return
            }
            do {
                let loaded = try TinyASREngine(paths: paths)
                self.engine = loaded
                self.speakerEmbedder = SpeakerEmbedder(paths: paths)
                if let semModel = paths.semanticModelPath,
                   let semTok = paths.semanticTokenizerPath,
                   let embedder = try? SemanticEmbedder(modelPath: semModel, tokenizerPath: semTok) {
                    self.semanticEmbedder = embedder
                    let router = LocalIntentRouter(embedder: embedder)
                    router.warmUp()
                    self.intentRouter = router
                } else {
                    self.semanticEmbedder = nil
                    self.intentRouter = nil
                }
                let modelFile = (paths.asrPath as NSString).lastPathComponent
                completion(.success((loaded, modelFile, self.speakerEmbedder != nil, self.semanticEmbedder != nil)))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func beginSession(
        generation: UInt64,
        languageMode: LanguageMode,
        phrases: [String],
        snapshot: SmartContextSnapshot,
        bufferOnly: Bool = false,
        captureAudioMaxSamples: Int = 0
    ) {
        queue.async {
            self.generation = generation
            self.cancelling = false
            self.isLiveSession = false
            self.liveAutoSpeechDetected = false
            self.bufferOnlyMode = bufferOnly
            self.shouldRecordAudio = bufferOnly || captureAudioMaxSamples > 0
            self.maxRecordAudioSamples = captureAudioMaxSamples
            self.recordAudioBuffer.removeAll(keepingCapacity: true)
            self.autoLangBuffer.removeAll(keepingCapacity: true)
            self.contextPhrases = phrases
            self.contextSnapshot = snapshot
            self.activeLanguage = languageMode == .auto ? "ru" : languageMode.rawValue

            if bufferOnly {
                self.session = nil
                return
            }

            guard let engine = self.engine else {
                self.session = nil
                return
            }
            if languageMode == .auto {
                self.session = nil
            } else {
                self.session = Self.createSession(
                    engine: engine,
                    language: self.activeLanguage,
                    phrases: phrases,
                    snapshot: snapshot
                )
            }
        }
    }

    func resetLiveSession(
        generation: UInt64,
        languageMode: LanguageMode,
        phrases: [String],
        snapshot: SmartContextSnapshot
    ) {
        queue.async {
            self.generation = generation
            self.cancelling = false
            self.isLiveSession = true
            self.liveAutoSpeechDetected = false
            self.bufferOnlyMode = false
            self.shouldRecordAudio = false
            self.maxRecordAudioSamples = 0
            self.recordAudioBuffer.removeAll(keepingCapacity: false)
            self.autoLangBuffer.removeAll(keepingCapacity: true)
            self.contextPhrases = phrases
            self.contextSnapshot = snapshot
            self.activeLanguage = languageMode == .auto ? "ru" : languageMode.rawValue

            guard let engine = self.engine else {
                self.session = nil
                return
            }
            if languageMode == .auto {
                self.session = nil
            } else {
                self.session = Self.createSession(
                    engine: engine,
                    language: self.activeLanguage,
                    phrases: phrases,
                    snapshot: snapshot
                )
            }
        }
    }

    func pushAudio(
        samples: [Float],
        onUpdate: @escaping @Sendable (UInt64, TranscriptUpdate) -> Void
    ) {
        queue.async {
            guard !self.cancelling else { return }
            let gen = self.generation

            if self.shouldRecordAudio, self.maxRecordAudioSamples > 0 {
                let remaining = self.maxRecordAudioSamples - self.recordAudioBuffer.count
                if remaining > 0 {
                    if samples.count <= remaining {
                        self.recordAudioBuffer.append(contentsOf: samples)
                    } else {
                        self.recordAudioBuffer.append(contentsOf: samples.prefix(remaining))
                    }
                }
            }

            if self.bufferOnlyMode {
                return
            }

            if self.session == nil, let engine = self.engine {
                if self.isLiveSession && !self.liveAutoSpeechDetected {
                    let rms = Self.computeRMS(samples)
                    if rms >= 0.006 {
                        self.liveAutoSpeechDetected = true
                        self.autoLangBuffer.append(contentsOf: samples)
                    } else {
                        // Keep a ~0.25s rolling pre-roll so silence between Live commands never triggers LID.
                        self.autoLangBuffer.append(contentsOf: samples)
                        let maxPreRoll = 4_000
                        if self.autoLangBuffer.count > maxPreRoll {
                            self.autoLangBuffer.removeFirst(self.autoLangBuffer.count - maxPreRoll)
                        }
                        return
                    }
                } else {
                    self.autoLangBuffer.append(contentsOf: samples)
                }

                let minSamplesForLID = self.isLiveSession ? 12_000 : 17_600
                if self.autoLangBuffer.count >= minSamplesForLID {
                    let candidates = Self.autoLIDCandidates(for: engine)
                    let detected = engine.detectLanguage(samples: self.autoLangBuffer, candidates: candidates)
                    let fallbackLang = candidates.first ?? engine.languages.first ?? "en"
                    let lang = detected?.language ?? fallbackLang
                    self.activeLanguage = lang
                    if let created = Self.createSession(
                        engine: engine,
                        language: lang,
                        phrases: self.contextPhrases,
                        snapshot: self.contextSnapshot
                    ) {
                        self.session = created
                        let update = created.push(samples: self.autoLangBuffer)
                        self.autoLangBuffer.removeAll()
                        onUpdate(gen, update)
                    }
                }
                return
            }

            guard let session = self.session else { return }
            let update = session.push(samples: samples)
            onUpdate(gen, update)
        }
    }

    func cancelSession(newGeneration: UInt64) {
        queue.async {
            self.cancelling = true
            self.isLiveSession = false
            self.liveAutoSpeechDetected = false
            self.bufferOnlyMode = false
            self.shouldRecordAudio = false
            self.maxRecordAudioSamples = 0
            self.generation = newGeneration
            self.session = nil
            self.autoLangBuffer.removeAll()
            self.recordAudioBuffer.removeAll()
        }
    }

    private static func computeRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Float = 0
        for s in samples {
            sumSq += s * s
        }
        return sqrtf(sumSq / Float(samples.count))
    }

    private static func autoLIDCandidates(for engine: TinyASREngine) -> [String] {
        let supported = engine.languages
        if supported.isEmpty { return ["ru", "en"] }
        let preferred = ["ru", "en"].filter { supported.contains($0) }
        return preferred.isEmpty ? supported : preferred
    }

    func finishSession(
        expectedGeneration: UInt64,
        completion: @escaping @Sendable (UInt64, String, String, [Float]) -> Void
    ) {
        queue.async {
            guard self.generation == expectedGeneration else { return }
            let capturedSamples = self.recordAudioBuffer
            self.recordAudioBuffer.removeAll(keepingCapacity: false)
            self.shouldRecordAudio = false
            self.maxRecordAudioSamples = 0

            if self.bufferOnlyMode {
                self.bufferOnlyMode = false
                self.session = nil
                self.autoLangBuffer.removeAll()
                completion(expectedGeneration, "", self.activeLanguage, capturedSamples)
                return
            }

            var finalRaw = ""
            var usedLang = self.activeLanguage

            if self.session == nil, !self.autoLangBuffer.isEmpty, let engine = self.engine {
                let candidates = Self.autoLIDCandidates(for: engine)
                let detected = engine.detectLanguage(samples: self.autoLangBuffer, candidates: candidates)
                usedLang = detected?.language ?? candidates.first ?? engine.languages.first ?? "en"
                if let created = Self.createSession(
                    engine: engine,
                    language: usedLang,
                    phrases: self.contextPhrases,
                    snapshot: self.contextSnapshot
                ) {
                    _ = created.push(samples: self.autoLangBuffer)
                    finalRaw = created.finish().fullText
                }
                self.autoLangBuffer.removeAll()
            } else if let session = self.session {
                finalRaw = session.finish().fullText
                usedLang = session.language
                self.session = nil
            }

            let trimmed = finalRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            completion(expectedGeneration, trimmed, usedLang, capturedSamples)
        }
    }

    func transcribeFile(
        url: URL,
        languageMode: LanguageMode,
        completion: @escaping @Sendable (Result<(raw: String, lang: String, durationMs: Int), Error>) -> Void
    ) {
        queue.async {
            guard let engine = self.engine else {
                completion(.failure(TinyASRError.invalidState(L10n.tr(
                    "tinyasr model is not loaded yet",
                    ru: "Модель tinyasr ещё не загружена"
                ))))
                return
            }
            do {
                let samples = try Self.loadAudioFileAs16kMono(url: url)
                let lang: String
                if languageMode == .auto {
                    let candidates = Self.autoLIDCandidates(for: engine)
                    lang = engine.detectLanguage(samples: samples, candidates: candidates)?.language
                        ?? candidates.first
                        ?? engine.languages.first
                        ?? "en"
                } else {
                    lang = languageMode.rawValue
                }
                let words = try engine.transcribeBuffer(samples: samples, language: lang, beam: 4)
                let raw = ASRWord.joinWords(words)
                let durationMs = Int((Double(samples.count) / 16_000.0) * 1000.0)
                completion(.success((raw, lang, durationMs)))
            } catch {
                completion(.failure(error))
            }
        }
    }

    private static func createSession(
        engine: TinyASREngine,
        language: String,
        phrases: [String],
        snapshot: SmartContextSnapshot
    ) -> TinyASRSession? {
        let effectiveLang = engine.languages.contains(language)
            ? language
            : (engine.languages.first ?? language)
        guard let session = try? engine.makeSession(language: effectiveLang, beam: 4, lowCPU: false) else {
            return nil
        }
        if !phrases.isEmpty {
            session.setContextPhrases(phrases, score: 1.45)
        } else if !snapshot.isEmpty {
            session.setRawContext(
                title: snapshot.windowTitle.isEmpty ? snapshot.appName : snapshot.windowTitle,
                description: snapshot.nearbyText,
                caption: nil,
                score: 1.4
            )
        }
        return session
    }

    private static func loadAudioFileAs16kMono(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let inFormat = file.processingFormat
        guard let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw MicCaptureError.converterCreationFailed
        }

        let inFrames = AVAudioFrameCount(file.length)
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: inFrames) else {
            throw MicCaptureError.formatCreationFailed
        }
        try file.read(into: inBuffer)

        let ratio = 16_000.0 / inFormat.sampleRate
        let outFrames = AVAudioFrameCount(Double(inBuffer.frameLength) * ratio + 1024)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outFrames) else {
            throw MicCaptureError.formatCreationFailed
        }

        var provided = false
        var err: NSError?
        _ = converter.convert(to: outBuffer, error: &err) { _, status in
            if provided {
                status.pointee = .endOfStream
                return nil
            }
            provided = true
            status.pointee = .haveData
            return inBuffer
        }
        if let err { throw err }
        guard let data = outBuffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: Int(outBuffer.frameLength)))
    }
}

@MainActor
final class AppState: ObservableObject {
    enum EngineStatus: Equatable {
        case loading
        case ready(modelName: String, threads: UInt32, languages: [String])
        case missingModels(String)
        case error(String)
    }

    enum DictationPhase: Equatable {
        case idle
        case recording
        case finalizing
    }

    enum DictationTrigger: Equatable {
        case pushToTalk
        case handsFree
    }

    enum DictationIntent: Equatable {
        case dictate
        case voiceCommand
    }

    struct LearnedPairDisplay: Equatable, Identifiable {
        let id = UUID()
        let wrong: String
        let right: String
    }

    enum HUDToastContent: Equatable {
        case message(icon: String, text: String)
        case learned(pairs: [LearnedPairDisplay], terms: [String])
    }

    struct LastDictationAudioClip {
        let dictationId: Int64
        let samples: [Float]
        let rawText: String
        let language: String
        let appBundleId: String?
    }

    // MARK: - Isolated @Observable Sub-Stores (Wave 2A)

    let globalChatStore: GlobalMeetingsChatStore
    let playbackStore: MeetingPlaybackStore
    let modelAndUpdateStore: ModelAndUpdateStore
    let learningBackupStore: LearningBackupStore

    // MARK: - Navigation, Search & Global Meetings Chat

    @Published var selectedSection: SidebarSection = .meetings
    @Published var selectedSettingsTab: SettingsTab = .general
    @Published var columnVisibility: NavigationSplitViewVisibility = .all
    @Published var selectedDictationId: Int64?
    @Published var searchQuery: String = "" {
        didSet {
            refreshFTSSearchHits()
        }
    }
    @Published var ftsSearchHits: [FTSSearchHit] = []
    @Published var isSearchPopupPresented: Bool = false
    @Published var showGlobalMeetingsChat: Bool = false
    @Published var isSidebarVisible: Bool = true

    // MARK: - Onboarding

    @Published var hasCompletedOnboarding: Bool {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(hasCompletedOnboarding, forKey: "memeet.onboarding.completed")
        }
    }
    @Published var showOnboardingWindow: Bool = false

    // MARK: - Engine & Live Dictation State

    @Published var engineStatus: EngineStatus = .loading
    @Published var dictationPhase: DictationPhase = .idle {
        didSet {
            syncHUDAndCancelHotkeyState()
            hotkeyManager.isHandsFreeActive = (dictationPhase == .recording && activeDictationTrigger == .handsFree && !isLiveActionActive)
        }
    }
    @Published var activeDictationTrigger: DictationTrigger = .handsFree {
        didSet {
            hotkeyManager.isHandsFreeActive = (dictationPhase == .recording && activeDictationTrigger == .handsFree && !isLiveActionActive)
        }
    }
    @Published var activeDictationIntent: DictationIntent = .dictate
    @Published var isMicConnecting: Bool = false
    @Published var voiceCommandStatusText: String?
    @Published var voiceCommandSelectionChars: Int = 0
    @Published var voiceCommandCard: VoiceCommandResult? {
        didSet { syncHUDAndCancelHotkeyState() }
    }
    @Published var voiceCommandCardCopied: Bool = false

    // MARK: - Live Action Mode State

    @Published var liveActionPhase: LiveActionPhase = .inactive {
        didSet { syncHUDAndCancelHotkeyState() }
    }
    @Published var liveActionHistory: [LiveActionHistoryEntry] = []

    var isLiveActionActive: Bool { liveActionPhase.isActive }

    // MARK: - Voice Actions, Apple Shortcuts & MCP Stdio Servers

    @Published var availableShortcuts: [String] = []
    @Published var isRefreshingShortcuts: Bool = false
    @Published var mcpServers: [MCPServerConfig] = [] {
        didSet {
            guard !isPreviewMode else { return }
            if let data = try? JSONEncoder().encode(mcpServers) {
                UserDefaults.standard.set(data, forKey: "memeet.mcpServers")
            }
        }
    }
    @Published var discoveredMCPTools: [MCPToolDescriptor] = [] {
        didSet {
            guard !isPreviewMode else { return }
            if let data = try? JSONEncoder().encode(discoveredMCPTools) {
                UserDefaults.standard.set(data, forKey: "memeet.mcpTools")
            }
        }
    }
    @Published var mcpServerStatus: [String: String] = [:]
    @Published var isRefreshingMCPServerId: String?
    @Published var pendingVoiceAction: VoiceActionPlan? {
        didSet { syncHUDAndCancelHotkeyState() }
    }
    @Published var learnedActionAliases: [LearnedActionAlias] = []
    @Published var liveCommandLogs: [LiveCommandLogEntry] = []
    @Published var activeAgentProgress: AgentProgressState? {
        didSet { syncHUDAndCancelHotkeyState() }
    }
    @Published var isExecutingVoiceAction: Bool = false
    @Published var isSemanticRouterReady: Bool = false
    @Published var lastVoiceActionWasOffline: Bool = false
    @Published var smartFallbackRawText: String?
    @Published var smartFallbackBundleId: String?
    @Published var smartSingleHotkeyEnabled: Bool {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(smartSingleHotkeyEnabled, forKey: "memeet.smartSingleHotkey")
        }
    }

    /// Lock-free / non-Published target waveform buffer read at display VSync (up to 120 FPS)
    /// by `SmoothWaveformCanvas` without triggering SwiftUI `objectWillChange` on `AppState`.
    let waveformBuffer = WaveformSignalBuffer()
    var waveformBars: [Float] = Array(repeating: 0.04, count: 9) {
        didSet { waveformBuffer.setImmediate(waveformBars) }
    }
    @Published var liveCommittedText: String = ""
    @Published var livePartialText: String = ""
    @Published var hudToast: HUDToastContent?

    // MARK: - Data from SQLite

    @Published var dictations: [DictationRecord] = []
    @Published var dictionaryTerms: [DictionaryTerm] = []
    @Published var correctionPairs: [CorrectionPair] = []
    @Published var lastLearningBanner: String?

    // MARK: - Meetings, Audio Devices, Per-App Filter & Diarization State

    @Published var meetings: [MeetingRecord] = []
    @Published var selectedMeetingId: Int64?
    @Published var activeMeetingSegments: [MeetingSegment] = []
    @Published var liveRecordingSegments: [MeetingSegment] = []
    @Published var speakerProfiles: [SpeakerProfile] = []
    @Published var isDiarizationReady: Bool = false
    @Published var isMeetingRecording: Bool = false
    @Published var isMeetingPaused: Bool = false
    @Published var isMeetingMicMuted: Bool = false
    @Published var isMeetingSystemAudioMuted: Bool = false
    @Published var activeRecordingMeetingId: Int64?
    @Published var meetingOverlayMode: MeetingOverlayMode = .pill {
        didSet {
            if isMeetingRecording && showMeetingOverlay {
                meetingOverlayController.updateSize(for: meetingOverlayMode, animated: true)
            }
        }
    }
    @Published var liveMeetingMePartial: String = ""
    @Published var liveMeetingRemotePartial: String = ""
    @Published var liveMeetingMeLevel: Float = 0
    @Published var liveMeetingRemoteLevel: Float = 0
    @Published var meetingElapsedSeconds: Int = 0
    @Published var systemAudioActive: Bool = false
    @Published var systemAudioWarning: String?
    @Published var preMeetingContextHint: String = ""

    @Published var availableInputDevices: [AudioInputDevice] = []
    @Published var selectedMicUID: String {
        didSet {
            micCapture.preferredDeviceUID = selectedMicUID.isEmpty ? nil : selectedMicUID
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(selectedMicUID, forKey: "memeet.audio.selectedMicUID")
        }
    }
    @Published var runningAppsForAudioFilter: [RunningAudioApp] = []
    @Published var systemAudioFilterEnabled: Bool {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(systemAudioFilterEnabled, forKey: "memeet.audio.appFilterEnabled")
        }
    }
    @Published var systemAudioTargetBundleIds: Set<String> {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(Array(systemAudioTargetBundleIds), forKey: "memeet.audio.targetBundleIds")
        }
    }
    @Published var saveMeetingAudioEnabled: Bool {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(saveMeetingAudioEnabled, forKey: "memeet.meetings.saveAudio")
        }
    }
    @Published var isRetranscribingMeeting: Bool = false

    // MARK: - Pleasant Tactile Micro-Earcons (NO TTS)

    @Published var earconsEnabled: Bool {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(earconsEnabled, forKey: "memeet.audio.earconsEnabled")
        }
    }
    @Published var earconVolume: Float {
        didSet {
            guard !isPreviewMode else { return }
            let clamped = max(0.0, min(1.0, earconVolume))
            UserDefaults.standard.set(clamped, forKey: "memeet.audio.earconVolume")
        }
    }

    // MARK: - Vision Fallback (Opt-in)

    @Published var visionFallbackEnabled: Bool {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(visionFallbackEnabled, forKey: "memeet.vision.fallbackEnabled")
        }
    }
    @Published var screenRecordingGranted: Bool = false

    // MARK: - Offline & Hybrid LLM + Streaming State

    @Published var llmConfig: LLMConfiguration {
        didSet {
            guard !isPreviewMode else { return }
            if let data = try? JSONEncoder().encode(llmConfig) {
                UserDefaults.standard.set(data, forKey: "memeet.llmConfig")
            }
            if oldValue.cloudProvider != llmConfig.cloudProvider {
                cloudAPIKey = KeychainStore.loadAPIKey(for: llmConfig.cloudProvider)
            }
        }
    }
    @Published var cloudAPIKey: String = "" {
        didSet {
            guard !isPreviewMode else { return }
            KeychainStore.saveAPIKey(cloudAPIKey, for: llmConfig.cloudProvider)
        }
    }
    @Published var isGeneratingSummary: Bool = false
    @Published var streamingMeetingSummaryText: String = ""
    @Published var summaryError: String?
    @Published var activeMeetingChatThreads: [MeetingChatThread] = []
    @Published var selectedChatThreadId: Int64?
    @Published var activeChatMessages: [MeetingChatMessage] = []
    @Published var lastChatUsageByThread: [Int64: LLMUsageStats] = [:]
    @Published var isSendingChatMessage: Bool = false
    @Published var streamingMeetingChatText: String = ""
    @Published var chatError: String?
    @Published var llmConnectionStatus: String?
    @Published var llmConnectionSucceeded: Bool = false
    @Published var isTestingLLMConnection: Bool = false

    // MARK: - Permissions

    @Published var hasMicPermission: Bool = false
    @Published var hasAccessibilityPermission: Bool = false

    // MARK: - Persisted User Preferences

    @Published var appLanguage: AppLanguage {
        didSet { L10n.language = appLanguage }
    }
    @Published var languageMode: LanguageMode {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(languageMode.rawValue, forKey: "memeet.languageMode")
        }
    }
    @Published var pushToTalkHotkey: HotkeyBinding? {
        didSet {
            guard !isPreviewMode else { return }
            Self.saveHotkey(pushToTalkHotkey, key: "memeet.hotkey.pushToTalk")
            hotkeyManager.pushToTalkBinding = pushToTalkHotkey
        }
    }
    @Published var toggleHotkey: HotkeyBinding? {
        didSet {
            guard !isPreviewMode else { return }
            Self.saveHotkey(toggleHotkey, key: "memeet.hotkey.toggle")
            hotkeyManager.toggleBinding = toggleHotkey
        }
    }
    @Published var voiceCommandHotkey: HotkeyBinding? {
        didSet {
            guard !isPreviewMode else { return }
            Self.saveHotkey(voiceCommandHotkey, key: "memeet.hotkey.voiceCommand")
            hotkeyManager.voiceCommandBinding = voiceCommandHotkey
        }
    }
    @Published var liveActionHotkey: HotkeyBinding? {
        didSet {
            guard !isPreviewMode else { return }
            Self.saveHotkey(liveActionHotkey, key: "memeet.hotkey.liveAction")
            hotkeyManager.liveActionBinding = liveActionHotkey
        }
    }
    @Published var liveActionInactivityMinutes: Int {
        didSet {
            let clamped = max(0, liveActionInactivityMinutes)
            if !isPreviewMode {
                UserDefaults.standard.set(clamped, forKey: "memeet.liveAction.inactivityMinutes")
            }
            if let controller = liveActionController {
                var cfg = controller.configuration
                cfg.inactivityTimeoutSeconds = Double(clamped * 60)
                controller.updateConfiguration(cfg)
            }
        }
    }
    @Published var liveActionSoundCuesEnabled: Bool {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(liveActionSoundCuesEnabled, forKey: "memeet.liveAction.soundCues")
        }
    }
    @Published var liveActionDuckVolumePercent: Double {
        didSet {
            let clamped = max(0.0, min(100.0, liveActionDuckVolumePercent))
            if !isPreviewMode {
                UserDefaults.standard.set(clamped, forKey: "memeet.liveAction.duckVolumePercent")
            }
            if isLiveActionActive {
                if clamped < 99.5 {
                    volumeDucker.updateDuckLevel(to: Float(clamped / 100.0))
                } else {
                    volumeDucker.restore()
                }
            }
        }
    }
    @Published var liveActionEchoCancellationMode: LiveEchoCancellationMode {
        didSet {
            if !isPreviewMode {
                UserDefaults.standard.set(liveActionEchoCancellationMode.rawValue, forKey: "memeet.liveAction.echoCancellationMode")
            }
            if isLiveActionActive {
                refreshLiveEchoCancellation()
            }
        }
    }
    @Published var isLiveEchoCancellationActive: Bool = false
    @Published var cancelHotkey: HotkeyBinding? {
        didSet {
            guard !isPreviewMode else { return }
            Self.saveHotkey(cancelHotkey, key: "memeet.hotkey.cancel")
            hotkeyManager.cancelBinding = cancelHotkey
        }
    }
    @Published var isRecordingShortcut: Bool = false {
        didSet { hotkeyManager.isSuspended = isRecordingShortcut }
    }
    @Published var smartContextEnabled: Bool {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(smartContextEnabled, forKey: "memeet.smartContext")
        }
    }
    @Published var autoLearnEnabled: Bool {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(autoLearnEnabled, forKey: "memeet.autoLearn")
        }
    }
    @Published var autoPasteEnabled: Bool {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(autoPasteEnabled, forKey: "memeet.autoPaste")
        }
    }
    @Published var showLiveCaptionAboveHUD: Bool {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(showLiveCaptionAboveHUD, forKey: "memeet.showLiveCaption")
        }
    }
    @Published var dictationDuckVolumePercent: Double {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(dictationDuckVolumePercent, forKey: "memeet.duckVolumePercent")
        }
    }
    @Published var showMeetingOverlay: Bool {
        didSet {
            if !isPreviewMode {
                UserDefaults.standard.set(showMeetingOverlay, forKey: "memeet.showMeetingOverlay")
            }
            if isMeetingRecording {
                if showMeetingOverlay {
                    meetingOverlayController.show()
                } else {
                    meetingOverlayController.hide()
                }
            }
        }
    }

    // MARK: - Internal Services & Cross-Extension State

    let isPreviewMode: Bool
    let asrWorker = ASRSessionWorker()
    let database: MeMeetDatabase?
    let micCapture = MicCapture()
    let hotkeyManager = GlobalHotkeyManager()
    let editWatcher = EditWatcher()
    let meetingRecorder = MeetingRecorder()
    let volumeDucker = SystemVolumeDucker()
    let llmService = LLMService()
    let liveSystemTap = SystemAudioTap()
    let liveEchoCanceller = AcousticEchoCanceller()
    let outputRouteDetector = AudioOutputRouteDetector()

    var activeContextSnapshot = SmartContextSnapshot()
    var activeUIInspectionSnapshot: UIInspectionSnapshot?
    var activeAgentRunner: MultiStepAgentRunner?
    var activeAgentTask: Task<Void, Never>?
    var liveActionController: LiveActionController?
    var liveTickTimer: Timer?
    var activeLiveCommandTask: Task<Void, Never>?
    var activeLiveCommandGeneration: UInt64 = 0
    var liveControllerToken: UInt64 = 0
    var pendingLiveCommandText: String = ""
    var isTearingDownLiveMode: Bool = false
    var liveCmdLastRaw: String = ""
    var liveCmdLastLayer: String = "action"
    var liveCmdLastStartedAt: TimeInterval = 0
    var liveCmdLastUsage: LLMUsageStats? = nil

    var activeContextPhrasesCount: Int = 0
    var activeDictationContextPhrases: [String] = []
    var activeDictationUsesWhisperHTTP: Bool = false
    var recordingStartedAt: Date?
    var lastDictationAudioClip: LastDictationAudioClip?

    var meetingStartedAt: Date?
    var activeRecordingAudioURL: URL?
    var meetingTimer: Timer?
    var meetingSummaryTask: Task<Void, Never>?
    var meetingSummaryStreamToken: UUID?
    var meetingChatTask: Task<Void, Never>?
    var meetingChatStreamToken: UUID?

    var selectionPollTimer: Timer?
    var activeSessionGeneration: UInt64 = 0

    let hudController = FloatingHUDController()
    let meetingOverlayController = MeetingOverlayController()
    var permissionTimer: Timer?
    var micConnectingGraceWorkItem: DispatchWorkItem?
    var micConnectingTimeoutWorkItem: DispatchWorkItem?
    var micHasReceivedAudioInCurrentSession: Bool = false
    var pendingMicReadyCue: EarconCue?
    var pendingMicReadyDuckVolume: Float?
    var toastDismissWorkItem: DispatchWorkItem?

    static let liveLogQueue = DispatchQueue(label: "com.memeet.livelog", qos: .utility)

    // MARK: - Init

    init(previewMode: Bool = false) {
        self.isPreviewMode = previewMode
        let ud = UserDefaults.standard

        if previewMode {
            L10n.language = .english
            self.appLanguage = .english
        } else {
            self.appLanguage = L10n.language
        }

        self.languageMode = LanguageMode(rawValue: ud.string(forKey: "memeet.languageMode") ?? "") ?? .auto
        self.pushToTalkHotkey = Self.loadHotkey(key: "memeet.hotkey.pushToTalk", fallback: .defaultPushToTalk)
        self.toggleHotkey = Self.loadHotkey(key: "memeet.hotkey.toggle", fallback: .defaultToggle)
        self.voiceCommandHotkey = Self.loadHotkey(key: "memeet.hotkey.voiceCommand", fallback: .defaultVoiceCommand)
        self.liveActionHotkey = Self.loadHotkey(key: "memeet.hotkey.liveAction", fallback: .defaultLiveAction)
        if ud.object(forKey: "memeet.liveAction.inactivityMinutes") != nil {
            self.liveActionInactivityMinutes = max(0, ud.integer(forKey: "memeet.liveAction.inactivityMinutes"))
        } else {
            self.liveActionInactivityMinutes = 4
        }
        self.liveActionSoundCuesEnabled = ud.object(forKey: "memeet.liveAction.soundCues") as? Bool ?? true
        self.liveActionDuckVolumePercent = ud.object(forKey: "memeet.liveAction.duckVolumePercent") as? Double ?? 100.0
        self.liveActionEchoCancellationMode = LiveEchoCancellationMode(
            rawValue: ud.string(forKey: "memeet.liveAction.echoCancellationMode") ?? ""
        ) ?? .autoSpeakers
        self.cancelHotkey = Self.loadHotkey(key: "memeet.hotkey.cancel", fallback: .defaultCancel)
        self.smartContextEnabled = ud.object(forKey: "memeet.smartContext") as? Bool ?? true
        self.autoLearnEnabled = ud.object(forKey: "memeet.autoLearn") as? Bool ?? true
        self.autoPasteEnabled = ud.object(forKey: "memeet.autoPaste") as? Bool ?? true
        self.smartSingleHotkeyEnabled = ud.object(forKey: "memeet.smartSingleHotkey") as? Bool ?? false
        self.showLiveCaptionAboveHUD = ud.object(forKey: "memeet.showLiveCaption") as? Bool ?? true
        self.dictationDuckVolumePercent = ud.object(forKey: "memeet.duckVolumePercent") as? Double ?? 5.0
        self.showMeetingOverlay = ud.object(forKey: "memeet.showMeetingOverlay") as? Bool ?? true

        // Contract 2B persisted preferences
        self.selectedMicUID = previewMode ? "" : (ud.string(forKey: "memeet.audio.selectedMicUID") ?? "")
        self.systemAudioFilterEnabled = previewMode ? false : (ud.object(forKey: "memeet.audio.appFilterEnabled") as? Bool ?? false)
        self.systemAudioTargetBundleIds = previewMode ? [] : Set(ud.stringArray(forKey: "memeet.audio.targetBundleIds") ?? [])
        self.saveMeetingAudioEnabled = previewMode ? true : (ud.object(forKey: "memeet.meetings.saveAudio") as? Bool ?? true)
        self.earconsEnabled = previewMode ? true : (ud.object(forKey: "memeet.audio.earconsEnabled") as? Bool ?? true)
        if !previewMode, let savedVol = ud.object(forKey: "memeet.audio.earconVolume") as? NSNumber {
            self.earconVolume = max(0.0, min(1.0, savedVol.floatValue))
        } else {
            self.earconVolume = EarconEngine.defaultVolume
        }
        self.visionFallbackEnabled = previewMode ? false : (ud.object(forKey: "memeet.vision.fallbackEnabled") as? Bool ?? false)
        self.hasCompletedOnboarding = previewMode ? true : (ud.object(forKey: "memeet.onboarding.completed") as? Bool ?? false)

        let loadedLLM: LLMConfiguration
        if let data = ud.data(forKey: "memeet.llmConfig"),
           let decoded = try? JSONDecoder().decode(LLMConfiguration.self, from: data) {
            loadedLLM = decoded
        } else {
            loadedLLM = LLMConfiguration()
        }
        self.llmConfig = loadedLLM

        let db: MeMeetDatabase? = previewMode ? nil : (try? MeMeetDatabase())
        self.database = db

        // Initialize the 4 isolated @Observable sub-stores
        self.globalChatStore = GlobalMeetingsChatStore(database: db, llmService: llmService)
        self.playbackStore = MeetingPlaybackStore()
        self.modelAndUpdateStore = ModelAndUpdateStore(previewMode: previewMode)
        self.learningBackupStore = LearningBackupStore(database: db, previewMode: previewMode)

        if previewMode {
            populatePreviewState()
            return
        }

        self.cloudAPIKey = KeychainStore.loadAPIKey(for: loadedLLM.cloudProvider)
        self.micCapture.preferredDeviceUID = selectedMicUID.isEmpty ? nil : selectedMicUID

        if let data = ud.data(forKey: "memeet.mcpServers"),
           let decoded = try? JSONDecoder().decode([MCPServerConfig].self, from: data) {
            self.mcpServers = decoded
        }
        if let data = ud.data(forKey: "memeet.mcpTools"),
           let decoded = try? JSONDecoder().decode([MCPToolDescriptor].self, from: data) {
            self.discoveredMCPTools = decoded
        }

        self.globalChatStore.configure(database: db)
        self.learningBackupStore.configure(database: db)
        self.modelAndUpdateStore.onActiveModelOrBackendChanged = { [weak self] in
            self?.loadEngineAsync()
        }

        refreshPermissions()
        refreshAudioDevicesAndApps()
        reloadData()
        configureCallbacks()
        loadEngineAsync()
        refreshInstalledShortcuts()

        // First-launch onboarding when core permissions are not yet granted
        if !hasCompletedOnboarding && (!hasMicPermission || !hasAccessibilityPermission) {
            showOnboardingWindow = true
        }

        // Silent background GitHub Release update check after short startup delay
        if modelAndUpdateStore.autoCheckUpdatesOnLaunch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.modelAndUpdateStore.checkForUpdates(silentIfUpToDate: true)
            }
        }

        permissionTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPermissions()
            }
        }

        let ducker = volumeDucker
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            ducker.restore()
        }
    }

    private func populatePreviewState() {
        self.hasMicPermission = true
        self.hasAccessibilityPermission = true
        self.screenRecordingGranted = true
        self.engineStatus = .ready(modelName: "en-ru-uk.tzf", threads: 8, languages: ["en", "ru", "uk"])
        self.availableInputDevices = [
            AudioInputDevice(id: 1, uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", isDefault: true),
            AudioInputDevice(id: 2, uid: "AirPodsProInput", name: "AirPods Pro", isDefault: false)
        ]
        self.runningAppsForAudioFilter = [
            RunningAudioApp(pid: 101, bundleId: "us.zoom.xos", name: "Zoom", isLikelyMeetingApp: true),
            RunningAudioApp(pid: 102, bundleId: "com.google.Chrome", name: "Google Chrome", isLikelyMeetingApp: true),
            RunningAudioApp(pid: 103, bundleId: "com.tinyspeck.slackmacgap", name: "Slack", isLikelyMeetingApp: true)
        ]

        let now = Date()
        self.dictations = [
            DictationRecord(
                id: 1,
                title: "Dictation 18:10",
                rawText: "Check this out, the Telegram team released Tiny ASR. I also use Granola and it gradually learns my vocabulary.",
                finalText: "Check this out, the Telegram team released TinyASR. I also use Granola and it gradually learns my vocabulary.",
                appName: "Telegram",
                appBundleId: "ru.keepcoder.Telegram",
                language: "en",
                durationMs: 14_200,
                contextPhrasesCount: 18,
                appliedCorrectionsCount: 2,
                createdAt: now
            ),
            DictationRecord(
                id: 2,
                title: "Dictation 17:42",
                rawText: "Next up, let's wire native Core Audio Process Tap so we separate microphone and system audio with zero virtual drivers.",
                finalText: "Next up, let's wire native Core Audio Process Tap so we separate microphone and system audio with zero virtual drivers.",
                appName: "Cursor",
                appBundleId: "com.todesktop.230313mzl4w4u92",
                language: "en",
                durationMs: 9_600,
                contextPhrasesCount: 14,
                appliedCorrectionsCount: 0,
                createdAt: now.addingTimeInterval(-1700)
            ),
            DictationRecord(
                id: 3,
                title: "Dictation 15:20",
                rawText: "Let's test English streaming with beam search and Aho-Corasick context biasing on Apple Silicon.",
                finalText: "Let's test English streaming with beam search and Aho-Corasick context biasing on Apple Silicon.",
                appName: "Notes",
                appBundleId: "com.apple.Notes",
                language: "en",
                durationMs: 6_800,
                contextPhrasesCount: 9,
                appliedCorrectionsCount: 0,
                createdAt: now.addingTimeInterval(-86_400)
            )
        ]
        self.selectedDictationId = 1
        self.meetings = [
            MeetingRecord(
                id: 1,
                title: "Product Sync · TinyASR",
                startedAt: now.addingTimeInterval(-1800),
                endedAt: now.addingTimeInterval(-320),
                language: "en",
                contextHint: "Alex, Sam, MeMeet, Core Audio Process Tap, Ollama",
                summaryMarkdown: """
                Tested dual-channel meeting recording via Core Audio Process Tap and on-device speaker diarization with CoreML WeSpeaker. All utterances separated cleanly between Me, Alex, and Speaker 2.

                ## Key Decisions
                - Use native **Core Audio Process Tap** without installing BlackHole or requesting Screen Recording permission.
                - Store 256-dim voiceprints in local SQLite for automatic speaker recognition on future calls.

                ## Action Items
                - [ ] **Me:** Rename "Speaker 2" to "Sam" and click "Remember voice".
                - [ ] **Alex:** Verify recognition quality in a noisy room with AirPods.

                ## Details & Context
                - Average `tinyasr` INT4 latency on Apple Silicon stays under `40 ms`.
                """,
                status: .completed,
                durationMs: 1_480_000,
                segmentCount: 4,
                previewText: "Hey! Let's test dual-channel recording and diarization in MeMeet...",
                audioPath: "/preview/meeting_1.m4a"
            ),
            MeetingRecord(
                id: 2,
                title: "Design Review 14:00",
                startedAt: now.addingTimeInterval(-86_400),
                endedAt: now.addingTimeInterval(-84_600),
                language: "en",
                contextHint: "UI, NavigationSplitView, HUD",
                summaryMarkdown: "",
                status: .completed,
                durationMs: 1_800_000,
                segmentCount: 2,
                previewText: "Refined the compact header and separated Push-to-Talk and Hands-Free hotkeys."
            )
        ]
        self.selectedMeetingId = 1
        self.isDiarizationReady = true
        self.speakerProfiles = [
            SpeakerProfile(id: 1, name: "Alex", centroid: [Float](repeating: 0.06, count: 256), sampleCount: 12, notes: "Product / Tech Lead"),
            SpeakerProfile(id: 2, name: "Sam", centroid: [Float](repeating: -0.06, count: 256), sampleCount: 7, notes: "macOS / Audio")
        ]
        self.activeMeetingSegments = [
            MeetingSegment(id: 1, meetingId: 1, channel: .me, speakerClusterId: "me", speakerLabel: "Me", startSec: 3.2, endSec: 9.8, rawText: "Hey! Let's test dual-channel recording and speaker diarization in MeMeet."),
            MeetingSegment(id: 2, meetingId: 1, channel: .remote, speakerClusterId: "profile_1", speakerProfileId: 1, speakerLabel: "Alex", startSec: 10.4, endSec: 18.9, rawText: "Sounds crystal clear! Love that system audio is captured via Core Audio Process Tap without BlackHole."),
            MeetingSegment(id: 3, meetingId: 1, channel: .remote, speakerClusterId: "spk_2", speakerLabel: "Speaker 2", startSec: 19.6, endSec: 27.1, rawText: "I just joined second — check if WeSpeaker highlights me in a separate color and lets you save my voice."),
            MeetingSegment(id: 4, meetingId: 1, channel: .me, speakerClusterId: "me", speakerLabel: "Me", startSec: 28.0, endSec: 35.4, rawText: "Yep, everything split cleanly! I'll click \"Speaker 2\", label it \"Sam\", and save the voice profile.")
        ]
        let previewThread = MeetingChatThread(
            id: 1,
            meetingId: 1,
            title: "What are the action items?",
            createdAt: now.addingTimeInterval(-120),
            updatedAt: now.addingTimeInterval(-60)
        )
        self.activeMeetingChatThreads = [previewThread]
        self.selectedChatThreadId = previewThread.id
        self.activeChatMessages = [
            MeetingChatMessage(
                id: 1,
                meetingId: 1,
                threadId: previewThread.id,
                role: .user,
                text: "What are the action items and key technical decisions from this call?",
                createdAt: now.addingTimeInterval(-110)
            ),
            MeetingChatMessage(
                id: 2,
                meetingId: 1,
                threadId: previewThread.id,
                role: .assistant,
                text: """
                Here are the main takeaways from **Product Sync · TinyASR**:

                ## Key Decisions
                - Capture remote audio natively with **Core Audio Process Tap** (no BlackHole driver or Screen Recording permission).
                - Save 256-dim **WeSpeaker** voiceprints locally in SQLite so returning colleagues are recognized automatically.

                ## Action Items
                - [ ] **Me** (`00:28`): Rename **Speaker 2** to **Sam** and enable *Remember voice*.
                - [ ] **Alex**: Test dictation accuracy with AirPods in a noisy room.
                """,
                createdAt: now.addingTimeInterval(-95)
            )
        ]
        self.dictionaryTerms = [
            DictionaryTerm(id: 1, phrase: "TinyASR", usageCount: 6, source: .autoEdit),
            DictionaryTerm(id: 2, phrase: "Granola", usageCount: 4, source: .autoEdit),
            DictionaryTerm(id: 3, phrase: "MeMeet", usageCount: 3, source: .manual)
        ]
        self.correctionPairs = [
            CorrectionPair(id: 1, wrongText: "Tiny ASR", rightText: "TinyASR", confirmCount: 3),
            CorrectionPair(id: 2, wrongText: "hatkeys", rightText: "hotkeys", confirmCount: 2)
        ]
        self.lastLearningBanner = "Tiny ASR → TinyASR, hatkeys → hotkeys"

        // Populate isolated sub-stores with preview data
        self.globalChatStore.populatePreviewData()
        self.playbackStore.populatePreviewData(meetingId: 1, currentTime: 14.5, duration: 1_480.0, isPlaying: false)
        self.modelAndUpdateStore.populatePreviewData()
        self.learningBackupStore.populatePreviewData()
    }

    // MARK: - Localization & Computed State

    func tr(_ en: String, ru: String) -> String {
        appLanguage == .russian ? ru : en
    }

    var isEngineReady: Bool {
        if case .ready = engineStatus { return true }
        return false
    }

    var liveDisplayText: String {
        if liveCommittedText.isEmpty { return livePartialText }
        if livePartialText.isEmpty { return liveCommittedText }
        return liveCommittedText + " " + livePartialText
    }

    var filteredDictations: [DictationRecord] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return dictations }
        return dictations.filter {
            $0.title.lowercased().contains(q) ||
            $0.displayText.lowercased().contains(q) ||
            ($0.appName?.lowercased().contains(q) ?? false)
        }
    }

    var selectedDictation: DictationRecord? {
        guard let id = selectedDictationId else { return filteredDictations.first }
        return dictations.first(where: { $0.id == id }) ?? filteredDictations.first
    }

    var filteredMeetings: [MeetingRecord] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return meetings }
        return meetings.filter {
            $0.title.lowercased().contains(q) ||
            $0.previewText.lowercased().contains(q) ||
            $0.summaryMarkdown.lowercased().contains(q) ||
            $0.contextHint.lowercased().contains(q)
        }
    }

    var selectedMeeting: MeetingRecord? {
        guard let id = selectedMeetingId else { return filteredMeetings.first }
        return meetings.first(where: { $0.id == id }) ?? filteredMeetings.first
    }

    var activeRecordingMeeting: MeetingRecord? {
        guard let id = activeRecordingMeetingId else { return nil }
        return meetings.first(where: { $0.id == id })
    }

    // MARK: - FTS5 Search & Global Navigation

    func refreshFTSSearchHits() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            ftsSearchHits = []
            return
        }
        if let database {
            ftsSearchHits = database.searchFTS(query: q, limit: 30)
            return
        }
        // Preview-mode fallback
        let lower = q.lowercased()
        var hits: [FTSSearchHit] = []
        for m in meetings where m.title.lowercased().contains(lower) || m.summaryMarkdown.lowercased().contains(lower) || m.previewText.lowercased().contains(lower) {
            hits.append(FTSSearchHit(
                kind: .meeting,
                recordId: m.id,
                parentMeetingId: m.id,
                title: m.title,
                snippet: m.previewText.isEmpty ? String(m.summaryMarkdown.prefix(120)) : m.previewText
            ))
        }
        for d in dictations where d.title.lowercased().contains(lower) || d.displayText.lowercased().contains(lower) {
            hits.append(FTSSearchHit(
                kind: .dictation,
                recordId: d.id,
                parentMeetingId: nil,
                title: d.title,
                snippet: String(d.displayText.prefix(120))
            ))
        }
        ftsSearchHits = Array(hits.prefix(30))
    }

    func openSearchPopup() {
        isSearchPopupPresented = true
        refreshFTSSearchHits()
    }

    func closeSearchPopup(clearQuery: Bool = false) {
        isSearchPopupPresented = false
        if clearQuery {
            searchQuery = ""
        }
    }

    func openSearchHit(_ hit: FTSSearchHit) {
        isSearchPopupPresented = false
        showGlobalMeetingsChat = false
        searchQuery = ""
        switch hit.kind {
        case .dictation:
            selectedSection = .dictations
            selectedDictationId = hit.recordId
        case .meeting:
            selectedSection = .meetings
            selectMeeting(id: hit.recordId)
        case .segment:
            selectedSection = .meetings
            let targetMeetingId = hit.parentMeetingId ?? hit.recordId
            selectMeeting(id: targetMeetingId)
        }
    }

    // MARK: - Audio Devices, Per-App Filter & Earcons

    func refreshAudioDevicesAndApps() {
        guard !isPreviewMode else { return }
        availableInputDevices = AudioDeviceManager.listInputDevices()
        runningAppsForAudioFilter = AudioDeviceManager.listRunningAppsForAudioFilter()
    }

    func toggleSystemAudioTargetApp(_ bundleId: String) {
        let trimmed = bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if systemAudioTargetBundleIds.contains(trimmed) {
            systemAudioTargetBundleIds.remove(trimmed)
        } else {
            systemAudioTargetBundleIds.insert(trimmed)
        }
    }

    func previewEarcon(_ cue: EarconCue) {
        EarconEngine.shared.play(cue, enabled: true, volume: earconVolume)
    }

    // MARK: - Onboarding

    func completeOnboarding() {
        hasCompletedOnboarding = true
        showOnboardingWindow = false
    }

    func reopenOnboarding() {
        showOnboardingWindow = true
    }

    // MARK: - Mic Warmup / Bluetooth HFP Connecting State

    func beginMicWarmup(startCue: EarconCue, duckVolume: Float?) {
        micConnectingGraceWorkItem?.cancel()
        micConnectingTimeoutWorkItem?.cancel()
        micHasReceivedAudioInCurrentSession = false
        pendingMicReadyCue = startCue
        pendingMicReadyDuckVolume = duckVolume

        let explicitUID = selectedMicUID.isEmpty ? nil : selectedMicUID
        let isBluetooth = AudioDeviceManager.isInputDeviceBluetooth(uid: explicitUID)

        if isBluetooth {
            // Immediately show clean connecting spinner on AirPods/Bluetooth (never flash waveform first!)
            isMicConnecting = true
        } else {
            // Built-in / USB mic starts in ~20ms; stay straight in waveform and only show spinner if stalled > 250ms
            isMicConnecting = false
            let grace = DispatchWorkItem { [weak self] in
                guard let self, !self.micHasReceivedAudioInCurrentSession else { return }
                guard self.dictationPhase == .recording || self.isLiveActionActive else { return }
                self.isMicConnecting = true
            }
            micConnectingGraceWorkItem = grace
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: grace)
        }

        // Hard safety timeout: never leave the HUD spinning forever if Bluetooth mic fails to deliver audio
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !self.micHasReceivedAudioInCurrentSession else { return }
            if self.dictationPhase == .recording {
                self.cancelDictation()
                self.showHUDToast(
                    self.tr("Microphone did not respond — check AirPods / input device", ru: "Микрофон не ответил — проверьте AirPods или устройство ввода"),
                    icon: "exclamationmark.triangle.fill"
                )
            } else if self.isLiveActionActive {
                self.stopLiveActionMode(reason: .error("Microphone timeout"))
                self.showHUDToast(
                    self.tr("Microphone did not respond — check AirPods / input device", ru: "Микрофон не ответил — проверьте AirPods или устройство ввода"),
                    icon: "exclamationmark.triangle.fill"
                )
            }
        }
        micConnectingTimeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: timeout)
    }

    func markMicAudioReady() {
        micConnectingGraceWorkItem?.cancel()
        micConnectingGraceWorkItem = nil
        micConnectingTimeoutWorkItem?.cancel()
        micConnectingTimeoutWorkItem = nil
        micHasReceivedAudioInCurrentSession = true
        if isMicConnecting {
            isMicConnecting = false
        }
        guard dictationPhase == .recording || isLiveActionActive else {
            pendingMicReadyCue = nil
            pendingMicReadyDuckVolume = nil
            return
        }
        if let cue = pendingMicReadyCue {
            pendingMicReadyCue = nil
            let shouldPlay = isLiveActionActive ? (earconsEnabled && liveActionSoundCuesEnabled) : earconsEnabled
            EarconEngine.shared.play(cue, enabled: shouldPlay, volume: earconVolume)
        }
        if let duck = pendingMicReadyDuckVolume {
            pendingMicReadyDuckVolume = nil
            volumeDucker.duck(to: duck)
        }
    }

    func cancelMicWarmup() {
        micConnectingGraceWorkItem?.cancel()
        micConnectingGraceWorkItem = nil
        micConnectingTimeoutWorkItem?.cancel()
        micConnectingTimeoutWorkItem = nil
        micHasReceivedAudioInCurrentSession = false
        pendingMicReadyCue = nil
        pendingMicReadyDuckVolume = nil
        isMicConnecting = false
    }

    // MARK: - Setup & Permissions

    func refreshPermissions() {
        hasMicPermission = MicCapture.authorizationStatus() == .authorized
        let trusted = SmartContextReader.isAccessibilityTrusted(prompt: false)
        hasAccessibilityPermission = trusted
        screenRecordingGranted = VisionScreenCapture.isScreenRecordingAuthorized()
        if trusted {
            hotkeyManager.refreshTapIfNeeded()
        }
    }

    func requestMicPermission() {
        Task {
            let granted = await MicCapture.requestAccess()
            await MainActor.run {
                self.hasMicPermission = granted
                if !granted {
                    self.openSystemSettings(pane: "Privacy_Microphone")
                }
            }
        }
    }

    func requestAccessibilityPermission() {
        _ = SmartContextReader.isAccessibilityTrusted(prompt: true)
        openSystemSettings(pane: "Privacy_Accessibility")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshPermissions()
        }
    }

    func requestScreenRecordingPermission() {
        Task {
            let sckGranted = await VisionScreenCapture.verifyScreenCaptureKitAccess()
            await MainActor.run {
                let granted = sckGranted || VisionScreenCapture.isScreenRecordingAuthorized()
                self.screenRecordingGranted = granted
                if !granted {
                    _ = VisionScreenCapture.requestScreenRecordingAccess()
                    self.openSystemSettings(pane: "Privacy_ScreenCapture")
                }
            }
        }
    }

    func openSystemSettings(pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    static func saveHotkey(_ binding: HotkeyBinding?, key: String) {
        let ud = UserDefaults.standard
        if let binding, let data = try? JSONEncoder().encode(binding) {
            ud.set(data, forKey: key)
        } else {
            ud.set(Data(), forKey: key) // explicit empty data means cleared (not unset)
        }
    }

    static func loadHotkey(key: String, fallback: HotkeyBinding?) -> HotkeyBinding? {
        let ud = UserDefaults.standard
        guard let data = ud.data(forKey: key) else {
            return fallback
        }
        if data.isEmpty { return nil }
        return (try? JSONDecoder().decode(HotkeyBinding.self, from: data)) ?? fallback
    }

    var primaryHotkeySummary: String {
        if let t = toggleHotkey { return t.displayString }
        if let p = pushToTalkHotkey { return p.displayString }
        return tr("Not set", ru: "не назначен")
    }

    var voiceCommandHotkeySummary: String {
        voiceCommandHotkey?.displayString ?? tr("Not set", ru: "не назначен")
    }

    var liveActionHotkeySummary: String {
        liveActionHotkey?.displayString ?? tr("Not set", ru: "не назначен")
    }

    // MARK: - Callbacks & Engine Loading

    func configureCallbacks() {
        hudController.attach(appState: self)
        meetingOverlayController.attach(appState: self)

        hotkeyManager.onToggle = { [weak self] in
            Task { @MainActor in self?.handleToggleShortcut() }
        }
        hotkeyManager.onPushToTalkStart = { [weak self] in
            Task { @MainActor in self?.startDictation(trigger: .pushToTalk, intent: .dictate) }
        }
        hotkeyManager.onPushToTalkStop = { [weak self] in
            Task { @MainActor in
                guard let self, self.activeDictationIntent == .dictate, self.activeDictationTrigger == .pushToTalk else { return }
                self.finishDictation()
            }
        }
        hotkeyManager.onVoiceCommandStart = { [weak self] in
            Task { @MainActor in self?.startDictation(trigger: .pushToTalk, intent: .voiceCommand) }
        }
        hotkeyManager.onVoiceCommandStop = { [weak self] in
            Task { @MainActor in
                guard let self, self.activeDictationIntent == .voiceCommand, self.activeDictationTrigger == .pushToTalk else { return }
                self.finishDictation()
            }
        }
        hotkeyManager.onVoiceCommandToggle = { [weak self] in
            Task { @MainActor in self?.handleVoiceCommandToggleShortcut() }
        }
        hotkeyManager.onLiveActionToggle = { [weak self] in
            Task { @MainActor in self?.toggleLiveActionMode() }
        }
        hotkeyManager.onHandsFreeQuickFinish = { [weak self] in
            Task { @MainActor in
                guard let self, self.dictationPhase == .recording, self.activeDictationTrigger == .handsFree else { return }
                self.finishDictation()
            }
        }
        hotkeyManager.onCancel = { [weak self] in
            Task { @MainActor in self?.handleCancelShortcut() }
        }
        hotkeyManager.configure(
            pushToTalk: pushToTalkHotkey,
            toggle: toggleHotkey,
            voiceCommand: voiceCommandHotkey,
            liveAction: liveActionHotkey,
            cancel: cancelHotkey
        )

        micCapture.onWaveformBars = { [weak self] bars in
            self?.waveformBuffer.update(bars)
        }

        micCapture.onFirstAudioBuffer = { [weak self] in
            DispatchQueue.main.async {
                self?.markMicAudioReady()
            }
        }

        let worker = asrWorker
        micCapture.onAudioChunk = { [weak self] samples in
            worker.pushAudio(samples: samples) { gen, update in
                DispatchQueue.main.async {
                    guard let self, self.activeSessionGeneration == gen else {
                        return
                    }
                    if self.isLiveActionActive {
                        switch self.liveActionPhase {
                        case .listening, .awaitingConfirmation, .holding:
                            self.liveCommittedText = update.committedText
                            self.livePartialText = update.partialText
                        case .inactive, .processing, .acting:
                            break
                        }
                        self.liveActionController?.handleTranscriptUpdate(update)
                    } else if self.dictationPhase == .recording {
                        self.liveCommittedText = update.committedText
                        self.livePartialText = update.partialText
                    }
                }
            }
        }

        editWatcher.onEditCaptured = { [weak self] dictationId, original, edited, bundleId in
            Task { @MainActor [weak self] in
                self?.handleCapturedEdit(
                    dictationId: dictationId,
                    original: original,
                    edited: edited,
                    appBundleId: bundleId,
                    source: .autoEdit
                )
            }
        }

        meetingRecorder.onCommittedSegment = { [weak self] segment in
            DispatchQueue.main.async {
                self?.handleCommittedMeetingSegment(segment)
            }
        }
        meetingRecorder.onPartialText = { [weak self] channel, partial in
            DispatchQueue.main.async {
                guard let self, self.isMeetingRecording else { return }
                switch channel {
                case .me:
                    guard !self.isMeetingPaused, !self.isMeetingMicMuted else {
                        self.liveMeetingMePartial = ""
                        return
                    }
                    self.liveMeetingMePartial = partial
                case .remote:
                    guard !self.isMeetingPaused, !self.isMeetingSystemAudioMuted else {
                        self.liveMeetingRemotePartial = ""
                        return
                    }
                    self.liveMeetingRemotePartial = partial
                }
            }
        }
        meetingRecorder.onAudioLevel = { [weak self] channel, level in
            DispatchQueue.main.async {
                guard let self, self.isMeetingRecording else { return }
                switch channel {
                case .me:
                    self.liveMeetingMeLevel = (self.isMeetingPaused || self.isMeetingMicMuted) ? 0 : level
                case .remote:
                    self.liveMeetingRemoteLevel = (self.isMeetingPaused || self.isMeetingSystemAudioMuted) ? 0 : level
                }
            }
        }
        meetingRecorder.onSystemAudioStatus = { [weak self] ok, warning in
            DispatchQueue.main.async {
                self?.systemAudioActive = ok
                self?.systemAudioWarning = warning
            }
        }

        // Safety net: never leave a synthetic mouse hold down, system tap open, or volume ducked on quit.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            _ = UIInspectorEngine.releaseActiveHold()
            MainActor.assumeIsolated {
                self?.volumeDucker.restore()
                self?.teardownLiveEchoCancellation()
            }
        }
    }

    func loadEngineAsync() {
        engineStatus = .loading
        let activeFile = modelAndUpdateStore.activeASRModelFile
        let backendKind = modelAndUpdateStore.asrBackendKind
        let whisperConfig = modelAndUpdateStore.whisperConfig

        asrWorker.loadModels(asrFile: activeFile) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.modelAndUpdateStore.refreshCatalog()
                switch result {
                case .success(let (loaded, modelFile, hasDiarization, hasSemantic)):
                    self.isDiarizationReady = hasDiarization
                    self.isSemanticRouterReady = hasSemantic
                    if backendKind == .whisperHTTP {
                        let whisperEngine = WhisperHTTPASREngine(config: whisperConfig)
                        self.engineStatus = .ready(
                            modelName: whisperEngine.displayName,
                            threads: loaded.gcdThreads,
                            languages: whisperEngine.languages
                        )
                    } else {
                        self.engineStatus = .ready(
                            modelName: modelFile,
                            threads: loaded.gcdThreads,
                            languages: loaded.languages
                        )
                    }
                    if hasSemantic {
                        self.indexRecentMeetingsInBackground()
                    }
                case .failure(let error):
                    if backendKind == .whisperHTTP {
                        let whisperEngine = WhisperHTTPASREngine(config: whisperConfig)
                        self.engineStatus = .ready(
                            modelName: whisperEngine.displayName,
                            threads: 1,
                            languages: whisperEngine.languages
                        )
                    } else if case TinyASRError.modelNotFound(let msg) = error {
                        self.engineStatus = .missingModels(msg)
                    } else {
                        self.engineStatus = .error(error.localizedDescription)
                    }
                }
            }
        }
    }

    func reloadData() {
        guard let database else { return }
        dictations = (try? database.fetchDictations(limit: 200)) ?? []
        dictionaryTerms = (try? database.fetchTerms(limit: 500)) ?? []
        correctionPairs = (try? database.fetchCorrections()) ?? []
        meetings = (try? database.fetchMeetings(limit: 200)) ?? []
        speakerProfiles = (try? database.fetchSpeakerProfiles()) ?? []
        learnedActionAliases = (try? database.fetchActionAliases(limit: 200)) ?? []
        if selectedDictationId == nil {
            selectedDictationId = dictations.first?.id
        }
        if selectedMeetingId == nil {
            selectedMeetingId = meetings.first?.id
        }
        if let meeting = selectedMeeting {
            activeMeetingSegments = (try? database.fetchMeetingSegments(meetingId: meeting.id)) ?? []
            reloadMeetingChats(meetingId: meeting.id)
            playbackStore.prepare(meetingId: meeting.id, audioPath: meeting.audioPath)
        } else {
            activeMeetingSegments = []
            activeMeetingChatThreads = []
            selectedChatThreadId = nil
            activeChatMessages = []
            playbackStore.stop()
        }
        learningBackupStore.refresh()
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            refreshFTSSearchHits()
        }
    }

    // MARK: - HUD Coordination & Toasts

    func syncHUDAndCancelHotkeyState() {
        hotkeyManager.isLiveActionActive = isLiveActionActive
        hotkeyManager.isHandsFreeActive = (
            dictationPhase == .recording &&
            activeDictationTrigger == .handsFree &&
            !isLiveActionActive
        )
        hotkeyManager.isDictationActive = (
            dictationPhase == .recording ||
            isLiveActionActive ||
            voiceCommandCard != nil ||
            pendingVoiceAction != nil ||
            activeAgentProgress != nil
        )
        if pendingVoiceAction != nil || voiceCommandCard != nil {
            hudController.showCard()
        } else if dictationPhase != .idle || isLiveActionActive || activeAgentProgress != nil {
            hudController.show()
        } else if hudToast != nil {
            hudController.restoreCompactSize()
        } else {
            hudController.hide()
        }
    }

    func dismissHUDToast() {
        toastDismissWorkItem?.cancel()
        toastDismissWorkItem = nil
        hudToast = nil
        syncHUDAndCancelHotkeyState()
    }

    func showHUDToast(_ message: String, icon: String = "doc.on.clipboard.fill") {
        presentHUDToast(.message(icon: icon, text: message), duration: 2.5)
    }

    func showHUDLearned(_ result: LearningResult) {
        let pairs = result.learnedPairs.prefix(2).map { LearnedPairDisplay(wrong: $0.wrong, right: $0.right) }
        let terms = Array(result.learnedTerms.prefix(2))
        presentHUDToast(.learned(pairs: pairs, terms: terms), duration: 4.8)
    }

    private func presentHUDToast(_ content: HUDToastContent, duration: TimeInterval) {
        toastDismissWorkItem?.cancel()
        hudToast = content
        if pendingVoiceAction == nil && voiceCommandCard == nil {
            hudController.showToastTemporarily()
        } else {
            syncHUDAndCancelHotkeyState()
        }

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hudToast = nil
            self.syncHUDAndCancelHotkeyState()
        }
        toastDismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
    }
}
