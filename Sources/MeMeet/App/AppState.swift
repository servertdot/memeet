import Foundation
import SwiftUI
import AppKit
import UniformTypeIdentifiers
@preconcurrency import AVFoundation
import MeMeetCore

/// Owns the serial ASR queue and active streaming session state outside `@MainActor`,
/// preventing data races between audio callbacks and UI state.
private final class ASRSessionWorker: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.memeet.asr", qos: .userInteractive)

    private var engine: TinyASREngine?
    private var speakerEmbedder: SpeakerEmbedder?
    private var semanticEmbedder: SemanticEmbedder?
    private var intentRouter: LocalIntentRouter?
    private var session: TinyASRSession?
    private var autoLangBuffer: [Float] = []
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

    func loadModels(completion: @escaping @Sendable (Result<(TinyASREngine, String, Bool, Bool), Error>) -> Void) {
        queue.async {
            guard let paths = ModelManager.locateModels() else {
                completion(.failure(TinyASRError.modelNotFound(L10n.tr(
                    "Run scripts/download-models.sh to download en-ru-uk.tzf and silero_vad.onnx",
                    ru: "Запустите scripts/download-models.sh для загрузки en-ru-uk.tzf и silero_vad.onnx"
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
        snapshot: SmartContextSnapshot
    ) {
        queue.async {
            self.generation = generation
            self.cancelling = false
            self.isLiveSession = false
            self.liveAutoSpeechDetected = false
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
                    let detected = engine.detectLanguage(samples: self.autoLangBuffer, candidates: ["ru", "en"])
                    let lang = detected?.language ?? "ru"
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
            self.generation = newGeneration
            self.session = nil
            self.autoLangBuffer.removeAll()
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

    func finishSession(
        expectedGeneration: UInt64,
        completion: @escaping @Sendable (UInt64, String, String) -> Void
    ) {
        queue.async {
            guard self.generation == expectedGeneration else { return }
            var finalRaw = ""
            var usedLang = self.activeLanguage

            if self.session == nil, !self.autoLangBuffer.isEmpty, let engine = self.engine {
                let detected = engine.detectLanguage(samples: self.autoLangBuffer, candidates: ["ru", "en"])
                usedLang = detected?.language ?? "ru"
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
            completion(expectedGeneration, trimmed, usedLang)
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
                    lang = engine.detectLanguage(samples: samples, candidates: ["ru", "en"])?.language ?? "ru"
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
        guard let session = try? engine.makeSession(language: language, beam: 4, lowCPU: false) else {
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

    // Navigation & selection
    @Published var selectedSection: SidebarSection = .meetings
    @Published var selectedSettingsTab: SettingsTab = .general
    @Published var columnVisibility: NavigationSplitViewVisibility = .all
    @Published var selectedDictationId: Int64?
    @Published var searchQuery: String = ""
    @Published var isSidebarVisible: Bool = true

    struct LearnedPairDisplay: Equatable, Identifiable {
        let id = UUID()
        let wrong: String
        let right: String
    }

    enum HUDToastContent: Equatable {
        case message(icon: String, text: String)
        case learned(pairs: [LearnedPairDisplay], terms: [String])
    }

    // Engine & live dictation state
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
    @Published var voiceCommandStatusText: String?
    @Published var voiceCommandSelectionChars: Int = 0
    @Published var voiceCommandCard: VoiceCommandResult? {
        didSet { syncHUDAndCancelHotkeyState() }
    }
    @Published var voiceCommandCardCopied: Bool = false

    // Live Action Mode state
    @Published var liveActionPhase: LiveActionPhase = .inactive {
        didSet { syncHUDAndCancelHotkeyState() }
    }
    @Published var liveActionHistory: [LiveActionHistoryEntry] = []

    var isLiveActionActive: Bool { liveActionPhase.isActive }

    // Step 3: Voice Actions, Apple Shortcuts & MCP Stdio Servers
    @Published var availableShortcuts: [String] = []
    @Published var isRefreshingShortcuts: Bool = false
    @Published var mcpServers: [MCPServerConfig] = [] {
        didSet {
            if let data = try? JSONEncoder().encode(mcpServers) {
                UserDefaults.standard.set(data, forKey: "memeet.mcpServers")
            }
        }
    }
    @Published var discoveredMCPTools: [MCPToolDescriptor] = [] {
        didSet {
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
        didSet { UserDefaults.standard.set(smartSingleHotkeyEnabled, forKey: "memeet.smartSingleHotkey") }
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

    // Data from SQLite
    @Published var dictations: [DictationRecord] = []
    @Published var dictionaryTerms: [DictionaryTerm] = []
    @Published var correctionPairs: [CorrectionPair] = []
    @Published var lastLearningBanner: String?

    // Stage 2 & 3: Meetings & Diarization state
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

    // Stage 2: Offline & Hybrid LLM state
    @Published var llmConfig: LLMConfiguration {
        didSet {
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
            KeychainStore.saveAPIKey(cloudAPIKey, for: llmConfig.cloudProvider)
        }
    }
    @Published var isGeneratingSummary: Bool = false
    @Published var summaryError: String?
    @Published var activeMeetingChatThreads: [MeetingChatThread] = []
    @Published var selectedChatThreadId: Int64?
    @Published var activeChatMessages: [MeetingChatMessage] = []
    @Published var lastChatUsageByThread: [Int64: LLMUsageStats] = [:]
    @Published var isSendingChatMessage: Bool = false
    @Published var chatError: String?
    @Published var llmConnectionStatus: String?
    @Published var llmConnectionSucceeded: Bool = false
    @Published var isTestingLLMConnection: Bool = false

    // Permissions
    @Published var hasMicPermission: Bool = false
    @Published var hasAccessibilityPermission: Bool = false

    // Persisted user preferences
    @Published var appLanguage: AppLanguage {
        didSet { L10n.language = appLanguage }
    }
    @Published var languageMode: LanguageMode {
        didSet { UserDefaults.standard.set(languageMode.rawValue, forKey: "memeet.languageMode") }
    }
    @Published var pushToTalkHotkey: HotkeyBinding? {
        didSet {
            Self.saveHotkey(pushToTalkHotkey, key: "memeet.hotkey.pushToTalk")
            hotkeyManager.pushToTalkBinding = pushToTalkHotkey
        }
    }
    @Published var toggleHotkey: HotkeyBinding? {
        didSet {
            Self.saveHotkey(toggleHotkey, key: "memeet.hotkey.toggle")
            hotkeyManager.toggleBinding = toggleHotkey
        }
    }
    @Published var voiceCommandHotkey: HotkeyBinding? {
        didSet {
            Self.saveHotkey(voiceCommandHotkey, key: "memeet.hotkey.voiceCommand")
            hotkeyManager.voiceCommandBinding = voiceCommandHotkey
        }
    }
    @Published var liveActionHotkey: HotkeyBinding? {
        didSet {
            Self.saveHotkey(liveActionHotkey, key: "memeet.hotkey.liveAction")
            hotkeyManager.liveActionBinding = liveActionHotkey
        }
    }
    @Published var liveActionInactivityMinutes: Int {
        didSet {
            let clamped = max(0, liveActionInactivityMinutes)
            UserDefaults.standard.set(clamped, forKey: "memeet.liveAction.inactivityMinutes")
            if let controller = liveActionController {
                var cfg = controller.configuration
                cfg.inactivityTimeoutSeconds = Double(clamped * 60)
                controller.updateConfiguration(cfg)
            }
        }
    }
    @Published var liveActionSoundCuesEnabled: Bool {
        didSet { UserDefaults.standard.set(liveActionSoundCuesEnabled, forKey: "memeet.liveAction.soundCues") }
    }
    @Published var liveActionDuckVolumePercent: Double {
        didSet {
            let clamped = max(0.0, min(100.0, liveActionDuckVolumePercent))
            UserDefaults.standard.set(clamped, forKey: "memeet.liveAction.duckVolumePercent")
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
            UserDefaults.standard.set(liveActionEchoCancellationMode.rawValue, forKey: "memeet.liveAction.echoCancellationMode")
            if isLiveActionActive {
                refreshLiveEchoCancellation()
            }
        }
    }
    @Published var isLiveEchoCancellationActive: Bool = false
    @Published var cancelHotkey: HotkeyBinding? {
        didSet {
            Self.saveHotkey(cancelHotkey, key: "memeet.hotkey.cancel")
            hotkeyManager.cancelBinding = cancelHotkey
        }
    }
    @Published var isRecordingShortcut: Bool = false {
        didSet { hotkeyManager.isSuspended = isRecordingShortcut }
    }
    @Published var smartContextEnabled: Bool {
        didSet { UserDefaults.standard.set(smartContextEnabled, forKey: "memeet.smartContext") }
    }
    @Published var autoLearnEnabled: Bool {
        didSet { UserDefaults.standard.set(autoLearnEnabled, forKey: "memeet.autoLearn") }
    }
    @Published var autoPasteEnabled: Bool {
        didSet { UserDefaults.standard.set(autoPasteEnabled, forKey: "memeet.autoPaste") }
    }
    @Published var showLiveCaptionAboveHUD: Bool {
        didSet { UserDefaults.standard.set(showLiveCaptionAboveHUD, forKey: "memeet.showLiveCaption") }
    }
    @Published var dictationDuckVolumePercent: Double {
        didSet { UserDefaults.standard.set(dictationDuckVolumePercent, forKey: "memeet.duckVolumePercent") }
    }
    @Published var showMeetingOverlay: Bool {
        didSet {
            UserDefaults.standard.set(showMeetingOverlay, forKey: "memeet.showMeetingOverlay")
            if isMeetingRecording {
                if showMeetingOverlay {
                    meetingOverlayController.show()
                } else {
                    meetingOverlayController.hide()
                }
            }
        }
    }

    private let asrWorker = ASRSessionWorker()
    private let database: MeMeetDatabase?
    private let micCapture = MicCapture()
    private let hotkeyManager = GlobalHotkeyManager()
    private let editWatcher = EditWatcher()
    private let meetingRecorder = MeetingRecorder()
    private let volumeDucker = SystemVolumeDucker()
    private let llmService = LLMService()
    private let liveSystemTap = SystemAudioTap()
    private let liveEchoCanceller = AcousticEchoCanceller()
    private let outputRouteDetector = AudioOutputRouteDetector()

    private var activeContextSnapshot = SmartContextSnapshot()
    private var activeUIInspectionSnapshot: UIInspectionSnapshot?
    private var activeAgentRunner: MultiStepAgentRunner?
    private var activeAgentTask: Task<Void, Never>?
    private var liveActionController: LiveActionController?
    private var liveTickTimer: Timer?
    private var activeLiveCommandTask: Task<Void, Never>?
    private var activeLiveCommandGeneration: UInt64 = 0
    private var liveControllerToken: UInt64 = 0
    private var pendingLiveCommandText: String = ""
    private var isTearingDownLiveMode: Bool = false
    private var activeContextPhrasesCount: Int = 0
    private var recordingStartedAt: Date?
    private var meetingStartedAt: Date?
    private var meetingTimer: Timer?
    private var selectionPollTimer: Timer?
    private var activeSessionGeneration: UInt64 = 0

    let hudController = FloatingHUDController()
    let meetingOverlayController = MeetingOverlayController()
    private var permissionTimer: Timer?
    private var toastDismissWorkItem: DispatchWorkItem?

    init(previewMode: Bool = false) {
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

        let loadedLLM: LLMConfiguration
        if let data = ud.data(forKey: "memeet.llmConfig"),
           let decoded = try? JSONDecoder().decode(LLMConfiguration.self, from: data) {
            loadedLLM = decoded
        } else {
            loadedLLM = LLMConfiguration()
        }
        self.llmConfig = loadedLLM

        if previewMode {
            self.database = nil
            self.hasMicPermission = true
            self.hasAccessibilityPermission = true
            self.engineStatus = .ready(modelName: "en-ru-uk.tzf", threads: 8, languages: ["en", "ru", "uk"])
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
                    previewText: "Hey! Let's test dual-channel recording and diarization in MeMeet..."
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
            return
        }

        self.cloudAPIKey = KeychainStore.loadAPIKey(for: loadedLLM.cloudProvider)
        self.database = try? MeMeetDatabase()

        if let data = ud.data(forKey: "memeet.mcpServers"),
           let decoded = try? JSONDecoder().decode([MCPServerConfig].self, from: data) {
            self.mcpServers = decoded
        }
        if let data = ud.data(forKey: "memeet.mcpTools"),
           let decoded = try? JSONDecoder().decode([MCPToolDescriptor].self, from: data) {
            self.discoveredMCPTools = decoded
        }

        refreshPermissions()
        reloadData()
        configureCallbacks()
        loadEngineAsync()
        refreshInstalledShortcuts()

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

    // MARK: - Setup & Permissions

    func refreshPermissions() {
        hasMicPermission = MicCapture.authorizationStatus() == .authorized
        let trusted = SmartContextReader.isAccessibilityTrusted(prompt: false)
        hasAccessibilityPermission = trusted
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

    func openSystemSettings(pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    private static func saveHotkey(_ binding: HotkeyBinding?, key: String) {
        let ud = UserDefaults.standard
        if let binding, let data = try? JSONEncoder().encode(binding) {
            ud.set(data, forKey: key)
        } else {
            ud.set(Data(), forKey: key) // explicit empty data means cleared (not unset)
        }
    }

    private static func loadHotkey(key: String, fallback: HotkeyBinding?) -> HotkeyBinding? {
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

    private func configureCallbacks() {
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
        asrWorker.loadModels { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let (loaded, modelFile, hasDiarization, hasSemantic)):
                    self.isDiarizationReady = hasDiarization
                    self.isSemanticRouterReady = hasSemantic
                    self.engineStatus = .ready(
                        modelName: modelFile,
                        threads: loaded.gcdThreads,
                        languages: loaded.languages
                    )
                    if hasSemantic {
                        self.indexRecentMeetingsInBackground()
                    }
                case .failure(let error):
                    if case TinyASRError.modelNotFound(let msg) = error {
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
        if let mid = selectedMeeting?.id {
            activeMeetingSegments = (try? database.fetchMeetingSegments(meetingId: mid)) ?? []
            reloadMeetingChats(meetingId: mid)
        } else {
            activeMeetingSegments = []
            activeMeetingChatThreads = []
            selectedChatThreadId = nil
            activeChatMessages = []
        }
    }

    func selectMeeting(id: Int64) {
        selectedMeetingId = id
        summaryError = nil
        chatError = nil
        if let database {
            activeMeetingSegments = (try? database.fetchMeetingSegments(meetingId: id)) ?? []
            reloadMeetingChats(meetingId: id, resetSelection: true)
        }
    }

    private func reloadMeetingChats(meetingId: Int64, resetSelection: Bool = false) {
        guard let database else { return }
        let threads = (try? database.fetchChatThreads(meetingId: meetingId)) ?? []
        activeMeetingChatThreads = threads
        if resetSelection || selectedChatThreadId == nil || !threads.contains(where: { $0.id == selectedChatThreadId }) {
            selectedChatThreadId = threads.first?.id
        }
        if let tid = selectedChatThreadId {
            activeChatMessages = (try? database.fetchChatMessages(threadId: tid)) ?? []
        } else {
            activeChatMessages = []
        }
    }

    func createNewChatThread(for meetingId: Int64) {
        chatError = nil
        let defaultTitle = tr("New Chat", ru: "Новый чат")
        if let database, let created = try? database.createChatThread(meetingId: meetingId, title: defaultTitle) {
            activeMeetingChatThreads.insert(created, at: 0)
            selectedChatThreadId = created.id
            activeChatMessages = []
        } else {
            let localId = Int64(Date().timeIntervalSince1970 * 1000)
            let created = MeetingChatThread(id: localId, meetingId: meetingId, title: defaultTitle)
            activeMeetingChatThreads.insert(created, at: 0)
            selectedChatThreadId = created.id
            activeChatMessages = []
        }
    }

    func selectChatThread(id: Int64) {
        selectedChatThreadId = id
        chatError = nil
        if let database {
            activeChatMessages = (try? database.fetchChatMessages(threadId: id)) ?? []
        }
    }

    var activeChatUsage: LLMUsageStats? {
        guard let tid = selectedChatThreadId else { return nil }
        return lastChatUsageByThread[tid]
    }

    func deleteChatThread(_ thread: MeetingChatThread) {
        try? database?.deleteChatThread(id: thread.id)
        lastChatUsageByThread.removeValue(forKey: thread.id)
        if selectedChatThreadId == thread.id {
            selectedChatThreadId = nil
        }
        reloadMeetingChats(meetingId: thread.meetingId)
    }

    func sendMeetingChatMessage(_ rawText: String, for meeting: MeetingRecord) {
        let prompt = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isSendingChatMessage else { return }

        let activeMode: LLMProcessingMode = llmConfig.meetingSummaryMode != .off
            ? llmConfig.meetingSummaryMode
            : llmConfig.dictationMode
        guard activeMode != .off else {
            chatError = tr(
                "Configure a model (Offline LLM or Hybrid Cloud API) in Settings → AI & Models.",
                ru: "Подключите модель (Offline LLM или Hybrid Cloud API) в Settings → AI и модели."
            )
            return
        }

        // Ensure we have an active chat thread for this meeting
        let defaultTitle = tr("New Chat", ru: "Новый чат")
        let threadId: Int64
        if let existingId = selectedChatThreadId,
           activeMeetingChatThreads.contains(where: { $0.id == existingId && $0.meetingId == meeting.id }) {
            threadId = existingId
        } else if let database, let created = try? database.createChatThread(meetingId: meeting.id, title: defaultTitle) {
            activeMeetingChatThreads.insert(created, at: 0)
            selectedChatThreadId = created.id
            threadId = created.id
        } else {
            let fallbackId = Int64(Date().timeIntervalSince1970 * 1000)
            let created = MeetingChatThread(id: fallbackId, meetingId: meeting.id, title: defaultTitle)
            activeMeetingChatThreads.insert(created, at: 0)
            selectedChatThreadId = fallbackId
            threadId = fallbackId
        }

        // Auto-title the thread from the first user prompt
        if let idx = activeMeetingChatThreads.firstIndex(where: { $0.id == threadId }),
           (activeMeetingChatThreads[idx].title == "New Chat" || activeMeetingChatThreads[idx].title == "Новый чат") {
            let shortTitle = String(prompt.prefix(44)) + (prompt.count > 44 ? "…" : "")
            activeMeetingChatThreads[idx].title = shortTitle
            try? database?.updateChatThreadTitle(id: threadId, title: shortTitle)
        }

        let userMsg = MeetingChatMessage(
            meetingId: meeting.id,
            threadId: threadId,
            role: .user,
            text: prompt
        )
        let savedUser: MeetingChatMessage
        if let database, let inserted = try? database.insertChatMessage(userMsg) {
            savedUser = inserted
        } else {
            var local = userMsg
            local.id = Int64(activeChatMessages.count + 1)
            savedUser = local
        }
        activeChatMessages.append(savedUser)
        chatError = nil
        isSendingChatMessage = true

        let historySnapshot = activeChatMessages
        let segments = (try? database?.fetchMeetingSegments(meetingId: meeting.id)) ?? activeMeetingSegments
        let isLiveMeeting = (isMeetingRecording && activeRecordingMeetingId == meeting.id) || meeting.status == .recording
        let cfg = llmConfig
        let apiKey = cloudAPIKey
        let service = llmService

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let response = try await service.chatAboutMeetingWithUsage(
                    meetingId: meeting.id,
                    title: meeting.title,
                    contextHint: meeting.contextHint,
                    summaryMarkdown: meeting.summaryMarkdown,
                    segments: segments,
                    history: historySnapshot,
                    isLiveRecording: isLiveMeeting,
                    config: cfg,
                    apiKey: apiKey
                )
                if let usage = response.usage {
                    self.lastChatUsageByThread[threadId] = usage
                }
                let assistantMsg = MeetingChatMessage(
                    meetingId: meeting.id,
                    threadId: threadId,
                    role: .assistant,
                    text: response.text
                )
                let savedAssistant: MeetingChatMessage
                if let database = self.database, let inserted = try? database.insertChatMessage(assistantMsg) {
                    savedAssistant = inserted
                } else {
                    var local = assistantMsg
                    local.id = Int64(self.activeChatMessages.count + 1)
                    savedAssistant = local
                }
                if self.selectedChatThreadId == threadId {
                    self.activeChatMessages.append(savedAssistant)
                }
                self.isSendingChatMessage = false
            } catch {
                self.isSendingChatMessage = false
                self.chatError = error.localizedDescription
            }
        }
    }

    // MARK: - Dictation Lifecycle

    func handleToggleShortcut() {
        switch dictationPhase {
        case .idle:
            startDictation(trigger: .handsFree, intent: .dictate)
        case .recording:
            if activeDictationTrigger == .pushToTalk {
                // Holding Push-to-Talk and pressing Toggle (e.g. Right ⌥ + Space) smoothly locks into Hands-Free!
                activeDictationTrigger = .handsFree
            } else {
                finishDictation()
            }
        case .finalizing:
            break
        }
    }

    func handleVoiceCommandToggleShortcut() {
        switch dictationPhase {
        case .idle:
            startDictation(trigger: .handsFree, intent: .voiceCommand)
        case .recording:
            if activeDictationIntent == .voiceCommand && activeDictationTrigger == .pushToTalk {
                activeDictationTrigger = .handsFree
            } else {
                finishDictation()
            }
        case .finalizing:
            break
        }
    }

    func handleCancelShortcut() {
        if isLiveActionActive {
            if case .listening = liveActionPhase,
               activeAgentRunner == nil && activeAgentProgress == nil && pendingVoiceAction == nil && voiceCommandCard != nil {
                dismissVoiceCommandCard()
                return
            }
            _ = liveActionController?.handleEscapeKey()
            return
        }
        if dictationPhase != .idle {
            cancelDictation()
        } else if activeAgentRunner != nil || activeAgentProgress != nil {
            cancelActiveAgent()
        } else if pendingVoiceAction != nil {
            cancelPendingVoiceAction()
        } else if voiceCommandCard != nil {
            dismissVoiceCommandCard()
        }
    }

    private func syncHUDAndCancelHotkeyState() {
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

    func toggleDictation() {
        switch dictationPhase {
        case .idle:
            startDictation(trigger: .handsFree, intent: .dictate)
        case .recording:
            finishDictation()
        case .finalizing:
            break
        }
    }

    func toggleVoiceCommand() {
        switch dictationPhase {
        case .idle:
            startDictation(trigger: .handsFree, intent: .voiceCommand)
        case .recording:
            finishDictation()
        case .finalizing:
            break
        }
    }

    func startDictation(trigger: DictationTrigger = .handsFree, intent: DictationIntent = .dictate) {
        guard dictationPhase == .idle else { return }
        if isLiveActionActive {
            stopLiveActionMode(reason: .userHotkey)
        }
        if isMeetingRecording {
            showHUDToast(tr("Stop meeting recording first", ru: "Сначала остановите запись созвона"))
            return
        }
        guard isEngineReady else {
            showHUDToast(tr("tinyasr model is still loading…", ru: "Модель tinyasr ещё загружается…"))
            return
        }
        if intent == .voiceCommand && llmConfig.voiceCommandMode == .off {
            showHUDToast(
                tr("Enable Voice Command LLM in Settings → AI & Models", ru: "Включите LLM для голосовых команд в Settings → AI и модели"),
                icon: "sparkles"
            )
            return
        }

        voiceCommandCard = nil
        pendingVoiceAction = nil
        voiceCommandStatusText = nil
        activeDictationIntent = intent
        activeDictationTrigger = trigger
        editWatcher.stop()

        if !hasMicPermission {
            Task {
                let granted = await MicCapture.requestAccess()
                await MainActor.run {
                    self.hasMicPermission = granted
                    if granted {
                        self.startDictationInternal(intent: intent)
                    } else {
                        self.activeDictationIntent = .dictate
                        self.showHUDToast(self.tr("Microphone access required", ru: "Нужен доступ к микрофону"))
                    }
                }
            }
            return
        }

        startDictationInternal(intent: intent)
    }

    private func startDictationInternal(intent: DictationIntent) {
        let isCommand = (intent == .voiceCommand)
        let trackSelection = isCommand || (smartSingleHotkeyEnabled && isSemanticRouterReady)
        let snapshot = SmartContextReader.capture(
            includeScreenText: smartContextEnabled || trackSelection,
            includeSelection: trackSelection
        )
        let bundleId = snapshot.appBundleId.isEmpty ? nil : snapshot.appBundleId
        let terms = (try? database?.fetchTerms(forAppBundleId: bundleId, limit: 200)) ?? []
        var phrases = DiffLearningEngine.buildContextPhrases(
            terms: terms,
            smartContext: (smartContextEnabled || trackSelection) ? snapshot : nil,
            maxPhrases: 185
        )
        if trackSelection {
            var existing = Set(phrases.map { $0.lowercased() })
            for name in speakerProfiles.map(\.name) where !name.isEmpty && existing.insert(name.lowercased()).inserted {
                phrases.append(name)
            }
            for shortcut in availableShortcuts.prefix(20) where !shortcut.isEmpty && shortcut.count <= 32 && existing.insert(shortcut.lowercased()).inserted {
                phrases.append(shortcut)
            }
        }

        activeSessionGeneration &+= 1
        let gen = activeSessionGeneration
        activeContextSnapshot = snapshot
        activeUIInspectionSnapshot = nil
        activeContextPhrasesCount = phrases.count
        voiceCommandSelectionChars = trackSelection ? snapshot.selectedText.count : 0
        smartFallbackRawText = nil
        smartFallbackBundleId = nil
        lastVoiceActionWasOffline = false
        recordingStartedAt = Date()
        liveCommittedText = ""
        livePartialText = ""
        waveformBars = Array(repeating: 0.16, count: 9)
        dictationPhase = .recording
        hudController.show()

        asrWorker.beginSession(
            generation: gen,
            languageMode: languageMode,
            phrases: phrases,
            snapshot: snapshot
        )

        do {
            micCapture.audioPreprocessor = nil
            try micCapture.start()
            if dictationDuckVolumePercent < 99.5 {
                volumeDucker.duck(to: Float(dictationDuckVolumePercent / 100.0))
            }
            if trackSelection {
                startVoiceCommandSelectionPolling()
            }
        } catch {
            stopVoiceCommandSelectionPolling()
            volumeDucker.restore()
            dictationPhase = .idle
            activeDictationIntent = .dictate
            voiceCommandSelectionChars = 0
            hudController.hide()
            showHUDToast(error.localizedDescription)
        }
    }

    private func startVoiceCommandSelectionPolling() {
        stopVoiceCommandSelectionPolling()
        selectionPollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.dictationPhase == .recording,
                      (self.activeDictationIntent == .voiceCommand || self.smartSingleHotkeyEnabled) else {
                    self?.stopVoiceCommandSelectionPolling()
                    return
                }
                let liveSelection = SmartContextReader.readSelectedText(allowClipboardFallback: false)
                if !liveSelection.isEmpty && liveSelection != self.activeContextSnapshot.selectedText {
                    let frontApp = NSWorkspace.shared.frontmostApplication
                    let editable = SmartContextReader.hasEditableFocusedInput()
                    self.activeContextSnapshot = SmartContextSnapshot(
                        appName: frontApp?.localizedName ?? self.activeContextSnapshot.appName,
                        appBundleId: frontApp?.bundleIdentifier ?? self.activeContextSnapshot.appBundleId,
                        windowTitle: self.activeContextSnapshot.windowTitle,
                        nearbyText: self.activeContextSnapshot.nearbyText,
                        selectedText: liveSelection,
                        hasEditableInput: editable
                    )
                    self.voiceCommandSelectionChars = liveSelection.count
                }
            }
        }
    }

    private func stopVoiceCommandSelectionPolling() {
        selectionPollTimer?.invalidate()
        selectionPollTimer = nil
    }

    func cancelDictation() {
        guard dictationPhase != .idle else { return }
        stopVoiceCommandSelectionPolling()
        activeSessionGeneration &+= 1
        micCapture.stop()
        volumeDucker.restore()
        dictationPhase = .idle
        activeDictationIntent = .dictate
        voiceCommandStatusText = nil
        voiceCommandSelectionChars = 0
        liveCommittedText = ""
        livePartialText = ""
        waveformBars = Array(repeating: 0.14, count: 9)
        hudController.hide()
        asrWorker.cancelSession(newGeneration: activeSessionGeneration)
    }

    func finishDictation() {
        guard dictationPhase == .recording else { return }
        stopVoiceCommandSelectionPolling()
        dictationPhase = .finalizing
        if activeDictationIntent == .voiceCommand {
            voiceCommandStatusText = tr("Thinking…", ru: "Думаю…")
        }
        micCapture.stop()
        volumeDucker.restore()

        let gen = activeSessionGeneration
        let intent = activeDictationIntent
        let startedAt = recordingStartedAt ?? Date()
        let durationMs = max(100, Int(Date().timeIntervalSince(startedAt) * 1000))
        var snapshot = activeContextSnapshot
        let phrasesCount = activeContextPhrasesCount

        // Re-capture selection & focus at finish time so selecting text AFTER starting
        // Voice Command (or Smart Single-Hotkey) works seamlessly!
        if intent == .voiceCommand || (smartSingleHotkeyEnabled && isSemanticRouterReady) {
            let fresh = SmartContextReader.capture(includeScreenText: true, includeSelection: true)
            let isFreshSelf = fresh.appBundleId == Bundle.main.bundleIdentifier
            if !isFreshSelf {
                let mergedSelection = fresh.selectedText.isEmpty ? snapshot.selectedText : fresh.selectedText
                let mergedEditable = fresh.hasEditableInput || (!fresh.selectedText.isEmpty ? false : snapshot.hasEditableInput)
                snapshot = SmartContextSnapshot(
                    appName: fresh.appName.isEmpty ? snapshot.appName : fresh.appName,
                    appBundleId: fresh.appBundleId.isEmpty ? snapshot.appBundleId : fresh.appBundleId,
                    windowTitle: fresh.windowTitle.isEmpty ? snapshot.windowTitle : fresh.windowTitle,
                    nearbyText: fresh.nearbyText.isEmpty ? snapshot.nearbyText : fresh.nearbyText,
                    selectedText: mergedSelection,
                    hasEditableInput: mergedEditable
                )
                activeContextSnapshot = snapshot
                voiceCommandSelectionChars = mergedSelection.count
            }
        }

        let finalSnapshot = snapshot

        asrWorker.finishSession(expectedGeneration: gen) { [weak self] finishedGen, rawText, usedLang in
            DispatchQueue.main.async {
                guard let self, self.activeSessionGeneration == finishedGen else { return }
                if intent == .voiceCommand {
                    self.executeVoiceCommand(
                        generation: finishedGen,
                        rawCommand: rawText,
                        snapshot: finalSnapshot
                    )
                } else {
                    self.completeDictation(
                        rawText: rawText,
                        language: usedLang,
                        durationMs: durationMs,
                        snapshot: finalSnapshot,
                        contextPhrasesCount: phrasesCount
                    )
                }
            }
        }
    }

    private func executeVoiceCommand(
        generation: UInt64,
        rawCommand: String,
        snapshot: SmartContextSnapshot
    ) {
        let bundleId = snapshot.appBundleId.isEmpty ? nil : snapshot.appBundleId
        let pairs = (try? database?.fetchCorrections(forAppBundleId: bundleId, onlyAutoApply: true)) ?? []
        let correctedCommand = DiffLearningEngine.applyCorrections(to: rawCommand, pairs: pairs).text
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !correctedCommand.isEmpty else {
            dictationPhase = .idle
            activeDictationIntent = .dictate
            voiceCommandStatusText = nil
            voiceCommandSelectionChars = 0
            liveCommittedText = ""
            livePartialText = ""
            hudController.hide()
            return
        }

        let cfg = llmConfig
        let apiKey = cloudAPIKey
        let terms = dictionaryTerms.map(\.phrase)
        let service = llmService
        let db = database
        let knownSpeakers = speakerProfiles.map(\.name)
        let recentTitles = meetings.prefix(15).map(\.title)
        let semanticEmbedder = asrWorker.currentSemanticEmbedder()

        // Multi-step macOS Agent loop ("открой телеграм и напиши Саше...", "open chrome and search...", etc.)
        if cfg.voiceCommandEnableActions && UIInspectorEngine.looksLikeMultiStepCommand(correctedCommand) {
            var preloadedMeetings: [RetrievedMeetingContext] = []
            var meetingCatalog: [MeetingCatalogItem] = []
            if cfg.voiceCommandUseMeetings, let db {
                meetingCatalog = MeetingContextRetriever.recentCatalog(database: db, limit: 8)
                if MeetingContextRetriever.shouldPreloadMeetings(
                    command: correctedCommand,
                    selectedText: snapshot.selectedText,
                    knownSpeakers: knownSpeakers,
                    recentMeetingTitles: recentTitles
                ) {
                    preloadedMeetings = MeetingContextRetriever.retrieve(
                        query: correctedCommand,
                        selectedText: snapshot.selectedText,
                        database: db,
                        embedder: semanticEmbedder
                    )
                }
            }
            let fetchById: (@Sendable (Int64) -> RetrievedMeetingContext?)?
            if cfg.voiceCommandUseMeetings, let db {
                fetchById = { meetingId in
                    MeetingContextRetriever.fetchMeetingDetail(meetingId: meetingId, database: db)
                }
            } else {
                fetchById = nil
            }
            runMultiStepAgent(
                goal: correctedCommand,
                preloadedMeetings: preloadedMeetings,
                meetingCatalog: meetingCatalog,
                fetchById: fetchById
            )
            return
        }

        let installedApps = PartialMatchResolver.cachedInstalledApps()
        let installedAppNames = installedApps.isEmpty ? LocalIntentRouter.commonMacApps : installedApps.map(\.name)

        // Instant media/volume controls (work even in background!)
        if cfg.voiceCommandEnableActions,
           let mediaPlan = MediaAndWindowEngine.matchMediaOrVolumeCommand(correctedCommand) {
            lastVoiceActionWasOffline = true
            let mediaResult = VoiceCommandResult(
                commandText: correctedCommand,
                outputText: mediaPlan.summary,
                mode: .action,
                referencedMeetings: [],
                usedMeetingsContext: false,
                actionPlan: mediaPlan
            )
            deliverVoiceCommandResult(mediaResult, snapshot: snapshot)
            return
        }

        // Learned action aliases (confirmed partial matches execute directly without re-prompting)
        if cfg.voiceCommandEnableActions,
           let aliasPlan = PartialMatchResolver.resolveLearnedAlias(
               command: correctedCommand,
               aliases: learnedActionAliases,
               appBundleId: bundleId,
               installedApps: installedApps,
               uiSnapshot: nil,
               shortcuts: availableShortcuts
           ) {
            lastVoiceActionWasOffline = true
            let aliasResult = VoiceCommandResult(
                commandText: correctedCommand,
                outputText: aliasPlan.summary,
                mode: .action,
                referencedMeetings: [],
                usedMeetingsContext: false,
                actionPlan: aliasPlan
            )
            deliverVoiceCommandResult(aliasResult, snapshot: snapshot)
            return
        }

        // Exact or partial-substring app match against real installed macOS apps
        // (e.g. "открой спотифай" -> proposes "Spotify (old)"; "открой обсидиан" -> opens Obsidian)
        if cfg.voiceCommandEnableActions,
           let appPlan = PartialMatchResolver.matchExplicitAppCommand(
               command: correctedCommand,
               installedApps: installedApps
           ) {
            lastVoiceActionWasOffline = true
            let appResult = VoiceCommandResult(
                commandText: correctedCommand,
                outputText: appPlan.summary,
                mode: .action,
                referencedMeetings: [],
                usedMeetingsContext: false,
                actionPlan: appPlan
            )
            deliverVoiceCommandResult(appResult, snapshot: snapshot)
            return
        }

        // Fast offline System-1 path (~2 ms on Apple Neural Engine):
        // Handles unambiguous Apple Shortcuts, open_app, and toggle_mute without any cloud round-trip!
        if cfg.voiceCommandEnableActions,
           let router = asrWorker.currentIntentRouter(),
           let fastMatch = router.matchFastLocalAction(
               command: correctedCommand,
               shortcuts: availableShortcuts,
               installedApps: installedAppNames
           ) {
            lastVoiceActionWasOffline = true
            let fastResult = VoiceCommandResult(
                commandText: correctedCommand,
                outputText: fastMatch.plan.summary,
                mode: .action,
                referencedMeetings: [],
                usedMeetingsContext: false,
                actionPlan: fastMatch.plan
            )
            deliverVoiceCommandResult(fastResult, snapshot: snapshot)
            return
        }

        // Capture visible Chrome/macOS UI buttons, links, tabs & Menu Bar when command targets UI or no text field is focused
        var uiSnapshot: UIInspectionSnapshot? = nil
        if cfg.voiceCommandEnableActions && (UIInspectorEngine.looksLikeUICommand(correctedCommand) || !snapshot.hasEditableInput) {
            let captured = UIInspectorEngine.captureFrontmostWindow()
            if !captured.isEmpty {
                uiSnapshot = captured
                activeUIInspectionSnapshot = captured

                if let searchPlan = MediaAndWindowEngine.matchFastInAppSearchCommand(
                    correctedCommand,
                    appBundleId: captured.appBundleId,
                    uiSnapshot: captured
                ) {
                    lastVoiceActionWasOffline = true
                    let searchResult = VoiceCommandResult(
                        commandText: correctedCommand,
                        outputText: searchPlan.summary,
                        mode: .action,
                        referencedMeetings: [],
                        usedMeetingsContext: false,
                        actionPlan: searchPlan
                    )
                    deliverVoiceCommandResult(searchResult, snapshot: snapshot)
                    return
                }

                // Try instant offline CoreML E5 UI element matcher (~5-15 ms, zero cloud!)
                if let router = asrWorker.currentIntentRouter(),
                   let fastUI = router.matchFastUIElement(command: correctedCommand, uiSnapshot: captured) {
                    lastVoiceActionWasOffline = true
                    let fastResult = VoiceCommandResult(
                        commandText: correctedCommand,
                        outputText: fastUI.plan.summary,
                        mode: .action,
                        referencedMeetings: [],
                        usedMeetingsContext: false,
                        actionPlan: fastUI.plan
                    )
                    deliverVoiceCommandResult(fastResult, snapshot: snapshot)
                    return
                }

                if let uiAliasPlan = PartialMatchResolver.resolveLearnedAlias(
                    command: correctedCommand,
                    aliases: learnedActionAliases,
                    appBundleId: bundleId,
                    installedApps: installedApps,
                    uiSnapshot: captured,
                    shortcuts: availableShortcuts
                ) {
                    lastVoiceActionWasOffline = true
                    let aliasResult = VoiceCommandResult(
                        commandText: correctedCommand,
                        outputText: uiAliasPlan.summary,
                        mode: .action,
                        referencedMeetings: [],
                        usedMeetingsContext: false,
                        actionPlan: uiAliasPlan
                    )
                    deliverVoiceCommandResult(aliasResult, snapshot: snapshot)
                    return
                }
            }
        }

        // Fast offline exact/partial-substring resolver for installed apps, active UI elements/menus, and shortcuts
        if cfg.voiceCommandEnableActions,
           let partialPlan = PartialMatchResolver.matchOrSuggestAction(
               command: correctedCommand,
               installedApps: installedApps,
               shortcuts: availableShortcuts,
               uiSnapshot: uiSnapshot,
               allowBareUIMatch: false
           ) {
            lastVoiceActionWasOffline = true
            let partialResult = VoiceCommandResult(
                commandText: correctedCommand,
                outputText: partialPlan.summary,
                mode: .action,
                referencedMeetings: [],
                usedMeetingsContext: false,
                actionPlan: partialPlan
            )
            deliverVoiceCommandResult(partialResult, snapshot: snapshot)
            return
        }

        lastVoiceActionWasOffline = false

        // Preload matching local meetings in <5 ms if the voice command references calls/speakers/dates
        var preloadedMeetings: [RetrievedMeetingContext] = []
        var meetingCatalog: [MeetingCatalogItem] = []
        if cfg.voiceCommandUseMeetings, let db {
            meetingCatalog = MeetingContextRetriever.recentCatalog(database: db, limit: 8)
            if MeetingContextRetriever.shouldPreloadMeetings(
                command: correctedCommand,
                selectedText: snapshot.selectedText,
                knownSpeakers: knownSpeakers,
                recentMeetingTitles: recentTitles
            ) {
                voiceCommandStatusText = tr("Checking meetings…", ru: "Ищу по созвонам…")
                preloadedMeetings = MeetingContextRetriever.retrieve(
                    query: correctedCommand,
                    selectedText: snapshot.selectedText,
                    database: db,
                    embedder: semanticEmbedder
                )
            } else {
                voiceCommandStatusText = tr("Thinking…", ru: "Думаю…")
            }
        } else {
            voiceCommandStatusText = tr("Thinking…", ru: "Думаю…")
        }

        let fetchById: (@Sendable (Int64) -> RetrievedMeetingContext?)?
        if cfg.voiceCommandUseMeetings, let db {
            fetchById = { meetingId in
                MeetingContextRetriever.fetchMeetingDetail(meetingId: meetingId, database: db)
            }
        } else {
            fetchById = nil
        }

        let shortcutsSnapshot = cfg.voiceCommandEnableActions ? availableShortcuts : []
        let enabledMCPIds = Set(mcpServers.filter(\.isEnabled).map(\.id))
        let mcpToolsSnapshot = cfg.voiceCommandEnableActions
            ? discoveredMCPTools.filter { enabledMCPIds.contains($0.serverId) }
            : []

        let finalUISnapshot = uiSnapshot

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await service.runVoiceCommand(
                    command: correctedCommand,
                    context: snapshot,
                    meetingContexts: preloadedMeetings,
                    meetingCatalog: meetingCatalog,
                    dictionaryTerms: terms,
                    config: cfg,
                    apiKey: apiKey,
                    availableShortcuts: shortcutsSnapshot,
                    availableMCPTools: mcpToolsSnapshot,
                    uiSnapshot: finalUISnapshot,
                    fetchMeetingById: fetchById,
                    onStatusUpdate: { [weak self] status in
                        DispatchQueue.main.async {
                            guard let self, self.activeSessionGeneration == generation else { return }
                            self.voiceCommandStatusText = status
                        }
                    }
                )
                guard self.activeSessionGeneration == generation else { return }
                self.deliverVoiceCommandResult(result, snapshot: snapshot)
            } catch {
                guard self.activeSessionGeneration == generation else { return }
                self.dictationPhase = .idle
                self.activeDictationIntent = .dictate
                self.voiceCommandStatusText = nil
                self.voiceCommandSelectionChars = 0
                self.liveCommittedText = ""
                self.livePartialText = ""
                self.hudController.hide()
                self.showHUDToast(error.localizedDescription, icon: "exclamationmark.triangle.fill")
            }
        }
    }

    private func deliverVoiceCommandResult(_ result: VoiceCommandResult, snapshot: SmartContextSnapshot) {
        dictationPhase = .idle
        activeDictationIntent = .dictate
        voiceCommandStatusText = nil
        voiceCommandSelectionChars = 0
        liveCommittedText = ""
        livePartialText = ""
        waveformBars = Array(repeating: 0.14, count: 9)

        // Step 3: Structured macOS Action / Shortcut / MCP Tool
        if result.mode == .action, let plan = result.actionPlan {
            if plan.partialMatch != nil {
                pendingVoiceAction = plan
            } else if plan.risk == .low || !llmConfig.voiceCommandConfirmActions {
                hudController.hide()
                runVoiceAction(plan)
            } else {
                pendingVoiceAction = plan
            }
            return
        }

        let isSelfFrontmost = snapshot.appBundleId == Bundle.main.bundleIdentifier
        let wantsInlinePaste = (result.mode == .replaceSelection || result.mode == .insertAtCursor)
        let canPaste = autoPasteEnabled && !isSelfFrontmost && wantsInlinePaste && SmartContextReader.hasEditableFocusedInput()

        if canPaste {
            hudController.hide()
            let outcome = TextInjector.inject(result.outputText, restoreClipboard: true)
            if outcome == .pasted {
                if let firstMeeting = result.referencedMeetings.first {
                    let actionLabel = result.mode == .replaceSelection
                        ? tr("Replaced", ru: "Заменено")
                        : tr("Inserted", ru: "Вставлено")
                    showHUDToast("\(actionLabel) · \(firstMeeting)", icon: "sparkles")
                } else {
                    let actionLabel = result.mode == .replaceSelection
                        ? tr("Rewritten", ru: "Переписано")
                        : tr("Inserted", ru: "Вставлено")
                    showHUDToast(actionLabel, icon: "sparkles")
                }
                return
            }
        }

        // Answer card flow (read-only selection, desktop question, or paste unavailable):
        // Copy result to clipboard immediately and display a clean floating Result Card in the HUD.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(result.outputText, forType: .string)
        voiceCommandCardCopied = true
        voiceCommandCard = result
    }

    func confirmPendingVoiceAction() {
        if isLiveActionActive {
            liveActionController?.resolveConfirmationFromUI(approved: true)
            return
        }
        if let runner = activeAgentRunner {
            if let plan = pendingVoiceAction {
                recordLearnedAliasIfApplicable(from: plan, selectedIndex: nil)
            }
            let confirmed = pendingVoiceAction?.confirmedPlan()
            pendingVoiceAction = nil
            runner.resumeCheckpoint(approved: true, overridePlan: confirmed)
            return
        }
        guard let plan = pendingVoiceAction, !isExecutingVoiceAction else { return }
        recordLearnedAliasIfApplicable(from: plan, selectedIndex: nil)
        runVoiceAction(plan.confirmedPlan())
    }

    func selectPendingVoiceActionOption(at index: Int) {
        if isLiveActionActive {
            liveActionController?.selectConfirmationOptionFromUI(index: index)
            return
        }
        if let runner = activeAgentRunner, let plan = pendingVoiceAction {
            recordLearnedAliasIfApplicable(from: plan, selectedIndex: index)
            let chosen = plan.confirmedPlan(selectingOptionIndex: index)
            pendingVoiceAction = nil
            runner.resumeCheckpoint(approved: true, overridePlan: chosen)
            return
        }
        guard let plan = pendingVoiceAction, !isExecutingVoiceAction else { return }
        recordLearnedAliasIfApplicable(from: plan, selectedIndex: index)
        runVoiceAction(plan.confirmedPlan(selectingOptionIndex: index))
    }

    func deleteLearnedActionAlias(_ alias: LearnedActionAlias) {
        try? database?.deleteActionAlias(id: alias.id)
        learnedActionAliases.removeAll { $0.id == alias.id }
    }

    func clearLearnedActionAliases() {
        try? database?.clearActionAliases()
        learnedActionAliases = []
        showHUDToast(tr("Learned action aliases cleared", ru: "Запомненные алиасы очищены"), icon: "trash")
    }

    func clearLiveCommandLogs() {
        liveCommandLogs = []
    }

    func copyLiveCommandDiagnostics() {
        let df = ISO8601DateFormatter()
        let lines = liveCommandLogs.map { entry -> String in
            let status = entry.succeeded ? "OK" : "ERR"
            let usagePart: String
            if let u = entry.llmUsage {
                let cacheSuffix = u.cachedInputTokens > 0 ? "(cache=\(u.cachedInputTokens))" : ""
                usagePart = " tokens=\(u.inputTokens)in/\(u.outputTokens)out\(cacheSuffix)"
            } else {
                usagePart = ""
            }
            let labels = entry.uiSampleLabels.isEmpty ? "" : " | UI(\(entry.uiElementsCount)): \(entry.uiSampleLabels.prefix(8).joined(separator: ", "))"
            return "[\(df.string(from: entry.timestamp))] [\(status)] layer=\(entry.routerLayer) \(entry.latencyMs)ms\(usagePart) app=\(entry.appName) raw=\"\(entry.rawTranscript)\" cmd=\"\(entry.correctedCommand)\" tool=\(entry.matchedTool ?? "none") -> \(entry.outcome)\(labels)"
        }
        let text = lines.isEmpty ? "No Live Mode commands logged yet." : lines.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func recordLearnedAliasIfApplicable(from proposedPlan: VoiceActionPlan, selectedIndex: Int?) {
        guard autoLearnEnabled,
              let partial = proposedPlan.partialMatch,
              !partial.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let chosenCandidate: VoiceActionCandidate? = {
            if let idx = selectedIndex, partial.alternatives.indices.contains(idx) {
                return partial.alternatives[idx]
            }
            return partial.alternatives.first
        }()
        let tool = chosenCandidate?.tool ?? proposedPlan.tool
        let learnableTools: Set<String> = ["open_app", "click_ui_element", "hold_ui_element", "trigger_menu_item", "run_shortcut"]
        guard learnableTools.contains(tool) else { return }

        let targetTitle = chosenCandidate?.title ?? partial.matchedTarget
        guard !targetTitle.isEmpty, !UIInspectorEngine.isSensitiveLabel(targetTitle) else { return }

        let argsData = chosenCandidate?.rawArgumentsData ?? proposedPlan.rawArgumentsData
        let args = (try? JSONSerialization.jsonObject(with: argsData) as? [String: Any]) ?? [:]
        let targetPath = args["path"] as? String

        let scopeBundleId: String? = {
            guard tool == "click_ui_element" || tool == "hold_ui_element" || tool == "trigger_menu_item" else { return nil }
            if let uiBundle = activeUIInspectionSnapshot?.appBundleId, !uiBundle.isEmpty {
                return uiBundle
            }
            return activeContextSnapshot.appBundleId.isEmpty ? nil : activeContextSnapshot.appBundleId
        }()

        if let saved = try? database?.upsertActionAlias(
            query: partial.query,
            tool: tool,
            targetTitle: targetTitle,
            targetPath: targetPath,
            appBundleId: scopeBundleId
        ) {
            if let existingIdx = learnedActionAliases.firstIndex(where: { $0.id == saved.id }) {
                learnedActionAliases[existingIdx] = saved
            } else {
                learnedActionAliases.insert(saved, at: 0)
            }
        }
    }

    private func appendLiveCommandLog(
        rawTranscript: String,
        correctedCommand: String,
        snapshot: SmartContextSnapshot?,
        routerLayer: String,
        matchedTool: String?,
        matchedSummary: String,
        outcome: String,
        succeeded: Bool,
        startedAt: TimeInterval,
        uiSnapshot: UIInspectionSnapshot?,
        llmUsage: LLMUsageStats? = nil
    ) {
        let elapsedMs = max(0, Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000.0).rounded()))
        let entry = LiveCommandLogEntry(
            rawTranscript: rawTranscript,
            correctedCommand: correctedCommand,
            appName: snapshot?.appName ?? uiSnapshot?.appName ?? "",
            appBundleId: snapshot?.appBundleId ?? uiSnapshot?.appBundleId ?? "",
            routerLayer: routerLayer,
            matchedTool: matchedTool,
            matchedSummary: matchedSummary,
            outcome: outcome,
            succeeded: succeeded,
            latencyMs: elapsedMs,
            uiElementsCount: uiSnapshot?.elements.count ?? 0,
            uiSampleLabels: uiSnapshot.map { UIInspectorEngine.extractTopBiasingLabels(from: $0, limit: 12) } ?? [],
            llmUsage: llmUsage
        )
        liveCommandLogs.insert(entry, at: 0)
        if liveCommandLogs.count > 30 {
            liveCommandLogs.removeLast(liveCommandLogs.count - 30)
        }
        Self.appendLiveCommandDiagnosticToFile(entry)
    }

    private static let liveLogQueue = DispatchQueue(label: "com.memeet.livelog", qos: .utility)

    private static func appendLiveCommandDiagnosticToFile(_ entry: LiveCommandLogEntry) {
        liveLogQueue.async {
            let fm = FileManager.default
            guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
                return
            }
            let dir = appSupport.appendingPathComponent("MeMeet", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let logURL = dir.appendingPathComponent("live-commands.log")

            let df = ISO8601DateFormatter()
            let status = entry.succeeded ? "OK" : "ERR"
            let usagePart: String
            if let u = entry.llmUsage {
                let cacheSuffix = u.cachedInputTokens > 0 ? "(cache=\(u.cachedInputTokens))" : ""
                usagePart = " tokens=\(u.inputTokens)in/\(u.outputTokens)out\(cacheSuffix)"
            } else {
                usagePart = ""
            }
            let labels = entry.uiSampleLabels.isEmpty
                ? ""
                : " | UI(\(entry.uiElementsCount)): \(entry.uiSampleLabels.prefix(12).joined(separator: ", "))"
            let line = "[\(df.string(from: entry.timestamp))] [\(status)] layer=\(entry.routerLayer) \(entry.latencyMs)ms\(usagePart) app=\(entry.appName) raw=\"\(entry.rawTranscript)\" cmd=\"\(entry.correctedCommand)\" tool=\(entry.matchedTool ?? "none") -> \(entry.outcome)\(labels)\n"

            var existingLines: [String] = []
            if let existing = try? String(contentsOf: logURL, encoding: .utf8) {
                existingLines = existing.components(separatedBy: .newlines).filter { !$0.isEmpty }
            }
            existingLines.append(line.trimmingCharacters(in: .newlines))
            if existingLines.count > 200 {
                existingLines.removeFirst(existingLines.count - 200)
            }
            let payload = existingLines.joined(separator: "\n") + "\n"
            try? payload.write(to: logURL, atomically: true, encoding: .utf8)
        }
    }

    func cancelPendingVoiceAction() {
        if isLiveActionActive {
            liveActionController?.resolveConfirmationFromUI(approved: false)
            return
        }
        if let runner = activeAgentRunner {
            pendingVoiceAction = nil
            runner.resumeCheckpoint(approved: false)
            return
        }
        guard !isExecutingVoiceAction else { return }
        pendingVoiceAction = nil
        activeUIInspectionSnapshot = nil
        smartFallbackRawText = nil
        smartFallbackBundleId = nil
        lastVoiceActionWasOffline = false
    }

    // MARK: - Live Action Mode (Continuous Hands-Free Pure Action Mode)

    func toggleLiveActionMode() {
        if isLiveActionActive {
            stopLiveActionMode(reason: .userHotkey)
        } else {
            startLiveActionMode()
        }
    }

    func startLiveActionMode() {
        guard !isLiveActionActive else { return }
        if isMeetingRecording {
            showHUDToast(tr("Stop meeting recording first", ru: "Сначала остановите запись созвона"))
            return
        }
        guard isEngineReady else {
            showHUDToast(tr("tinyasr model is still loading…", ru: "Модель tinyasr ещё загружается…"))
            return
        }
        if dictationPhase != .idle {
            cancelDictation()
        }

        editWatcher.stop()

        if !hasMicPermission {
            Task {
                let granted = await MicCapture.requestAccess()
                await MainActor.run {
                    self.hasMicPermission = granted
                    if granted {
                        self.startLiveActionInternal()
                    } else {
                        self.showHUDToast(self.tr("Microphone access required", ru: "Нужен доступ к микрофону"))
                    }
                }
            }
            return
        }

        startLiveActionInternal()
    }

    private func startLiveActionInternal() {
        guard !isLiveActionActive, !isMeetingRecording else { return }
        if dictationPhase != .idle {
            cancelDictation()
        }

        voiceCommandCard = nil
        voiceCommandCardCopied = false
        pendingVoiceAction = nil
        activeAgentProgress = nil
        activeUIInspectionSnapshot = nil
        voiceCommandStatusText = nil
        liveCommittedText = ""
        livePartialText = ""
        liveActionHistory = []
        pendingLiveCommandText = ""
        smartFallbackRawText = nil
        smartFallbackBundleId = nil
        lastVoiceActionWasOffline = false
        isExecutingVoiceAction = false
        waveformBars = Array(repeating: 0.16, count: 9)

        let config = LiveActionController.Configuration(
            inactivityTimeoutSeconds: Double(max(0, liveActionInactivityMinutes) * 60)
        )
        liveControllerToken &+= 1
        let token = liveControllerToken

        let controller = LiveActionController(configuration: config, onEvent: { [weak self] event in
            DispatchQueue.main.async {
                guard let self, self.liveControllerToken == token else { return }
                self.handleLiveControllerEvent(event)
            }
        })
        liveActionController = controller

        // Engage speaker echo cancellation (PBFDAF over SystemAudioTap) when appropriate
        // and observe built-in speaker <-> headphone route switches dynamically.
        outputRouteDetector.startObserving { [weak self] isBuiltIn in
            DispatchQueue.main.async {
                guard let self, self.isLiveActionActive else { return }
                self.refreshLiveEchoCancellation(isBuiltInSpeakers: isBuiltIn)
            }
        }
        refreshLiveEchoCancellation(forceActiveCheck: true)

        do {
            try micCapture.start()
        } catch {
            outputRouteDetector.stopObserving()
            teardownLiveEchoCancellation()
            liveControllerToken &+= 1
            controller.stop(reason: .error(error.localizedDescription))
            liveActionController = nil
            liveActionPhase = .inactive
            showHUDToast(error.localizedDescription, icon: "exclamationmark.triangle.fill")
            return
        }

        if liveActionDuckVolumePercent < 99.5 {
            volumeDucker.duck(to: Float(liveActionDuckVolumePercent / 100.0))
        }

        controller.start()
        liveActionPhase = .listening

        liveTickTimer?.invalidate()
        liveTickTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.liveActionController?.tick()
            }
        }
    }

    func stopLiveActionMode(reason: LiveActionStopReason = .userButton) {
        guard !isTearingDownLiveMode else { return }
        guard isLiveActionActive || liveActionController != nil || liveTickTimer != nil else { return }
        isTearingDownLiveMode = true
        defer { isTearingDownLiveMode = false }

        liveTickTimer?.invalidate()
        liveTickTimer = nil
        liveControllerToken &+= 1

        activeLiveCommandTask?.cancel()
        activeLiveCommandTask = nil
        activeLiveCommandGeneration &+= 1

        activeAgentRunner?.cancel()
        activeAgentTask?.cancel()
        activeAgentRunner = nil
        activeAgentTask = nil

        _ = UIInspectorEngine.releaseActiveHold()
        outputRouteDetector.stopObserving()
        teardownLiveEchoCancellation()
        volumeDucker.restore()

        micCapture.stop()
        activeSessionGeneration &+= 1
        asrWorker.cancelSession(newGeneration: activeSessionGeneration)

        pendingVoiceAction = nil
        activeAgentProgress = nil
        activeUIInspectionSnapshot = nil
        voiceCommandStatusText = nil
        liveCommittedText = ""
        livePartialText = ""
        pendingLiveCommandText = ""
        isExecutingVoiceAction = false
        lastVoiceActionWasOffline = false
        waveformBars = Array(repeating: 0.14, count: 9)

        if let controller = liveActionController, controller.isActive {
            controller.stop(reason: reason)
        }
        liveActionController = nil
        liveActionPhase = .inactive

        switch reason {
        case .inactivityTimeout:
            showHUDToast(
                tr("Live mode paused (inactivity)", ru: "Live-режим выключен (таймаут)"),
                icon: "moon.zzz.fill"
            )
        case .voiceCommand:
            showHUDToast(
                tr("Live mode off", ru: "Live-режим выключен"),
                icon: "waveform.slash"
            )
        case .error(let msg):
            showHUDToast(msg, icon: "exclamationmark.triangle.fill")
        case .userHotkey, .userButton:
            break
        }
    }

    func cancelCurrentLiveAction() {
        activeLiveCommandTask?.cancel()
        activeLiveCommandTask = nil
        activeLiveCommandGeneration &+= 1

        activeAgentRunner?.cancel()
        activeAgentTask?.cancel()
        activeAgentRunner = nil
        activeAgentTask = nil

        _ = UIInspectorEngine.releaseActiveHold()

        pendingVoiceAction = nil
        activeAgentProgress = nil
        activeUIInspectionSnapshot = nil
        isExecutingVoiceAction = false
        voiceCommandStatusText = nil

        if isLiveActionActive, let ctrl = liveActionController, ctrl.phase != .listening {
            ctrl.returnToListening()
        }
    }

    private func refreshLiveEchoCancellation(
        isBuiltInSpeakers: Bool? = nil,
        forceActiveCheck: Bool = false
    ) {
        guard forceActiveCheck || isLiveActionActive else {
            teardownLiveEchoCancellation()
            return
        }

        let shouldEnable: Bool
        switch liveActionEchoCancellationMode {
        case .off:
            shouldEnable = false
        case .alwaysOn:
            shouldEnable = true
        case .autoSpeakers:
            shouldEnable = isBuiltInSpeakers ?? AudioOutputRouteDetector.isUsingBuiltInSpeakers()
        }

        guard shouldEnable else {
            teardownLiveEchoCancellation()
            return
        }

        guard !isLiveEchoCancellationActive else { return }

        liveEchoCanceller.reset()
        let aec = liveEchoCanceller
        liveSystemTap.onAudioChunk = { samples in
            aec.feedFarEnd(samples)
        }
        do {
            try liveSystemTap.start()
            micCapture.audioPreprocessor = { samples in
                aec.processNearEnd(samples)
            }
            isLiveEchoCancellationActive = true
        } catch {
            // System Audio Recording permission may not be granted yet; fail gracefully so Live Mode still works.
            liveSystemTap.onAudioChunk = nil
            micCapture.audioPreprocessor = nil
            isLiveEchoCancellationActive = false
        }
    }

    private func teardownLiveEchoCancellation() {
        micCapture.audioPreprocessor = nil
        liveSystemTap.onAudioChunk = nil
        liveSystemTap.stop()
        liveEchoCanceller.reset()
        isLiveEchoCancellationActive = false
    }

    func releaseHeldUIElement() {
        if isLiveActionActive, let ctrl = liveActionController, case .holding = ctrl.phase {
            ctrl.releaseHoldFromUI()
            return
        }
        if let label = UIInspectorEngine.releaseActiveHold() {
            showHUDToast(tr("Released: \(label)", ru: "Отпущено: \(label)"), icon: "hand.raised.fill")
        }
    }

    private func resetLiveASRSession() {
        let snapshot = SmartContextReader.capture(
            includeScreenText: smartContextEnabled,
            includeSelection: false
        )
        let bundleId = snapshot.appBundleId.isEmpty ? nil : snapshot.appBundleId
        let terms = (try? database?.fetchTerms(forAppBundleId: bundleId, limit: 200)) ?? []
        let installedApps = PartialMatchResolver.cachedInstalledApps()
        let quickUI = UIInspectorEngine.captureFrontmostWindow(
            maxWindowElements: 30,
            maxMenuItems: 15,
            timeBudgetMs: 25
        )
        let uiLabels = UIInspectorEngine.extractTopBiasingLabels(from: quickUI, limit: 25)
        let phrases = LiveContextBiasingBuilder.buildPhrases(
            dictionaryTerms: terms,
            smartContext: smartContextEnabled ? snapshot : nil,
            speakerNames: speakerProfiles.map(\.name),
            shortcuts: availableShortcuts,
            installedApps: installedApps,
            uiLabels: uiLabels,
            maxPhrases: 185
        )

        activeSessionGeneration &+= 1
        asrWorker.resetLiveSession(
            generation: activeSessionGeneration,
            languageMode: languageMode,
            phrases: phrases,
            snapshot: snapshot
        )
    }

    private func handleLiveControllerEvent(_ event: LiveActionControllerEvent) {
        switch event {
        case .phaseChanged(let phase):
            self.liveActionPhase = phase
            switch phase {
            case .processing:
                self.voiceCommandStatusText = tr("Thinking…", ru: "Думаю…")
            case .acting(let summary, _, _):
                self.voiceCommandStatusText = summary.isEmpty ? nil : summary
            case .listening, .inactive, .awaitingConfirmation, .holding:
                self.voiceCommandStatusText = nil
            }

        case .resetASRSession:
            self.liveCommittedText = ""
            self.livePartialText = ""
            self.resetLiveASRSession()

        case .historyUpdated(let entries):
            self.liveActionHistory = entries

        case .dispatchCommand(let cmd):
            self.executeLiveActionCommand(cmd)

        case .confirmationResolved(let approved, let viaVoice):
            if approved {
                if let plan = pendingVoiceAction {
                    recordLearnedAliasIfApplicable(from: plan, selectedIndex: nil)
                }
                if let runner = activeAgentRunner {
                    let confirmed = pendingVoiceAction?.confirmedPlan()
                    pendingVoiceAction = nil
                    runner.resumeCheckpoint(approved: true, overridePlan: confirmed)
                } else if let plan = pendingVoiceAction {
                    pendingVoiceAction = nil
                    runLiveSingleAction(plan.confirmedPlan(), command: pendingLiveCommandText)
                }
            } else {
                LiveSoundCuePlayer.play(.actionErrorOrCancel, enabled: liveActionSoundCuesEnabled)
                if let runner = activeAgentRunner {
                    pendingVoiceAction = nil
                    runner.resumeCheckpoint(approved: false)
                } else {
                    pendingVoiceAction = nil
                    activeUIInspectionSnapshot = nil
                }
                showHUDToast(
                    tr(
                        viaVoice ? "Cancelled by voice" : "Cancelled",
                        ru: viaVoice ? "Отменено голосом" : "Отменено"
                    ),
                    icon: "xmark.circle"
                )
            }

        case .confirmationOptionSelected(let index, _):
            if let plan = pendingVoiceAction {
                recordLearnedAliasIfApplicable(from: plan, selectedIndex: index)
            }
            if let runner = activeAgentRunner {
                let chosen = pendingVoiceAction?.confirmedPlan(selectingOptionIndex: index)
                pendingVoiceAction = nil
                runner.resumeCheckpoint(approved: true, overridePlan: chosen)
            } else if let plan = pendingVoiceAction {
                pendingVoiceAction = nil
                runLiveSingleAction(
                    plan.confirmedPlan(selectingOptionIndex: index),
                    command: pendingLiveCommandText
                )
            }

        case .bargeInCancelled:
            LiveSoundCuePlayer.play(.actionErrorOrCancel, enabled: liveActionSoundCuesEnabled)
            _ = UIInspectorEngine.releaseActiveHold()
            activeLiveCommandTask?.cancel()
            activeLiveCommandTask = nil
            activeLiveCommandGeneration &+= 1
            activeAgentRunner?.cancel()
            activeAgentTask?.cancel()
            activeAgentRunner = nil
            activeAgentTask = nil
            pendingVoiceAction = nil
            activeAgentProgress = nil
            activeUIInspectionSnapshot = nil
            isExecutingVoiceAction = false
            voiceCommandStatusText = nil
            showHUDToast(tr("Stopped", ru: "Остановлено"), icon: "stop.circle")

        case .releaseHeldUI(let label, let viaVoice, let timedOut):
            let releasedLabel = UIInspectorEngine.releaseActiveHold() ?? label
            LiveSoundCuePlayer.play(
                timedOut ? .actionErrorOrCancel : .actionSuccess,
                enabled: liveActionSoundCuesEnabled
            )
            let msg: String
            if timedOut {
                msg = tr("Auto-released: \(releasedLabel)", ru: "Авто-отпускание: \(releasedLabel)")
            } else {
                msg = tr("Released: \(releasedLabel)", ru: "Отпущено: \(releasedLabel)")
            }
            appendLiveCommandLog(
                rawTranscript: viaVoice ? "отпусти" : (timedOut ? "timeout" : "release"),
                correctedCommand: viaVoice ? "отпусти" : (timedOut ? "timeout" : "release"),
                snapshot: activeContextSnapshot,
                routerLayer: "hold_release",
                matchedTool: "release_ui_element",
                matchedSummary: tr("Release \"\(releasedLabel)\"", ru: "Отпустить «\(releasedLabel)»"),
                outcome: msg,
                succeeded: !timedOut,
                startedAt: ProcessInfo.processInfo.systemUptime,
                uiSnapshot: nil
            )
            showHUDToast(msg, icon: "hand.raised.fill")

        case .stopped(let reason):
            if !isTearingDownLiveMode {
                stopLiveActionMode(reason: reason)
            }
        }
    }

    private func executeLiveActionCommand(_ rawCommand: String) {
        guard isLiveActionActive else { return }

        // Dismiss any previous answer card when a new live command starts
        voiceCommandCard = nil
        voiceCommandCardCopied = false

        activeLiveCommandTask?.cancel()
        activeLiveCommandTask = nil
        activeLiveCommandGeneration &+= 1
        let cmdGen = activeLiveCommandGeneration
        let cmdStartedAt = ProcessInfo.processInfo.systemUptime

        let snapshot = SmartContextReader.capture(includeScreenText: true, includeSelection: true)
        let bundleId = snapshot.appBundleId.isEmpty ? nil : snapshot.appBundleId
        let pairs = (try? database?.fetchCorrections(forAppBundleId: bundleId, onlyAutoApply: true)) ?? []
        let correctedCommand = DiffLearningEngine.applyCorrections(to: rawCommand, pairs: pairs).text
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !correctedCommand.isEmpty else {
            liveActionController?.returnToListening()
            return
        }

        LiveSoundCuePlayer.play(.commandAccepted, enabled: liveActionSoundCuesEnabled)

        pendingLiveCommandText = correctedCommand
        activeContextSnapshot = snapshot
        activeUIInspectionSnapshot = nil
        lastVoiceActionWasOffline = false

        let cfg = llmConfig
        let apiKey = cloudAPIKey
        let terms = dictionaryTerms.map(\.phrase)
        let service = llmService
        let db = database
        let knownSpeakers = speakerProfiles.map(\.name)
        let recentTitles = meetings.prefix(15).map(\.title)
        let semanticEmbedder = asrWorker.currentSemanticEmbedder()

        let leadIn = PartialMatchResolver.stripConversationalLeadIns(correctedCommand)
        let routableCommand = leadIn.cleaned.isEmpty ? correctedCommand : leadIn.cleaned
        let preferCurrentAppUI = leadIn.preferCurrentAppUI

        // 1. Instant zero-LLM deterministic navigation commands (scroll, hotkeys, mute)
        if let navPlan = LocalIntentRouter.matchFastNavigationAction(command: routableCommand) {
            lastVoiceActionWasOffline = true
            dispatchLiveSingleActionPlan(
                navPlan,
                command: correctedCommand,
                rawTranscript: rawCommand,
                routerLayer: "fast_nav",
                startedAt: cmdStartedAt
            )
            return
        }

        // 2. Instant background media controls & relative volume (works even when Spotify/Music is in background!)
        if let mediaPlan = MediaAndWindowEngine.matchMediaOrVolumeCommand(routableCommand) {
            lastVoiceActionWasOffline = true
            dispatchLiveSingleActionPlan(
                mediaPlan,
                command: correctedCommand,
                rawTranscript: rawCommand,
                routerLayer: "media",
                startedAt: cmdStartedAt
            )
            return
        }

        // 3. Multi-step macOS Agent loop when command spans multiple steps
        if UIInspectorEngine.looksLikeMultiStepCommand(routableCommand), cfg.voiceCommandMode != .off {
            var preloadedMeetings: [RetrievedMeetingContext] = []
            var meetingCatalog: [MeetingCatalogItem] = []
            if cfg.voiceCommandUseMeetings, let db {
                meetingCatalog = MeetingContextRetriever.recentCatalog(database: db, limit: 8)
                if MeetingContextRetriever.shouldPreloadMeetings(
                    command: correctedCommand,
                    selectedText: snapshot.selectedText,
                    knownSpeakers: knownSpeakers,
                    recentMeetingTitles: recentTitles
                ) {
                    preloadedMeetings = MeetingContextRetriever.retrieve(
                        query: correctedCommand,
                        selectedText: snapshot.selectedText,
                        database: db,
                        embedder: semanticEmbedder
                    )
                }
            }
            let fetchById: (@Sendable (Int64) -> RetrievedMeetingContext?)?
            if cfg.voiceCommandUseMeetings, let db {
                fetchById = { meetingId in
                    MeetingContextRetriever.fetchMeetingDetail(meetingId: meetingId, database: db)
                }
            } else {
                fetchById = nil
            }
            appendLiveCommandLog(
                rawTranscript: rawCommand,
                correctedCommand: correctedCommand,
                snapshot: snapshot,
                routerLayer: "multi_step",
                matchedTool: "agent",
                matchedSummary: correctedCommand,
                outcome: "Started multi-step agent",
                succeeded: true,
                startedAt: cmdStartedAt,
                uiSnapshot: nil
            )
            runMultiStepAgent(
                goal: correctedCommand,
                preloadedMeetings: preloadedMeetings,
                meetingCatalog: meetingCatalog,
                fetchById: fetchById,
                isLiveActionMode: true,
                liveSessionHistory: liveActionHistory
            )
            return
        }

        let installedApps = PartialMatchResolver.cachedInstalledApps()
        let installedAppNames = installedApps.isEmpty ? LocalIntentRouter.commonMacApps : installedApps.map(\.name)

        // 4. Learned action aliases (confirmed partial matches run immediately without re-prompting!)
        if !preferCurrentAppUI,
           let aliasPlan = PartialMatchResolver.resolveLearnedAlias(
               command: routableCommand,
               aliases: learnedActionAliases,
               appBundleId: bundleId,
               installedApps: installedApps,
               uiSnapshot: nil,
               shortcuts: availableShortcuts
           ) {
            lastVoiceActionWasOffline = true
            dispatchLiveSingleActionPlan(
                aliasPlan,
                command: correctedCommand,
                rawTranscript: rawCommand,
                routerLayer: "alias_memory",
                startedAt: cmdStartedAt
            )
            return
        }

        // 5. Exact or partial-substring app match against real installed macOS apps
        if !preferCurrentAppUI,
           let appPlan = PartialMatchResolver.matchExplicitAppCommand(
               command: routableCommand,
               installedApps: installedApps
           ) {
            lastVoiceActionWasOffline = true
            dispatchLiveSingleActionPlan(
                appPlan,
                command: correctedCommand,
                rawTranscript: rawCommand,
                routerLayer: appPlan.partialMatch != nil ? "partial_match" : "app_match",
                startedAt: cmdStartedAt
            )
            return
        }

        // 6. Instant local System-1 CoreML router (open_app, toggle_mute, Apple Shortcuts)
        if !preferCurrentAppUI,
           let router = asrWorker.currentIntentRouter(),
           let fastMatch = router.matchFastLocalAction(
               command: routableCommand,
               shortcuts: availableShortcuts,
               installedApps: installedAppNames
           ) {
            lastVoiceActionWasOffline = true
            dispatchLiveSingleActionPlan(
                fastMatch.plan,
                command: correctedCommand,
                rawTranscript: rawCommand,
                routerLayer: "coreml_action",
                startedAt: cmdStartedAt
            )
            return
        }

        // 7. Frontmost UI inspection + fast in-app search + CoreML UI + learned UI aliases + partial UI match
        var uiSnapshot: UIInspectionSnapshot? = nil
        let captured = UIInspectorEngine.captureFrontmostWindow()
        if !captured.isEmpty {
            uiSnapshot = captured
            activeUIInspectionSnapshot = captured

            if let searchPlan = MediaAndWindowEngine.matchFastInAppSearchCommand(
                routableCommand,
                appBundleId: captured.appBundleId,
                uiSnapshot: captured
            ) {
                lastVoiceActionWasOffline = true
                dispatchLiveSingleActionPlan(
                    searchPlan,
                    command: correctedCommand,
                    rawTranscript: rawCommand,
                    routerLayer: "local_search",
                    startedAt: cmdStartedAt
                )
                return
            }

            if let uiAliasPlan = PartialMatchResolver.resolveLearnedAlias(
                command: routableCommand,
                aliases: learnedActionAliases,
                appBundleId: bundleId,
                installedApps: installedApps,
                uiSnapshot: captured,
                shortcuts: availableShortcuts
            ) {
                lastVoiceActionWasOffline = true
                dispatchLiveSingleActionPlan(
                    uiAliasPlan,
                    command: correctedCommand,
                    rawTranscript: rawCommand,
                    routerLayer: "alias_memory",
                    startedAt: cmdStartedAt
                )
                return
            }

            if let router = asrWorker.currentIntentRouter(),
               let fastUI = router.matchFastUIElement(command: routableCommand, uiSnapshot: captured) {
                lastVoiceActionWasOffline = true
                dispatchLiveSingleActionPlan(
                    fastUI.plan,
                    command: correctedCommand,
                    rawTranscript: rawCommand,
                    routerLayer: "coreml_ui",
                    startedAt: cmdStartedAt
                )
                return
            }
        }

        if let partialPlan = PartialMatchResolver.matchOrSuggestAction(
            command: routableCommand,
            installedApps: installedApps,
            shortcuts: availableShortcuts,
            uiSnapshot: uiSnapshot,
            allowBareUIMatch: true,
            skipAppOpenMatch: preferCurrentAppUI
        ) {
            lastVoiceActionWasOffline = true
            dispatchLiveSingleActionPlan(
                partialPlan,
                command: correctedCommand,
                rawTranscript: rawCommand,
                routerLayer: "partial_match",
                startedAt: cmdStartedAt
            )
            return
        }

        // 8. Async deeper resolution: background Window/Browser-Tab switching + Deep Query-Guided AX Search + LLM fallback
        let normalizedForWindowCheck = PartialMatchResolver.normalize(routableCommand)
        let wantsWindowOrTabSwitch = normalizedForWindowCheck.contains("окно")
            || normalizedForWindowCheck.contains("вкладк")
            || normalizedForWindowCheck.contains("window")
            || normalizedForWindowCheck.contains("tab")
        let deepQueryInfo = PartialMatchResolver.extractUIQuery(from: routableCommand, allowBare: true)

        let shortcutsSnapshot = availableShortcuts
        let enabledMCPIds = Set(mcpServers.filter(\.isEnabled).map(\.id))
        let mcpToolsSnapshot = discoveredMCPTools.filter { enabledMCPIds.contains($0.serverId) }
        let finalUISnapshot = uiSnapshot
        let historySnapshot = liveActionHistory

        activeLiveCommandTask = Task { @MainActor [weak self] in
            guard let self else { return }

            // 8a. Cross-window & background browser tab matching ("переключись на окно memeet", "вкладка гитхаб")
            if wantsWindowOrTabSwitch {
                let openWindows = MediaAndWindowEngine.discoverOpenWindows()
                let browserTabs = await MediaAndWindowEngine.discoverBrowserTabs()
                guard !Task.isCancelled, self.activeLiveCommandGeneration == cmdGen, self.isLiveActionActive else { return }
                let allCandidates = openWindows + browserTabs
                if let winPlan = MediaAndWindowEngine.matchWindowOrBrowserTabCommand(
                    routableCommand,
                    candidates: allCandidates
                ) {
                    self.activeLiveCommandTask = nil
                    self.lastVoiceActionWasOffline = true
                    self.dispatchLiveSingleActionPlan(
                        winPlan,
                        command: correctedCommand,
                        rawTranscript: rawCommand,
                        routerLayer: "window_switch",
                        startedAt: cmdStartedAt
                    )
                    return
                }
            }

            // 8b. Deep Query-Guided AX Search (up to 3600 nodes / 180ms) for heavy Electron/Chrome/Spotify trees
            if let qInfo = deepQueryInfo {
                let deepSnap = await Task.detached(priority: .userInitiated) {
                    UIInspectorEngine.searchFrontmostWindow(
                        query: qInfo.query,
                        preferTab: qInfo.preferTab,
                        preferMenu: qInfo.preferMenu
                    )
                }.value
                guard !Task.isCancelled, self.activeLiveCommandGeneration == cmdGen, self.isLiveActionActive else { return }
                if !deepSnap.isEmpty {
                    self.activeUIInspectionSnapshot = deepSnap
                    if let deepAlias = PartialMatchResolver.resolveLearnedAlias(
                        command: routableCommand,
                        aliases: self.learnedActionAliases,
                        appBundleId: bundleId,
                        installedApps: installedApps,
                        uiSnapshot: deepSnap,
                        shortcuts: shortcutsSnapshot
                    ) {
                        self.activeLiveCommandTask = nil
                        self.lastVoiceActionWasOffline = true
                        self.dispatchLiveSingleActionPlan(
                            deepAlias,
                            command: correctedCommand,
                            rawTranscript: rawCommand,
                            routerLayer: "deep_ax",
                            startedAt: cmdStartedAt
                        )
                        return
                    }
                    if let deepProposal = PartialMatchResolver.makePartialUIProposalPlan(
                        query: qInfo.query,
                        matches: Array(deepSnap.elements.prefix(4)),
                        commandText: correctedCommand,
                        hold: PartialMatchResolver.isHoldUICommand(routableCommand)
                    ) {
                        self.activeLiveCommandTask = nil
                        self.lastVoiceActionWasOffline = true
                        self.dispatchLiveSingleActionPlan(
                            deepProposal,
                            command: correctedCommand,
                            rawTranscript: rawCommand,
                            routerLayer: "deep_ax",
                            startedAt: cmdStartedAt
                        )
                        return
                    }
                }
            }

            // 8c. LLM fallback (Pure Action Mode with Live Session History — NEVER pastes raw dictation)
            guard cfg.voiceCommandMode != .off else {
                self.activeLiveCommandTask = nil
                self.appendLiveCommandLog(
                    rawTranscript: rawCommand,
                    correctedCommand: correctedCommand,
                    snapshot: snapshot,
                    routerLayer: "none",
                    matchedTool: nil,
                    matchedSummary: correctedCommand,
                    outcome: "No offline match & LLM disabled",
                    succeeded: false,
                    startedAt: cmdStartedAt,
                    uiSnapshot: finalUISnapshot
                )
                LiveSoundCuePlayer.play(.actionErrorOrCancel, enabled: self.liveActionSoundCuesEnabled)
                self.showHUDToast(
                    self.tr(
                        "No local match · Enable LLM in Settings → AI",
                        ru: "Не найдено локально · Включите LLM в Настройках"
                    ),
                    icon: "sparkles"
                )
                self.liveActionController?.returnToListening()
                return
            }

            var preloadedMeetings: [RetrievedMeetingContext] = []
            var meetingCatalog: [MeetingCatalogItem] = []
            let looksPureUI = UIInspectorEngine.looksLikeUICommand(routableCommand)
            if cfg.voiceCommandUseMeetings, let db {
                let wantsMeetingContext = MeetingContextRetriever.shouldPreloadMeetings(
                    command: correctedCommand,
                    selectedText: snapshot.selectedText,
                    knownSpeakers: knownSpeakers,
                    recentMeetingTitles: recentTitles
                )
                // Save ~200+ prompt tokens on plain UI commands by omitting the recent meetings catalog
                // unless the utterance actually references meetings/speakers or is an open-ended question.
                if wantsMeetingContext {
                    meetingCatalog = MeetingContextRetriever.recentCatalog(database: db, limit: 8)
                    self.voiceCommandStatusText = self.tr("Checking meetings…", ru: "Ищу по созвонам…")
                    preloadedMeetings = MeetingContextRetriever.retrieve(
                        query: correctedCommand,
                        selectedText: snapshot.selectedText,
                        database: db,
                        embedder: semanticEmbedder
                    )
                } else if !looksPureUI {
                    meetingCatalog = MeetingContextRetriever.recentCatalog(database: db, limit: 8)
                    self.voiceCommandStatusText = self.tr("Thinking…", ru: "Думаю…")
                } else {
                    self.voiceCommandStatusText = self.tr("Thinking…", ru: "Думаю…")
                }
            } else {
                self.voiceCommandStatusText = self.tr("Thinking…", ru: "Думаю…")
            }

            let fetchById: (@Sendable (Int64) -> RetrievedMeetingContext?)?
            if cfg.voiceCommandUseMeetings, let db {
                fetchById = { meetingId in
                    MeetingContextRetriever.fetchMeetingDetail(meetingId: meetingId, database: db)
                }
            } else {
                fetchById = nil
            }

            do {
                let result = try await service.runVoiceCommand(
                    command: correctedCommand,
                    context: snapshot,
                    meetingContexts: preloadedMeetings,
                    meetingCatalog: meetingCatalog,
                    dictionaryTerms: terms,
                    config: cfg,
                    apiKey: apiKey,
                    availableShortcuts: shortcutsSnapshot,
                    availableMCPTools: mcpToolsSnapshot,
                    uiSnapshot: finalUISnapshot,
                    fetchMeetingById: fetchById,
                    onStatusUpdate: { [weak self] status in
                        DispatchQueue.main.async {
                            guard let self, self.activeLiveCommandGeneration == cmdGen, self.isLiveActionActive else { return }
                            self.voiceCommandStatusText = status
                        }
                    },
                    liveSessionHistory: historySnapshot,
                    isLiveActionMode: true
                )
                guard !Task.isCancelled, self.activeLiveCommandGeneration == cmdGen, self.isLiveActionActive else { return }
                self.activeLiveCommandTask = nil

                if result.mode == .action, let plan = result.actionPlan {
                    self.dispatchLiveSingleActionPlan(
                        plan,
                        command: correctedCommand,
                        rawTranscript: rawCommand,
                        routerLayer: "llm",
                        startedAt: cmdStartedAt,
                        llmUsage: result.llmUsage
                    )
                } else {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(result.outputText, forType: .string)
                    self.voiceCommandCardCopied = true
                    self.voiceCommandCard = result
                    LiveSoundCuePlayer.play(.actionSuccess, enabled: self.liveActionSoundCuesEnabled)
                    self.appendLiveCommandLog(
                        rawTranscript: rawCommand,
                        correctedCommand: correctedCommand,
                        snapshot: snapshot,
                        routerLayer: "llm",
                        matchedTool: "answer",
                        matchedSummary: correctedCommand,
                        outcome: String(result.outputText.prefix(80)),
                        succeeded: true,
                        startedAt: cmdStartedAt,
                        uiSnapshot: finalUISnapshot,
                        llmUsage: result.llmUsage
                    )
                    self.liveActionController?.completeCommand(
                        command: correctedCommand,
                        tool: "answer",
                        summary: correctedCommand,
                        outcome: String(result.outputText.prefix(80)),
                        succeeded: true
                    )
                }
            } catch {
                guard !Task.isCancelled, self.activeLiveCommandGeneration == cmdGen else { return }
                self.activeLiveCommandTask = nil
                LiveSoundCuePlayer.play(.actionErrorOrCancel, enabled: self.liveActionSoundCuesEnabled)
                self.appendLiveCommandLog(
                    rawTranscript: rawCommand,
                    correctedCommand: correctedCommand,
                    snapshot: snapshot,
                    routerLayer: "llm",
                    matchedTool: "error",
                    matchedSummary: correctedCommand,
                    outcome: error.localizedDescription,
                    succeeded: false,
                    startedAt: cmdStartedAt,
                    uiSnapshot: finalUISnapshot
                )
                self.showHUDToast(error.localizedDescription, icon: "exclamationmark.triangle.fill")
                if self.isLiveActionActive {
                    self.liveActionController?.completeCommand(
                        command: correctedCommand,
                        tool: "error",
                        summary: correctedCommand,
                        outcome: error.localizedDescription,
                        succeeded: false
                    )
                }
            }
        }
    }

    private func dispatchLiveSingleActionPlan(
        _ plan: VoiceActionPlan,
        command: String,
        rawTranscript: String? = nil,
        routerLayer: String = "action",
        startedAt: TimeInterval = ProcessInfo.processInfo.systemUptime,
        llmUsage: LLMUsageStats? = nil
    ) {
        liveCmdLastRaw = rawTranscript ?? command
        liveCmdLastLayer = routerLayer
        liveCmdLastStartedAt = startedAt
        liveCmdLastUsage = llmUsage

        if plan.partialMatch != nil || (plan.risk == .medium && llmConfig.voiceCommandConfirmActions) {
            pendingVoiceAction = plan
            LiveSoundCuePlayer.play(.confirmationPrompt, enabled: liveActionSoundCuesEnabled)
            liveActionController?.enterConfirmation(plan: plan)
        } else {
            runLiveSingleAction(plan, command: command)
        }
    }

    private var liveCmdLastRaw: String = ""
    private var liveCmdLastLayer: String = "action"
    private var liveCmdLastStartedAt: TimeInterval = 0
    private var liveCmdLastUsage: LLMUsageStats? = nil

    private func runLiveSingleAction(_ plan: VoiceActionPlan, command: String) {
        let cmdGen = activeLiveCommandGeneration
        let serversSnapshot = mcpServers
        let uiSnap = activeUIInspectionSnapshot
        let ctxSnap = activeContextSnapshot
        let wasOffline = lastVoiceActionWasOffline
        let shortcutsSnapshot = availableShortcuts
        let installedAppsSnapshot = PartialMatchResolver.cachedInstalledApps()
        let logRaw = liveCmdLastRaw.isEmpty ? command : liveCmdLastRaw
        let logLayer = liveCmdLastLayer
        let logStartedAt = liveCmdLastStartedAt > 0 ? liveCmdLastStartedAt : ProcessInfo.processInfo.systemUptime
        let logUsage = liveCmdLastUsage

        if plan.tool == "set_volume" || plan.tool == "adjust_volume" {
            // Respect user's explicit voice volume change instead of reverting it on Live Mode exit.
            volumeDucker.abandonSavedRestore()
        }

        isExecutingVoiceAction = true
        liveActionController?.beginActing(summary: plan.summary)

        activeLiveCommandTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let outcome = try await VoiceActionEngine.execute(
                    plan: plan,
                    mcpServers: serversSnapshot,
                    uiSnapshot: uiSnap,
                    installedApps: installedAppsSnapshot,
                    availableShortcuts: shortcutsSnapshot,
                    isLiveActionMode: true
                )
                guard !Task.isCancelled, self.activeLiveCommandGeneration == cmdGen else { return }
                self.activeLiveCommandTask = nil
                self.isExecutingVoiceAction = false
                self.pendingVoiceAction = nil
                self.activeUIInspectionSnapshot = nil
                self.lastVoiceActionWasOffline = false

                LiveSoundCuePlayer.play(.actionSuccess, enabled: self.liveActionSoundCuesEnabled)
                self.appendLiveCommandLog(
                    rawTranscript: logRaw,
                    correctedCommand: command,
                    snapshot: ctxSnap,
                    routerLayer: logLayer,
                    matchedTool: plan.tool,
                    matchedSummary: plan.summary,
                    outcome: outcome.toastMessage,
                    succeeded: true,
                    startedAt: logStartedAt,
                    uiSnapshot: uiSnap,
                    llmUsage: logUsage
                )

                if let heldLabel = outcome.startedHoldLabel {
                    if self.isLiveActionActive {
                        self.liveActionController?.beginHolding(label: heldLabel)
                    }
                    return
                }

                if let cardOutput = outcome.cardOutput, !cardOutput.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cardOutput, forType: .string)
                    self.voiceCommandCardCopied = true
                    self.voiceCommandCard = VoiceCommandResult(
                        commandText: plan.summary,
                        outputText: cardOutput,
                        mode: .answerCard,
                        referencedMeetings: plan.referencedMeetings,
                        usedMeetingsContext: !plan.referencedMeetings.isEmpty
                    )
                } else {
                    self.showHUDToast(
                        wasOffline ? "⚡ \(outcome.toastMessage)" : outcome.toastMessage,
                        icon: plan.iconName
                    )
                }

                if self.isLiveActionActive {
                    self.liveActionController?.completeCommand(
                        command: command,
                        tool: plan.tool,
                        summary: plan.summary,
                        outcome: outcome.toastMessage,
                        succeeded: true
                    )
                }
            } catch VoiceActionError.partialMatchConfirmationRequired(let suggestedPlan) {
                guard !Task.isCancelled, self.activeLiveCommandGeneration == cmdGen else { return }
                self.activeLiveCommandTask = nil
                self.isExecutingVoiceAction = false
                self.pendingVoiceAction = suggestedPlan
                LiveSoundCuePlayer.play(.confirmationPrompt, enabled: self.liveActionSoundCuesEnabled)
                if self.isLiveActionActive {
                    self.liveActionController?.enterConfirmation(plan: suggestedPlan)
                }
            } catch {
                guard !Task.isCancelled, self.activeLiveCommandGeneration == cmdGen else { return }
                self.activeLiveCommandTask = nil
                self.isExecutingVoiceAction = false
                self.pendingVoiceAction = nil
                self.activeUIInspectionSnapshot = nil
                self.lastVoiceActionWasOffline = false
                LiveSoundCuePlayer.play(.actionErrorOrCancel, enabled: self.liveActionSoundCuesEnabled)
                self.appendLiveCommandLog(
                    rawTranscript: logRaw,
                    correctedCommand: command,
                    snapshot: ctxSnap,
                    routerLayer: logLayer,
                    matchedTool: plan.tool,
                    matchedSummary: plan.summary,
                    outcome: error.localizedDescription,
                    succeeded: false,
                    startedAt: logStartedAt,
                    uiSnapshot: uiSnap
                )
                self.showHUDToast(error.localizedDescription, icon: "exclamationmark.triangle.fill")
                if self.isLiveActionActive {
                    self.liveActionController?.completeCommand(
                        command: command,
                        tool: plan.tool,
                        summary: plan.summary,
                        outcome: error.localizedDescription,
                        succeeded: false
                    )
                }
            }
        }
    }

    func cancelActiveAgent() {
        activeAgentRunner?.cancel()
        activeAgentTask?.cancel()
        activeAgentRunner = nil
        activeAgentTask = nil
        pendingVoiceAction = nil
        activeAgentProgress = nil
        activeUIInspectionSnapshot = nil
        isExecutingVoiceAction = false
    }

    private func runMultiStepAgent(
        goal: String,
        preloadedMeetings: [RetrievedMeetingContext],
        meetingCatalog: [MeetingCatalogItem],
        fetchById: (@Sendable (Int64) -> RetrievedMeetingContext?)?,
        isLiveActionMode: Bool = false,
        liveSessionHistory: [LiveActionHistoryEntry] = []
    ) {
        cancelActiveAgent()

        if !isLiveActionMode {
            dictationPhase = .idle
            activeDictationIntent = .dictate
            voiceCommandStatusText = nil
            voiceCommandSelectionChars = 0
            liveCommittedText = ""
            livePartialText = ""
            waveformBars = Array(repeating: 0.14, count: 9)
        }
        lastVoiceActionWasOffline = false

        let cfg = llmConfig
        let apiKey = cloudAPIKey
        let service = llmService
        let shortcutsSnapshot = availableShortcuts
        let serversSnapshot = mcpServers
        let enabledMCPIds = Set(serversSnapshot.filter(\.isEnabled).map(\.id))
        let mcpToolsSnapshot = discoveredMCPTools.filter { enabledMCPIds.contains($0.serverId) }

        let runner = MultiStepAgentRunner(
            observeUI: {
                await MainActor.run {
                    UIInspectorEngine.captureFrontmostWindow()
                }
            },
            planTurn: { goal, stepIndex, maxSteps, history, uiSnapshot, meetings in
                try await service.planNextAgentTurn(
                    goal: goal,
                    stepIndex: stepIndex,
                    maxSteps: maxSteps,
                    history: history,
                    uiSnapshot: uiSnapshot,
                    meetingContexts: meetings,
                    meetingCatalog: meetingCatalog,
                    availableShortcuts: shortcutsSnapshot,
                    availableMCPTools: mcpToolsSnapshot,
                    config: cfg,
                    apiKey: apiKey,
                    liveSessionHistory: liveSessionHistory,
                    isLiveActionMode: isLiveActionMode
                )
            },
            executeAction: { plan, uiSnapshot in
                try await VoiceActionEngine.execute(
                    plan: plan,
                    mcpServers: serversSnapshot,
                    uiSnapshot: uiSnapshot,
                    installedApps: PartialMatchResolver.cachedInstalledApps(),
                    availableShortcuts: shortcutsSnapshot
                )
            },
            fetchMeetingById: fetchById
        )

        activeAgentRunner = runner
        activeAgentProgress = AgentProgressState(
            goal: goal,
            currentStep: 1,
            maxSteps: 6,
            statusText: tr("Starting agent…", ru: "Запускаю агента…")
        )
        if isLiveActionMode {
            liveActionController?.beginActing(
                summary: tr("Starting agent…", ru: "Запускаю агента…"),
                step: 1,
                maxSteps: 6
            )
        }

        activeAgentTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await runner.run(
                goal: goal,
                maxSteps: 6,
                confirmActions: cfg.voiceCommandConfirmActions,
                initialMeetings: preloadedMeetings
            ) { [weak self] event in
                DispatchQueue.main.async {
                    guard let self, self.activeAgentRunner === runner else { return }
                    self.handleAgentEvent(event)
                }
            }
        }
    }

    private func handleAgentEvent(_ event: AgentStepEvent) {
        switch event {
        case .started(let goal, let maxSteps):
            activeAgentProgress = AgentProgressState(
                goal: goal,
                currentStep: 1,
                maxSteps: maxSteps,
                statusText: tr("Starting…", ru: "Запускаю…"),
                completedSteps: []
            )

        case .observing(let step, let maxSteps, let appName):
            let prev = activeAgentProgress?.completedSteps ?? []
            let goal = activeAgentProgress?.goal ?? ""
            let label = appName.isEmpty
                ? tr("Inspecting screen…", ru: "Смотрю экран…")
                : tr("Inspecting \(appName)…", ru: "Смотрю \(appName)…")
            activeAgentProgress = AgentProgressState(
                goal: goal,
                currentStep: step,
                maxSteps: maxSteps,
                statusText: label,
                completedSteps: prev
            )
            if isLiveActionActive {
                liveActionController?.beginActing(summary: label, step: step, maxSteps: maxSteps)
            }

        case .executing(let step, let maxSteps, let plan):
            pendingVoiceAction = nil
            let prev = activeAgentProgress?.completedSteps ?? []
            let goal = activeAgentProgress?.goal ?? ""
            activeAgentProgress = AgentProgressState(
                goal: goal,
                currentStep: step,
                maxSteps: maxSteps,
                statusText: plan.summary,
                completedSteps: prev
            )
            if isLiveActionActive {
                liveActionController?.beginActing(summary: plan.summary, step: step, maxSteps: maxSteps)
            }

        case .stepCompleted(let record):
            if let cur = activeAgentProgress {
                activeAgentProgress = AgentProgressState(
                    goal: cur.goal,
                    currentStep: cur.currentStep,
                    maxSteps: cur.maxSteps,
                    statusText: record.outcome,
                    completedSteps: cur.completedSteps + [record]
                )
            }

        case .checkpointRequired(let step, let maxSteps, let plan):
            let prev = activeAgentProgress?.completedSteps ?? []
            let goal = activeAgentProgress?.goal ?? plan.commandText
            activeAgentProgress = AgentProgressState(
                goal: goal,
                currentStep: step,
                maxSteps: maxSteps,
                statusText: plan.summary,
                completedSteps: prev
            )
            pendingVoiceAction = plan
            if isLiveActionActive {
                liveActionController?.enterConfirmation(plan: plan)
            }

        case .finished(let message, let steps, let cardOutput):
            let goal = activeAgentProgress?.goal ?? message
            activeAgentRunner = nil
            activeAgentTask = nil
            pendingVoiceAction = nil
            activeAgentProgress = nil
            activeUIInspectionSnapshot = nil
            smartFallbackRawText = nil
            smartFallbackBundleId = nil
            if let cardOutput, !cardOutput.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(cardOutput, forType: .string)
                voiceCommandCardCopied = true
                voiceCommandCard = VoiceCommandResult(
                    commandText: goal,
                    outputText: cardOutput,
                    mode: .answerCard
                )
            } else {
                showHUDToast(message, icon: "sparkles")
            }
            if isLiveActionActive {
                liveActionController?.completeCommand(
                    command: goal,
                    tool: steps.last?.tool ?? "agent",
                    summary: goal,
                    outcome: message,
                    succeeded: true
                )
            }

        case .failed(let error, _):
            let goal = activeAgentProgress?.goal ?? pendingLiveCommandText
            activeAgentRunner = nil
            activeAgentTask = nil
            pendingVoiceAction = nil
            activeAgentProgress = nil
            activeUIInspectionSnapshot = nil
            showHUDToast(error, icon: "exclamationmark.triangle.fill")
            if isLiveActionActive {
                liveActionController?.completeCommand(
                    command: goal,
                    tool: "agent",
                    summary: goal,
                    outcome: error,
                    succeeded: false
                )
            }

        case .cancelled(_):
            activeAgentRunner = nil
            activeAgentTask = nil
            pendingVoiceAction = nil
            activeAgentProgress = nil
            activeUIInspectionSnapshot = nil
            if isLiveActionActive {
                if let ctrl = liveActionController, ctrl.phase != .listening {
                    ctrl.returnToListening()
                }
            } else {
                showHUDToast(tr("Agent stopped", ru: "Агент остановлен"), icon: "xmark.circle")
            }
        }
    }

    /// UX Safety Rollback for Smart Single-Hotkey:
    /// Pastes the original transcribed speech as normal dictation AND records a local negative
    /// example in SQLite so the semantic router favors dictation for similar phrases next time.
    func pasteSmartCommandAsText() {
        guard let rawText = smartFallbackRawText, !rawText.isEmpty else { return }
        let bundleId = smartFallbackBundleId

        pendingVoiceAction = nil
        voiceCommandCard = nil
        voiceCommandCardCopied = false
        smartFallbackRawText = nil
        smartFallbackBundleId = nil
        lastVoiceActionWasOffline = false

        // Learn negative example on background queue
        if let db = database, let embedder = asrWorker.currentSemanticEmbedder() {
            DispatchQueue.global(qos: .utility).async {
                if let vec = embedder.embedQuery(rawText) {
                    try? db.insertRouterNegativeExample(text: rawText, appBundleId: bundleId, embedding: vec)
                }
            }
        }

        let caretCtx = autoPasteEnabled ? SmartContextReader.readFocusedCaretContext() : FocusedCaretContext(isEditable: false)
        if autoPasteEnabled && caretCtx.isEditable {
            let insertion = SmartTextInsertionFormatter.prepareInsertion(newText: rawText, context: caretCtx)
            if insertion.isNoOp {
                showHUDToast(tr("Already in field · Learned", ru: "Уже в поле · Запомнил"), icon: "text.cursor")
                return
            }
            let outcome = TextInjector.inject(
                insertion.textToInsert,
                restoreClipboard: true,
                deleteCharsBeforeCaret: insertion.deleteCharsBeforeCaret
            )
            if outcome == .pasted {
                showHUDToast(tr("Pasted as text · Learned", ru: "Вставлено как текст · Запомнил"), icon: "text.cursor")
                return
            }
        }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rawText, forType: .string)
        showHUDToast(tr("Copied as text · Learned", ru: "Скопировано как текст · Запомнил"), icon: "doc.on.clipboard.fill")
    }

    func resetSmartRouterOverrides() {
        try? database?.clearRouterNegativeExamples()
        showHUDToast(tr("Smart router overrides cleared", ru: "Исключения роутера очищены"), icon: "arrow.counterclockwise")
    }

    private func indexMeetingEmbeddingAsync(meetingId: Int64) {
        guard let db = database, let embedder = asrWorker.currentSemanticEmbedder() else { return }
        DispatchQueue.global(qos: .utility).async {
            guard let meeting = (try? db.fetchMeetings(limit: 200))?.first(where: { $0.id == meetingId }) else { return }
            let segs = (try? db.fetchMeetingSegments(meetingId: meetingId)) ?? []
            _ = MeetingContextRetriever.indexMeetingIfNeeded(
                meeting: meeting,
                segments: segs,
                database: db,
                embedder: embedder
            )
        }
    }

    private func indexRecentMeetingsInBackground() {
        guard let db = database, let embedder = asrWorker.currentSemanticEmbedder() else { return }
        DispatchQueue.global(qos: .background).async {
            guard let recent = try? db.fetchMeetings(limit: 30) else { return }
            for meeting in recent {
                let segs = (try? db.fetchMeetingSegments(meetingId: meeting.id)) ?? []
                _ = MeetingContextRetriever.indexMeetingIfNeeded(
                    meeting: meeting,
                    segments: segs,
                    database: db,
                    embedder: embedder
                )
            }
        }
    }

    private func runVoiceAction(_ plan: VoiceActionPlan) {
        isExecutingVoiceAction = true
        let serversSnapshot = mcpServers
        let uiSnap = activeUIInspectionSnapshot
        let shortcutsSnapshot = availableShortcuts
        let installedAppsSnapshot = PartialMatchResolver.cachedInstalledApps()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let outcome = try await VoiceActionEngine.execute(
                    plan: plan,
                    mcpServers: serversSnapshot,
                    uiSnapshot: uiSnap,
                    installedApps: installedAppsSnapshot,
                    availableShortcuts: shortcutsSnapshot
                )
                self.isExecutingVoiceAction = false
                self.pendingVoiceAction = nil
                self.activeUIInspectionSnapshot = nil
                if let cardOutput = outcome.cardOutput, !cardOutput.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cardOutput, forType: .string)
                    self.voiceCommandCardCopied = true
                    self.voiceCommandCard = VoiceCommandResult(
                        commandText: plan.summary,
                        outputText: cardOutput,
                        mode: .answerCard,
                        referencedMeetings: plan.referencedMeetings,
                        usedMeetingsContext: !plan.referencedMeetings.isEmpty
                    )
                } else {
                    self.showHUDToast(
                        self.lastVoiceActionWasOffline ? "⚡ \(outcome.toastMessage)" : outcome.toastMessage,
                        icon: plan.iconName
                    )
                    self.lastVoiceActionWasOffline = false
                    self.smartFallbackRawText = nil
                    self.smartFallbackBundleId = nil
                }
            } catch VoiceActionError.partialMatchConfirmationRequired(let suggestedPlan) {
                self.isExecutingVoiceAction = false
                self.pendingVoiceAction = suggestedPlan
            } catch {
                self.isExecutingVoiceAction = false
                self.pendingVoiceAction = nil
                self.activeUIInspectionSnapshot = nil
                self.showHUDToast(error.localizedDescription, icon: "exclamationmark.triangle.fill")
            }
        }
    }

    // MARK: - Step 3: Shortcuts & MCP Server Management

    func refreshInstalledShortcuts() {
        guard !isRefreshingShortcuts else { return }
        isRefreshingShortcuts = true
        Task { @MainActor [weak self] in
            let names = await VoiceActionEngine.discoverInstalledShortcuts()
            guard let self else { return }
            self.availableShortcuts = names
            self.isRefreshingShortcuts = false
        }
    }

    func addMCPServer(name: String, command: String, argumentsText: String, environmentText: String) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanCmd.isEmpty else { return }

        let args = Self.parseCommandArguments(argumentsText)
        var env: [String: String] = [:]
        for line in environmentText.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            let val = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { env[key] = val }
        }

        let slug = cleanName.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        let baseId = slug.isEmpty ? "mcp" : String(slug.prefix(20))
        let uniqueId = mcpServers.contains(where: { $0.id == baseId })
            ? "\(baseId)-\(UUID().uuidString.prefix(4).lowercased())"
            : baseId

        let server = MCPServerConfig(
            id: uniqueId,
            name: cleanName,
            command: cleanCmd,
            arguments: args,
            environment: env,
            isEnabled: true
        )
        mcpServers.append(server)
        refreshMCPServerTools(server)
    }

    func toggleMCPServerEnabled(_ server: MCPServerConfig) {
        guard let idx = mcpServers.firstIndex(where: { $0.id == server.id }) else { return }
        mcpServers[idx].isEnabled.toggle()
    }

    func deleteMCPServer(_ server: MCPServerConfig) {
        mcpServers.removeAll { $0.id == server.id }
        discoveredMCPTools.removeAll { $0.serverId == server.id }
        mcpServerStatus.removeValue(forKey: server.id)
    }

    func refreshMCPServerTools(_ server: MCPServerConfig) {
        isRefreshingMCPServerId = server.id
        mcpServerStatus[server.id] = tr("Connecting…", ru: "Подключение…")
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let tools = try await MCPClient.discoverTools(server: server)
                self.discoveredMCPTools.removeAll { $0.serverId == server.id }
                self.discoveredMCPTools.append(contentsOf: tools)
                self.mcpServerStatus[server.id] = self.tr(
                    "\(tools.count) tools ready",
                    ru: "Инструментов: \(tools.count)"
                )
            } catch {
                self.mcpServerStatus[server.id] = error.localizedDescription
            }
            if self.isRefreshingMCPServerId == server.id {
                self.isRefreshingMCPServerId = nil
            }
        }
    }

    func toolsCount(forMCPServer serverId: String) -> Int {
        discoveredMCPTools.filter { $0.serverId == serverId }.count
    }

    private static func parseCommandArguments(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character?
        for ch in text {
            if let q = quote {
                if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch.isWhitespace {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    func copyVoiceCommandCard() {
        guard let card = voiceCommandCard else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(card.outputText, forType: .string)
        voiceCommandCardCopied = true
    }

    func dismissVoiceCommandCard() {
        voiceCommandCard = nil
        voiceCommandCardCopied = false
        smartFallbackRawText = nil
        smartFallbackBundleId = nil
        lastVoiceActionWasOffline = false
    }

    private func completeDictation(
        rawText: String,
        language: String,
        durationMs: Int,
        snapshot: SmartContextSnapshot,
        contextPhrasesCount: Int
    ) {
        let bundleId = snapshot.appBundleId.isEmpty ? nil : snapshot.appBundleId
        let trimmedRaw = rawText.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedRaw.isEmpty else {
            dictationPhase = .idle
            liveCommittedText = ""
            livePartialText = ""
            waveformBars = Array(repeating: 0.14, count: 9)
            hudController.hide()
            return
        }

        let pairs = (try? database?.fetchCorrections(forAppBundleId: bundleId, onlyAutoApply: true)) ?? []
        let corrected = DiffLearningEngine.applyCorrections(to: trimmedRaw, pairs: pairs)

        // Smart Single-Hotkey Mode: classify locally in ~2 ms via CoreML ANE before deciding Dictate vs Action vs Command
        if smartSingleHotkeyEnabled,
           let router = asrWorker.currentIntentRouter() {
            let negExamples = (try? database?.fetchRouterNegativeExamples(forAppBundleId: bundleId, limit: 100)) ?? []
            let discoveredApps = PartialMatchResolver.cachedInstalledApps().map(\.name)
            let decision = router.classifySingleHotkey(
                text: corrected.text,
                context: snapshot,
                shortcuts: availableShortcuts,
                negativeExamples: negExamples,
                installedApps: discoveredApps.isEmpty ? LocalIntentRouter.commonMacApps : discoveredApps
            )

            switch decision {
            case .dictate:
                break // fall through to normal instant dictation!

            case .fastLocalAction(let plan, _):
                if llmConfig.voiceCommandEnableActions {
                    smartFallbackRawText = corrected.text
                    smartFallbackBundleId = bundleId
                    lastVoiceActionWasOffline = true
                    let fastResult = VoiceCommandResult(
                        commandText: corrected.text,
                        outputText: plan.summary,
                        mode: .action,
                        referencedMeetings: [],
                        usedMeetingsContext: false,
                        actionPlan: plan
                    )
                    deliverVoiceCommandResult(fastResult, snapshot: snapshot)
                    return
                }

            case .voiceCommand:
                if llmConfig.voiceCommandMode != .off {
                    let wake = LocalIntentRouter.stripWakePrefix(from: corrected.text)
                    let commandToRun = wake.matched && !wake.remainder.isEmpty ? wake.remainder : corrected.text
                    smartFallbackRawText = corrected.text
                    smartFallbackBundleId = bundleId
                    activeDictationIntent = .voiceCommand
                    dictationPhase = .finalizing
                    voiceCommandStatusText = tr("Thinking…", ru: "Думаю…")
                    executeVoiceCommand(
                        generation: activeSessionGeneration,
                        rawCommand: commandToRun,
                        snapshot: snapshot
                    )
                    return
                }
            }
        }

        dictationPhase = .idle
        liveCommittedText = ""
        livePartialText = ""
        waveformBars = Array(repeating: 0.14, count: 9)

        let cfg = llmConfig
        if cfg.dictationMode != .off {
            let terms = dictionaryTerms.map(\.phrase)
            let apiKey = cloudAPIKey
            let appCtx = [snapshot.appName, snapshot.windowTitle].filter { !$0.isEmpty }.joined(separator: " — ")
            let service = llmService
            Task { @MainActor [weak self] in
                guard let self else { return }
                let polished = (try? await service.polishDictation(
                    text: corrected.text,
                    config: cfg,
                    apiKey: apiKey,
                    dictionaryTerms: terms,
                    recentCorrections: pairs,
                    appContext: appCtx.isEmpty ? nil : appCtx
                )) ?? corrected.text

                self.persistAndDeliverDictation(
                    rawText: rawText,
                    finalText: polished,
                    language: language,
                    durationMs: durationMs,
                    snapshot: snapshot,
                    contextPhrasesCount: contextPhrasesCount,
                    appliedCorrectionsCount: corrected.appliedCount
                )
            }
        } else {
            persistAndDeliverDictation(
                rawText: rawText,
                finalText: corrected.text,
                language: language,
                durationMs: durationMs,
                snapshot: snapshot,
                contextPhrasesCount: contextPhrasesCount,
                appliedCorrectionsCount: corrected.appliedCount
            )
        }
    }

    private func persistAndDeliverDictation(
        rawText: String,
        finalText: String,
        language: String,
        durationMs: Int,
        snapshot: SmartContextSnapshot,
        contextPhrasesCount: Int,
        appliedCorrectionsCount: Int
    ) {
        let bundleId = snapshot.appBundleId.isEmpty ? nil : snapshot.appBundleId
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        let timeStr = formatter.string(from: Date())
        let title = tr("Dictation \(timeStr)", ru: "Диктовка \(timeStr)")

        let record = DictationRecord(
            title: title,
            rawText: rawText,
            finalText: finalText,
            appName: snapshot.appName.isEmpty ? nil : snapshot.appName,
            appBundleId: bundleId,
            windowTitle: snapshot.windowTitle.isEmpty ? nil : snapshot.windowTitle,
            language: language,
            durationMs: durationMs,
            contextPhrasesCount: contextPhrasesCount,
            appliedCorrectionsCount: appliedCorrectionsCount
        )

        let savedRecord = (try? database?.insertDictation(record)) ?? record
        reloadData()
        selectedDictationId = savedRecord.id

        hudController.hide()

        let isSelfFrontmost = snapshot.appBundleId == Bundle.main.bundleIdentifier
        let caretCtx = (autoPasteEnabled && !isSelfFrontmost)
            ? SmartContextReader.readFocusedCaretContext()
            : FocusedCaretContext(isEditable: false)
        let canPasteIntoInput = autoPasteEnabled && !isSelfFrontmost && caretCtx.isEditable

        if canPasteIntoInput {
            let insertion = SmartTextInsertionFormatter.prepareInsertion(newText: finalText, context: caretCtx)
            if insertion.isNoOp {
                // Entire dictated phrase was already at the end of the field — avoid duplicating it.
                return
            }
            let outcome = TextInjector.inject(
                insertion.textToInsert,
                restoreClipboard: true,
                deleteCharsBeforeCaret: insertion.deleteCharsBeforeCaret
            )
            if outcome == .pasted {
                // Silent success when pasted directly into an active input (no HUD toast!)
                if autoLearnEnabled {
                    let watchedSegment = insertion.textToInsert.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !watchedSegment.isEmpty {
                        editWatcher.beginWatching(
                            dictationId: savedRecord.id,
                            insertedText: watchedSegment,
                            appBundleId: bundleId
                        )
                    }
                }
            } else {
                // Fallback: copied to clipboard -> notify in the HUD spot
                showHUDToast(tr("Copied to clipboard", ru: "Текст скопирован в буфер"))
            }
        } else {
            // No editable input focused (or auto-paste disabled) -> copy to clipboard and show compact HUD pill
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(finalText, forType: .string)
            showHUDToast(tr("Copied to clipboard", ru: "Текст скопирован в буфер"))
        }
    }

    // MARK: - Stage 2: Dual-Channel Meetings Lifecycle

    func toggleMeetingRecording() {
        if isMeetingRecording {
            stopMeeting()
        } else {
            startMeeting()
        }
    }

    func startMeeting() {
        guard !isMeetingRecording else { return }
        if isLiveActionActive {
            stopLiveActionMode(reason: .userHotkey)
        }
        if dictationPhase != .idle {
            cancelDictation()
        }
        guard let engine = asrWorker.currentEngine() else {
            showHUDToast(tr("tinyasr model is still loading…", ru: "Модель tinyasr ещё загружается…"))
            return
        }

        if !hasMicPermission {
            Task {
                let granted = await MicCapture.requestAccess()
                await MainActor.run {
                    self.hasMicPermission = granted
                    if granted {
                        self.startMeetingInternal(engine: engine)
                    } else {
                        self.showHUDToast(self.tr("Microphone access required", ru: "Нужен доступ к микрофону"))
                    }
                }
            }
            return
        }

        startMeetingInternal(engine: engine)
    }

    private func startMeetingInternal(engine: TinyASREngine) {
        guard let database else { return }

        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        let timeStr = df.string(from: Date())
        let title = tr("Meeting \(timeStr)", ru: "Созвон \(timeStr)")
        let hint = preMeetingContextHint.trimmingCharacters(in: .whitespacesAndNewlines)
        let lang: String = {
            switch languageMode {
            case .en: return "en"
            case .ru: return "ru"
            case .auto: return appLanguage == .russian ? "ru" : "en"
            }
        }()

        let newMeeting = MeetingRecord(
            title: title,
            startedAt: Date(),
            language: lang,
            contextHint: hint,
            status: .recording
        )
        guard let saved = try? database.insertMeeting(newMeeting) else { return }

        let terms = (try? database.fetchTerms(limit: 200)) ?? []
        let profiles = (try? database.fetchSpeakerProfiles()) ?? []
        let combinedHint = ([hint] + profiles.map(\.name)).filter { !$0.isEmpty }.joined(separator: ", ")
        let hintSnapshot = combinedHint.isEmpty ? nil : SmartContextSnapshot(windowTitle: combinedHint, nearbyText: combinedHint)
        let phrases = DiffLearningEngine.buildContextPhrases(terms: terms, smartContext: hintSnapshot, maxPhrases: 220)
        let corrections = (try? database.fetchCorrections(onlyAutoApply: true)) ?? []

        do {
            try meetingRecorder.start(
                meetingId: saved.id,
                engine: engine,
                language: lang,
                contextPhrases: phrases,
                corrections: corrections,
                speakerEmbedder: asrWorker.currentEmbedder(),
                savedProfiles: profiles
            )
            activeRecordingMeetingId = saved.id
            selectedMeetingId = saved.id
            selectedSection = .meetings
            isMeetingRecording = true
            isMeetingPaused = false
            isMeetingMicMuted = false
            isMeetingSystemAudioMuted = false
            liveRecordingSegments = []
            meetingStartedAt = Date()
            meetingElapsedSeconds = 0
            liveMeetingMePartial = ""
            liveMeetingRemotePartial = ""
            summaryError = nil
            meetingOverlayMode = .pill
            if showMeetingOverlay {
                meetingOverlayController.show()
            }
            reloadData()

            meetingTimer?.invalidate()
            meetingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isMeetingRecording, !self.isMeetingPaused else { return }
                    self.meetingElapsedSeconds += 1
                }
            }
        } catch {
            try? database.deleteMeeting(id: saved.id)
            showHUDToast(tr(
                "Failed to start meeting recording: \(error.localizedDescription)",
                ru: "Не удалось начать запись созвона: \(error.localizedDescription)"
            ))
        }
    }

    func toggleMeetingPause() {
        guard isMeetingRecording else { return }
        isMeetingPaused.toggle()
        meetingRecorder.setPaused(isMeetingPaused)
        if isMeetingPaused {
            liveMeetingMePartial = ""
            liveMeetingRemotePartial = ""
            liveMeetingMeLevel = 0
            liveMeetingRemoteLevel = 0
        }
    }

    func toggleMeetingMicMute() {
        guard isMeetingRecording else { return }
        isMeetingMicMuted.toggle()
        meetingRecorder.setMicMuted(isMeetingMicMuted)
        if isMeetingMicMuted {
            liveMeetingMePartial = ""
            liveMeetingMeLevel = 0
        }
    }

    func toggleMeetingSystemAudioMute() {
        guard isMeetingRecording else { return }
        isMeetingSystemAudioMuted.toggle()
        meetingRecorder.setSystemAudioMuted(isMeetingSystemAudioMuted)
        if isMeetingSystemAudioMuted {
            liveMeetingRemotePartial = ""
            liveMeetingRemoteLevel = 0
        }
    }

    func stopMeeting() {
        guard isMeetingRecording else { return }
        meetingTimer?.invalidate()
        meetingTimer = nil

        let meetingId = activeRecordingMeetingId
        let durationMs = max(1000, meetingElapsedSeconds * 1000)

        isMeetingRecording = false
        isMeetingPaused = false
        isMeetingMicMuted = false
        isMeetingSystemAudioMuted = false
        liveMeetingMePartial = ""
        liveMeetingRemotePartial = ""
        liveMeetingMeLevel = 0
        liveMeetingRemoteLevel = 0
        meetingOverlayController.hide()

        let recorder = meetingRecorder
        let db = database
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            recorder.stop(discardPending: false)

            // Post-meeting agglomerative clustering refinement over all remote segment embeddings
            if let meetingId, let db {
                try? db.finishMeeting(id: meetingId, endedAt: Date(), durationMs: durationMs)
                if let segments = try? db.fetchMeetingSegments(meetingId: meetingId),
                   let profiles = try? db.fetchSpeakerProfiles() {
                    let refined = SpeakerDiarizer().refinePostMeeting(segments: segments, savedProfiles: profiles)
                    for item in refined {
                        try? db.updateSegmentSpeaker(
                            id: item.segmentId,
                            clusterId: item.clusterId,
                            label: item.label,
                            profileId: item.profileId
                        )
                    }
                }
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.activeRecordingMeetingId = nil
                self.reloadData()
                if let meetingId {
                    self.indexMeetingEmbeddingAsync(meetingId: meetingId)
                }
            }
        }
    }

    private func handleCommittedMeetingSegment(_ segment: MeetingSegment) {
        guard let database else { return }
        if let saved = try? database.insertMeetingSegment(segment) {
            if activeRecordingMeetingId == saved.meetingId {
                liveRecordingSegments.append(saved)
                liveRecordingSegments.sort {
                    if $0.startSec != $1.startSec { return $0.startSec < $1.startSec }
                    return $0.id < $1.id
                }
            }
            if selectedMeeting?.id == saved.meetingId {
                activeMeetingSegments.append(saved)
                activeMeetingSegments.sort {
                    if $0.startSec != $1.startSec { return $0.startSec < $1.startSec }
                    return $0.id < $1.id
                }
            }
            meetings = (try? database.fetchMeetings(limit: 200)) ?? meetings
        }
    }

    func saveMeetingSegmentEdit(segment: MeetingSegment, editedText: String) {
        let cleaned = editedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != segment.displayText, let database else { return }
        try? database.updateMeetingSegmentEdit(id: segment.id, editedText: cleaned)

        if let learned = try? DiffLearningEngine.learnAndPersist(
            database: database,
            original: segment.displayText,
            edited: cleaned,
            appBundleId: nil,
            source: .transcriptEdit
        ), !learned.isEmpty {
            let summary = formatLearningSummary(learned)
            lastLearningBanner = summary
            showHUDLearned(learned)
        }
        reloadData()
    }

    func renameMeetingSpeaker(meetingId: Int64, channel: MeetingChannel, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let database else { return }
        try? database.renameMeetingChannelSpeaker(meetingId: meetingId, channel: channel, newLabel: trimmed)
        if trimmed != "Я" && trimmed != "Собеседник" && trimmed != "Me" && trimmed != "Speaker" {
            _ = try? database.upsertTerm(phrase: trimmed, source: .manual)
        }
        reloadData()
    }

    func renameSpeakerCluster(meetingId: Int64, clusterId: String, newName: String, rememberVoice: Bool) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let database else { return }

        var savedProfileId: Int64? = nil
        if rememberVoice {
            let segments = (try? database.fetchMeetingSegments(meetingId: meetingId)) ?? activeMeetingSegments
            let clusterEmbeddings = segments
                .filter { $0.speakerClusterId == clusterId }
                .compactMap(\.embedding)
            if !clusterEmbeddings.isEmpty,
               let profile = try? database.upsertSpeakerProfile(name: trimmed, newEmbeddings: clusterEmbeddings) {
                savedProfileId = profile.id
            }
        }

        if let pid = savedProfileId {
            try? database.mergeSpeakerClusters(
                meetingId: meetingId,
                sourceClusterId: clusterId,
                targetClusterId: "profile_\(pid)",
                targetLabel: trimmed,
                targetProfileId: pid
            )
            // Re-match any leftover unnamed fragments in this meeting against the updated profiles
            reconcileMeetingSpeakers(meetingId: meetingId, showToast: false)
            showHUDToast(tr("Voice \"\(trimmed)\" saved to People", ru: "Голос «\(trimmed)» сохранён в People"))
        } else {
            try? database.renameSpeakerCluster(meetingId: meetingId, clusterId: clusterId, newLabel: trimmed)
            reconcileMeetingSpeakers(meetingId: meetingId, showToast: false)
        }

        if trimmed != "Я" && trimmed != "Me" && !trimmed.hasPrefix("Собеседник") && !trimmed.hasPrefix("Speaker") {
            _ = try? database.upsertTerm(phrase: trimmed, source: .manual)
        }
        reloadData()
    }

    func reconcileMeetingSpeakers(meetingId: Int64, showToast: Bool = true) {
        guard let database else { return }
        guard let segments = try? database.fetchMeetingSegments(meetingId: meetingId),
              let profiles = try? database.fetchSpeakerProfiles() else { return }

        let updates = SpeakerDiarizer().reconcileUnnamedSegments(segments: segments, savedProfiles: profiles)
        guard !updates.isEmpty else {
            if showToast {
                showHUDToast(tr("No matching speaker fragments found", ru: "Совпадающих фрагментов не найдено"))
            }
            return
        }

        var matchedNamedCount = 0
        for item in updates {
            try? database.updateSegmentSpeaker(
                id: item.segmentId,
                clusterId: item.clusterId,
                label: item.label,
                profileId: item.profileId
            )
            if item.profileId != nil || (!item.label.hasPrefix("Speaker") && !item.label.hasPrefix("Собеседник")) {
                matchedNamedCount += 1
            }
        }
        reloadData()
        if showToast && matchedNamedCount > 0 {
            showHUDToast(tr(
                "Matched \(matchedNamedCount) fragments to known speakers",
                ru: "Сопоставлено реплик со спикерами: \(matchedNamedCount)"
            ))
        }
    }

    func mergeSpeakerClusters(meetingId: Int64, sourceClusterId: String, targetClusterId: String) {
        guard sourceClusterId != targetClusterId, let database else { return }
        let segments = (try? database.fetchMeetingSegments(meetingId: meetingId)) ?? activeMeetingSegments
        guard let targetSeg = segments.first(where: { $0.speakerClusterId == targetClusterId }) else { return }

        // If target is already linked to a voice profile, enrich that profile with the merged cluster's embeddings
        if let pid = targetSeg.speakerProfileId {
            let extraEmbeddings = segments
                .filter { $0.speakerClusterId == sourceClusterId }
                .compactMap(\.embedding)
            if !extraEmbeddings.isEmpty {
                _ = try? database.upsertSpeakerProfile(name: targetSeg.speakerLabel, newEmbeddings: extraEmbeddings)
            }
            try? database.mergeSpeakerClusters(
                meetingId: meetingId,
                sourceClusterId: sourceClusterId,
                targetClusterId: targetClusterId,
                targetLabel: targetSeg.speakerLabel,
                targetProfileId: pid
            )
        } else {
            try? database.mergeSpeakerClusters(
                meetingId: meetingId,
                sourceClusterId: sourceClusterId,
                targetClusterId: targetClusterId,
                targetLabel: targetSeg.speakerLabel,
                targetProfileId: nil
            )
        }
        reloadData()
    }

    func reassignSegmentSpeaker(segment: MeetingSegment, targetClusterId: String, targetLabel: String, targetProfileId: Int64?) {
        guard let database else { return }
        try? database.updateSegmentSpeaker(
            id: segment.id,
            clusterId: targetClusterId,
            label: targetLabel,
            profileId: targetProfileId
        )
        reloadData()
    }

    func deleteSpeakerProfile(_ profile: SpeakerProfile) {
        try? database?.deleteSpeakerProfile(id: profile.id)
        reloadData()
    }

    func updateMeetingMeta(id: Int64, title: String? = nil, contextHint: String? = nil, summaryMarkdown: String? = nil) {
        try? database?.updateMeetingMeta(id: id, title: title, contextHint: contextHint, summaryMarkdown: summaryMarkdown)
        reloadData()
    }

    func deleteMeeting(_ meeting: MeetingRecord) {
        if activeRecordingMeetingId == meeting.id {
            stopMeeting()
        }
        try? database?.deleteMeeting(id: meeting.id)
        if selectedMeetingId == meeting.id {
            selectedMeetingId = nil
        }
        reloadData()
    }

    func generateMeetingSummary(for meeting: MeetingRecord) {
        guard !isGeneratingSummary else { return }
        let segments = (try? database?.fetchMeetingSegments(meetingId: meeting.id)) ?? activeMeetingSegments
        guard !segments.isEmpty else {
            summaryError = tr(
                "No transcript segments yet to generate a summary.",
                ru: "В созвоне пока нет реплик для генерации конспекта."
            )
            return
        }
        guard llmConfig.meetingSummaryMode != .off else {
            summaryError = tr(
                "Select Offline LLM or Hybrid Cloud API in Settings → AI & Models.",
                ru: "Выберите режим Offline LLM или Hybrid Cloud API в Settings → AI и модели."
            )
            return
        }

        isGeneratingSummary = true
        summaryError = nil
        let cfg = llmConfig
        let apiKey = cloudAPIKey
        let service = llmService

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let md = try await service.generateMeetingSummary(
                    title: meeting.title,
                    contextHint: meeting.contextHint,
                    segments: segments,
                    config: cfg,
                    apiKey: apiKey
                )
                try? self.database?.updateMeetingMeta(id: meeting.id, summaryMarkdown: md)
                self.isGeneratingSummary = false
                self.reloadData()
                self.indexMeetingEmbeddingAsync(meetingId: meeting.id)
            } catch {
                self.isGeneratingSummary = false
                self.summaryError = error.localizedDescription
            }
        }
    }

    func exportMeetingMarkdown(meeting: MeetingRecord) -> String {
        let segments = (try? database?.fetchMeetingSegments(meetingId: meeting.id)) ?? activeMeetingSegments
        var lines: [String] = ["# \(meeting.title)", ""]
        if !meeting.summaryMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append(meeting.summaryMarkdown)
            lines.append("")
            lines.append("---")
            lines.append("")
        }
        lines.append("## \(tr("Transcript", ru: "Транскрипт"))")
        lines.append("")
        for seg in segments {
            lines.append("- **[\(LLMService.formatTimestamp(seg.startSec))] \(seg.speakerLabel):** \(seg.displayText)")
        }
        return lines.joined(separator: "\n")
    }

    func copyMeetingToClipboard(meeting: MeetingRecord) {
        let md = exportMeetingMarkdown(meeting: meeting)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(md, forType: .string)
        showHUDToast(tr("Copied to clipboard", ru: "Скопировано в буфер обмена"))
    }

    func exportMeetingToFile(meeting: MeetingRecord) {
        let md = exportMeetingMarkdown(meeting: meeting)
        let panel = NSSavePanel()
        panel.title = tr("Export Document", ru: "Экспорт документа")
        panel.canCreateDirectories = true
        let safeTitle = meeting.title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = "\(safeTitle.isEmpty ? "Meeting" : safeTitle).md"
        if let mdType = UTType(filenameExtension: "md") {
            panel.allowedContentTypes = [mdType, .plainText]
        } else {
            panel.allowedContentTypes = [.plainText]
        }

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try md.write(to: url, atomically: true, encoding: .utf8)
            showHUDToast(tr("Saved: \(url.lastPathComponent)", ru: "Сохранено: \(url.lastPathComponent)"))
        } catch {
            showHUDToast(
                tr("Save failed: \(error.localizedDescription)", ru: "Ошибка сохранения: \(error.localizedDescription)"),
                icon: "exclamationmark.triangle.fill"
            )
        }
    }

    func testLLMConnection(mode: LLMProcessingMode) {
        guard !isTestingLLMConnection else { return }
        isTestingLLMConnection = true
        llmConnectionStatus = nil
        llmConnectionSucceeded = false
        let cfg = llmConfig
        let apiKey = cloudAPIKey
        let service = llmService

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let reply = try await service.testConnection(mode: mode, config: cfg, apiKey: apiKey)
                self.isTestingLLMConnection = false
                self.llmConnectionSucceeded = true
                self.llmConnectionStatus = self.tr("Success: \(reply)", ru: "Успешно: \(reply)")
            } catch {
                self.isTestingLLMConnection = false
                self.llmConnectionSucceeded = false
                self.llmConnectionStatus = self.tr("Error: \(error.localizedDescription)", ru: "Ошибка: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Audio File Import

    func importAndTranscribeAudioFile() {
        let panel = NSOpenPanel()
        panel.title = tr("Choose an audio file to transcribe", ru: "Выберите аудиофайл для расшифровки")
        panel.allowedContentTypes = [.wav, .mpeg4Audio, .mp3, .aiff]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard isEngineReady else {
            showHUDToast(tr("tinyasr model is not loaded yet", ru: "Модель tinyasr ещё не загружена"))
            return
        }

        dictationPhase = .finalizing
        asrWorker.transcribeFile(url: url, languageMode: languageMode) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.dictationPhase = .idle
                switch result {
                case .success(let (raw, lang, durationMs)):
                    guard !raw.isEmpty else {
                        self.showHUDToast(self.tr("No speech detected in file", ru: "Речь в файле не обнаружена"))
                        return
                    }
                    let pairs = (try? self.database?.fetchCorrections(onlyAutoApply: true)) ?? []
                    let corrected = DiffLearningEngine.applyCorrections(to: raw, pairs: pairs)
                    let record = DictationRecord(
                        title: url.deletingPathExtension().lastPathComponent,
                        rawText: raw,
                        finalText: corrected.text,
                        appName: self.tr("Imported File", ru: "Импорт файла"),
                        language: lang,
                        durationMs: durationMs,
                        appliedCorrectionsCount: corrected.appliedCount
                    )
                    if let saved = try? self.database?.insertDictation(record) {
                        self.reloadData()
                        self.selectedDictationId = saved.id
                        self.selectedSection = .dictations
                    }
                case .failure(let error):
                    self.showHUDToast(self.tr(
                        "File error: \(error.localizedDescription)",
                        ru: "Ошибка файла: \(error.localizedDescription)"
                    ))
                }
            }
        }
    }

    // MARK: - Learning & CRUD

    func saveManualTranscriptEdit(record: DictationRecord, editedText: String) {
        let cleaned = editedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        handleCapturedEdit(
            dictationId: record.id,
            original: record.displayText,
            edited: cleaned,
            appBundleId: record.appBundleId,
            source: .transcriptEdit
        )
    }

    private func handleCapturedEdit(
        dictationId: Int64?,
        original: String,
        edited: String,
        appBundleId: String?,
        source: TermSource
    ) {
        guard let database else { return }
        if let id = dictationId {
            try? database.updateDictationEdit(id: id, editedText: edited)
        }
        if let learned = try? DiffLearningEngine.learnAndPersist(
            database: database,
            original: original,
            edited: edited,
            appBundleId: appBundleId,
            source: source
        ), !learned.isEmpty {
            let summary = formatLearningSummary(learned)
            lastLearningBanner = summary
            showHUDLearned(learned)
        }
        reloadData()
    }

    private func formatLearningSummary(_ result: LearningResult) -> String {
        if !result.learnedPairs.isEmpty {
            return result.learnedPairs.prefix(3).map { "\($0.wrong) → \($0.right)" }.joined(separator: ", ")
        }
        return result.learnedTerms.prefix(3).joined(separator: ", ")
    }

    func addDictionaryTerm(_ phrase: String, appBundleId: String? = nil) {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let database else { return }
        _ = try? database.upsertTerm(phrase: trimmed, appBundleId: appBundleId, source: .manual)
        reloadData()
    }

    func deleteDictionaryTerm(_ term: DictionaryTerm) {
        try? database?.deleteTerm(id: term.id)
        reloadData()
    }

    func addCorrectionPair(wrong: String, right: String) {
        let w = wrong.trimmingCharacters(in: .whitespacesAndNewlines)
        let r = right.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !w.isEmpty, !r.isEmpty, let database else { return }
        _ = try? database.upsertCorrection(wrongText: w, rightText: r, autoApply: true)
        _ = try? database.upsertTerm(phrase: r, source: .manual)
        reloadData()
    }

    func toggleCorrectionAutoApply(_ pair: CorrectionPair) {
        try? database?.setCorrectionAutoApply(id: pair.id, enabled: !pair.autoApply)
        reloadData()
    }

    func deleteCorrectionPair(_ pair: CorrectionPair) {
        try? database?.deleteCorrection(id: pair.id)
        reloadData()
    }

    struct UnifiedDictionaryEntry: Identifiable, Equatable {
        let id: String
        let phrase: String
        let term: DictionaryTerm?
        let corrections: [CorrectionPair]
        let usageCount: Int
        let updatedAt: Date

        var hasCorrections: Bool { !corrections.isEmpty }
        var isAutoApplyEnabled: Bool { !corrections.isEmpty && corrections.allSatisfy(\.autoApply) }
    }

    var unifiedDictionaryEntries: [UnifiedDictionaryEntry] {
        var termsByKey: [String: DictionaryTerm] = [:]
        var correctionsByKey: [String: [CorrectionPair]] = [:]
        var allKeys: Set<String> = []

        for t in dictionaryTerms {
            let key = t.phrase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            allKeys.insert(key)
            if let existing = termsByKey[key] {
                if t.usageCount > existing.usageCount { termsByKey[key] = t }
            } else {
                termsByKey[key] = t
            }
        }

        for p in correctionPairs {
            let key = p.rightText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            allKeys.insert(key)
            correctionsByKey[key, default: []].append(p)
        }

        return allKeys.map { key in
            let term = termsByKey[key]
            let pairs = (correctionsByKey[key] ?? []).sorted { $0.confirmCount > $1.confirmCount }
            let canonical = term?.phrase ?? pairs.first?.rightText ?? key
            let usage = max(term?.usageCount ?? 0, pairs.map(\.confirmCount).max() ?? 0)
            let updated = max(term?.updatedAt ?? .distantPast, pairs.map(\.updatedAt).max() ?? .distantPast)
            return UnifiedDictionaryEntry(
                id: key,
                phrase: canonical,
                term: term,
                corrections: pairs,
                usageCount: max(1, usage),
                updatedAt: updated
            )
        }
        .sorted {
            if $0.hasCorrections != $1.hasCorrections { return $0.hasCorrections && !$1.hasCorrections }
            if $0.usageCount != $1.usageCount { return $0.usageCount > $1.usageCount }
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.phrase.localizedCaseInsensitiveCompare($1.phrase) == .orderedAscending
        }
    }

    func deleteUnifiedDictionaryEntry(_ entry: UnifiedDictionaryEntry) {
        if let term = entry.term {
            try? database?.deleteTerm(id: term.id)
        }
        for pair in entry.corrections {
            try? database?.deleteCorrection(id: pair.id)
        }
        reloadData()
    }

    func setUnifiedDictionaryAutoApply(_ entry: UnifiedDictionaryEntry, enabled: Bool) {
        for pair in entry.corrections {
            try? database?.setCorrectionAutoApply(id: pair.id, enabled: enabled)
        }
        reloadData()
    }

    func undoLearnedHUDToast(pairs: [LearnedPairDisplay], terms: [String]) {
        let wrongNorms = Set(pairs.map { $0.wrong.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let rightNorms = Set(pairs.map { $0.right.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let termNorms = Set(terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })

        for p in correctionPairs {
            let w = p.wrongText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let r = p.rightText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if wrongNorms.contains(w) && rightNorms.contains(r) {
                try? database?.deleteCorrection(id: p.id)
            }
        }
        for t in dictionaryTerms {
            let norm = t.phrase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if (termNorms.contains(norm) || rightNorms.contains(norm)) && t.source != .manual {
                try? database?.deleteTerm(id: t.id)
            }
        }

        lastLearningBanner = nil
        dismissHUDToast()
        reloadData()
    }

    func dismissHUDToast() {
        toastDismissWorkItem?.cancel()
        toastDismissWorkItem = nil
        hudToast = nil
        syncHUDAndCancelHotkeyState()
    }

    func deleteDictation(_ record: DictationRecord) {
        try? database?.deleteDictation(id: record.id)
        if selectedDictationId == record.id {
            selectedDictationId = nil
        }
        reloadData()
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
