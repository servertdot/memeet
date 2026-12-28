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
    private var session: TinyASRSession?
    private var autoLangBuffer: [Float] = []
    private var contextPhrases: [String] = []
    private var contextSnapshot = SmartContextSnapshot()
    private var activeLanguage: String = "ru"
    private var generation: UInt64 = 0
    private var cancelling = false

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

    func loadModels(completion: @escaping @Sendable (Result<(TinyASREngine, String, Bool), Error>) -> Void) {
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
                let modelFile = (paths.asrPath as NSString).lastPathComponent
                completion(.success((loaded, modelFile, self.speakerEmbedder != nil)))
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
                self.autoLangBuffer.append(contentsOf: samples)
                if self.autoLangBuffer.count >= 17_600 {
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
            self.generation = newGeneration
            self.session = nil
            self.autoLangBuffer.removeAll()
        }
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
            hotkeyManager.isDictationActive = (dictationPhase == .recording)
            hotkeyManager.isHandsFreeActive = (dictationPhase == .recording && activeDictationTrigger == .handsFree)
        }
    }
    @Published var activeDictationTrigger: DictationTrigger = .handsFree {
        didSet {
            hotkeyManager.isHandsFreeActive = (dictationPhase == .recording && activeDictationTrigger == .handsFree)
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

    private var activeContextSnapshot = SmartContextSnapshot()
    private var activeContextPhrasesCount: Int = 0
    private var recordingStartedAt: Date?
    private var meetingStartedAt: Date?
    private var meetingTimer: Timer?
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
        self.cancelHotkey = Self.loadHotkey(key: "memeet.hotkey.cancel", fallback: .defaultCancel)
        self.smartContextEnabled = ud.object(forKey: "memeet.smartContext") as? Bool ?? true
        self.autoLearnEnabled = ud.object(forKey: "memeet.autoLearn") as? Bool ?? true
        self.autoPasteEnabled = ud.object(forKey: "memeet.autoPaste") as? Bool ?? true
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

        refreshPermissions()
        reloadData()
        configureCallbacks()
        loadEngineAsync()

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

    private func configureCallbacks() {
        hudController.attach(appState: self)
        meetingOverlayController.attach(appState: self)

        hotkeyManager.onToggle = { [weak self] in
            Task { @MainActor in self?.handleToggleShortcut() }
        }
        hotkeyManager.onPushToTalkStart = { [weak self] in
            Task { @MainActor in self?.startDictation(trigger: .pushToTalk) }
        }
        hotkeyManager.onPushToTalkStop = { [weak self] in
            Task { @MainActor in
                guard let self, self.activeDictationTrigger == .pushToTalk else { return }
                self.finishDictation()
            }
        }
        hotkeyManager.onHandsFreeQuickFinish = { [weak self] in
            Task { @MainActor in
                guard let self, self.dictationPhase == .recording, self.activeDictationTrigger == .handsFree else { return }
                self.finishDictation()
            }
        }
        hotkeyManager.onCancel = { [weak self] in
            Task { @MainActor in self?.cancelDictation() }
        }
        hotkeyManager.configure(
            pushToTalk: pushToTalkHotkey,
            toggle: toggleHotkey,
            cancel: cancelHotkey
        )

        micCapture.onWaveformBars = { [weak self] bars in
            self?.waveformBuffer.update(bars)
        }

        let worker = asrWorker
        micCapture.onAudioChunk = { [weak self] samples in
            worker.pushAudio(samples: samples) { gen, update in
                DispatchQueue.main.async {
                    guard let self, self.activeSessionGeneration == gen, self.dictationPhase == .recording else {
                        return
                    }
                    self.liveCommittedText = update.committedText
                    self.livePartialText = update.partialText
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
                case .me: self.liveMeetingMePartial = partial
                case .remote: self.liveMeetingRemotePartial = partial
                }
            }
        }
        meetingRecorder.onAudioLevel = { [weak self] channel, level in
            DispatchQueue.main.async {
                guard let self, self.isMeetingRecording else { return }
                switch channel {
                case .me: self.liveMeetingMeLevel = level
                case .remote: self.liveMeetingRemoteLevel = level
                }
            }
        }
        meetingRecorder.onSystemAudioStatus = { [weak self] ok, warning in
            DispatchQueue.main.async {
                self?.systemAudioActive = ok
                self?.systemAudioWarning = warning
            }
        }
    }

    func loadEngineAsync() {
        engineStatus = .loading
        asrWorker.loadModels { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let (loaded, modelFile, hasDiarization)):
                    self.isDiarizationReady = hasDiarization
                    self.engineStatus = .ready(
                        modelName: modelFile,
                        threads: loaded.gcdThreads,
                        languages: loaded.languages
                    )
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
            startDictation(trigger: .handsFree)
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

    func toggleDictation() {
        switch dictationPhase {
        case .idle:
            startDictation(trigger: .handsFree)
        case .recording:
            finishDictation()
        case .finalizing:
            break
        }
    }

    func startDictation(trigger: DictationTrigger = .handsFree) {
        guard dictationPhase == .idle else { return }
        if isMeetingRecording {
            showHUDToast(tr("Stop meeting recording first", ru: "Сначала остановите запись созвона"))
            return
        }
        guard isEngineReady else {
            showHUDToast(tr("tinyasr model is still loading…", ru: "Модель tinyasr ещё загружается…"))
            return
        }

        activeDictationTrigger = trigger
        editWatcher.stop()

        if !hasMicPermission {
            Task {
                let granted = await MicCapture.requestAccess()
                await MainActor.run {
                    self.hasMicPermission = granted
                    if granted {
                        self.startDictationInternal()
                    } else {
                        self.showHUDToast(self.tr("Microphone access required", ru: "Нужен доступ к микрофону"))
                    }
                }
            }
            return
        }

        startDictationInternal()
    }

    private func startDictationInternal() {
        let snapshot = SmartContextReader.capture(includeScreenText: smartContextEnabled)
        let bundleId = snapshot.appBundleId.isEmpty ? nil : snapshot.appBundleId
        let terms = (try? database?.fetchTerms(forAppBundleId: bundleId, limit: 200)) ?? []
        let phrases = DiffLearningEngine.buildContextPhrases(
            terms: terms,
            smartContext: smartContextEnabled ? snapshot : nil,
            maxPhrases: 200
        )

        activeSessionGeneration &+= 1
        let gen = activeSessionGeneration
        activeContextSnapshot = snapshot
        activeContextPhrasesCount = phrases.count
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
            try micCapture.start()
            if dictationDuckVolumePercent < 99.5 {
                volumeDucker.duck(to: Float(dictationDuckVolumePercent / 100.0))
            }
        } catch {
            volumeDucker.restore()
            dictationPhase = .idle
            hudController.hide()
            showHUDToast(error.localizedDescription)
        }
    }

    func cancelDictation() {
        guard dictationPhase != .idle else { return }
        activeSessionGeneration &+= 1
        micCapture.stop()
        volumeDucker.restore()
        dictationPhase = .idle
        liveCommittedText = ""
        livePartialText = ""
        waveformBars = Array(repeating: 0.14, count: 9)
        hudController.hide()
        asrWorker.cancelSession(newGeneration: activeSessionGeneration)
    }

    func finishDictation() {
        guard dictationPhase == .recording else { return }
        dictationPhase = .finalizing
        micCapture.stop()
        volumeDucker.restore()

        let gen = activeSessionGeneration
        let startedAt = recordingStartedAt ?? Date()
        let durationMs = max(100, Int(Date().timeIntervalSince(startedAt) * 1000))
        let snapshot = activeContextSnapshot
        let phrasesCount = activeContextPhrasesCount

        asrWorker.finishSession(expectedGeneration: gen) { [weak self] finishedGen, rawText, usedLang in
            DispatchQueue.main.async {
                guard let self, self.activeSessionGeneration == finishedGen else { return }
                self.completeDictation(
                    rawText: rawText,
                    language: usedLang,
                    durationMs: durationMs,
                    snapshot: snapshot,
                    contextPhrasesCount: phrasesCount
                )
            }
        }
    }

    private func completeDictation(
        rawText: String,
        language: String,
        durationMs: Int,
        snapshot: SmartContextSnapshot,
        contextPhrasesCount: Int
    ) {
        dictationPhase = .idle
        liveCommittedText = ""
        livePartialText = ""
        waveformBars = Array(repeating: 0.14, count: 9)

        guard !rawText.isEmpty else {
            hudController.hide()
            return
        }

        let bundleId = snapshot.appBundleId.isEmpty ? nil : snapshot.appBundleId
        let pairs = (try? database?.fetchCorrections(forAppBundleId: bundleId, onlyAutoApply: true)) ?? []
        let corrected = DiffLearningEngine.applyCorrections(to: rawText, pairs: pairs)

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
        let canPasteIntoInput = autoPasteEnabled && !isSelfFrontmost && SmartContextReader.hasEditableFocusedInput()

        if canPasteIntoInput {
            let outcome = TextInjector.inject(finalText, restoreClipboard: true)
            if outcome == .pasted {
                // Silent success when pasted directly into an active input (no HUD toast!)
                if autoLearnEnabled {
                    editWatcher.beginWatching(
                        dictationId: savedRecord.id,
                        insertedText: finalText,
                        appBundleId: bundleId
                    )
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

    func stopMeeting() {
        guard isMeetingRecording else { return }
        meetingTimer?.invalidate()
        meetingTimer = nil

        let meetingId = activeRecordingMeetingId
        let durationMs = max(1000, meetingElapsedSeconds * 1000)

        isMeetingRecording = false
        isMeetingPaused = false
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
            showHUDToast(tr("Voice \"\(trimmed)\" saved to People", ru: "Голос «\(trimmed)» сохранён в People"))
        } else {
            try? database.renameSpeakerCluster(meetingId: meetingId, clusterId: clusterId, newLabel: trimmed)
        }

        if trimmed != "Я" && trimmed != "Me" && !trimmed.hasPrefix("Собеседник") && !trimmed.hasPrefix("Speaker") {
            _ = try? database.upsertTerm(phrase: trimmed, source: .manual)
        }
        reloadData()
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
        if dictationPhase == .idle {
            hudController.hide()
        }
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
        hudController.showToastTemporarily()

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hudToast = nil
            if self.dictationPhase == .idle {
                self.hudController.hide()
            }
        }
        toastDismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
    }
}
