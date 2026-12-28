import Foundation
import SwiftUI
import AppKit
@preconcurrency import AVFoundation
import MeMeetCore

/// Owns the serial ASR queue and active streaming session state outside `@MainActor`,
/// preventing data races between audio callbacks and UI state.
private final class ASRSessionWorker: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.memeet.asr", qos: .userInteractive)

    private var engine: TinyASREngine?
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

    func loadModels(completion: @escaping @Sendable (Result<(TinyASREngine, String), Error>) -> Void) {
        queue.async {
            guard let paths = ModelManager.locateModels() else {
                completion(.failure(TinyASRError.modelNotFound("Запустите scripts/download-models.sh для загрузки en-ru-uk.tzf и silero_vad.onnx")))
                return
            }
            do {
                let loaded = try TinyASREngine(paths: paths)
                self.engine = loaded
                let modelFile = (paths.asrPath as NSString).lastPathComponent
                completion(.success((loaded, modelFile)))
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
                completion(.failure(TinyASRError.invalidState("Модель tinyasr ещё не загружена")))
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

    // Navigation & selection
    @Published var selectedSection: SidebarSection = .dictations
    @Published var selectedDictationId: Int64?
    @Published var searchQuery: String = ""
    @Published var isSidebarVisible: Bool = true

    // Engine & live dictation state
    @Published var engineStatus: EngineStatus = .loading
    @Published var dictationPhase: DictationPhase = .idle
    @Published var waveformBars: [Float] = Array(repeating: 0.14, count: 9)
    @Published var liveCommittedText: String = ""
    @Published var livePartialText: String = ""
    @Published var hudToastMessage: String?

    // Data from SQLite
    @Published var dictations: [DictationRecord] = []
    @Published var dictionaryTerms: [DictionaryTerm] = []
    @Published var correctionPairs: [CorrectionPair] = []
    @Published var lastLearningBanner: String?

    // Permissions
    @Published var hasMicPermission: Bool = false
    @Published var hasAccessibilityPermission: Bool = false

    // Persisted user preferences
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

    private let asrWorker = ASRSessionWorker()
    private let database: MeMeetDatabase?
    private let micCapture = MicCapture()
    private let hotkeyManager = GlobalHotkeyManager()
    private let editWatcher = EditWatcher()

    private var activeContextSnapshot = SmartContextSnapshot()
    private var activeContextPhrasesCount: Int = 0
    private var recordingStartedAt: Date?
    private var activeSessionGeneration: UInt64 = 0

    let hudController = FloatingHUDController()
    private var permissionTimer: Timer?
    private var toastDismissWorkItem: DispatchWorkItem?

    init(previewMode: Bool = false) {
        let ud = UserDefaults.standard
        self.languageMode = LanguageMode(rawValue: ud.string(forKey: "memeet.languageMode") ?? "") ?? .auto
        self.pushToTalkHotkey = Self.loadHotkey(key: "memeet.hotkey.pushToTalk", fallback: .defaultPushToTalk)
        self.toggleHotkey = Self.loadHotkey(key: "memeet.hotkey.toggle", fallback: .defaultToggle)
        self.smartContextEnabled = ud.object(forKey: "memeet.smartContext") as? Bool ?? true
        self.autoLearnEnabled = ud.object(forKey: "memeet.autoLearn") as? Bool ?? true
        self.autoPasteEnabled = ud.object(forKey: "memeet.autoPaste") as? Bool ?? true
        self.showLiveCaptionAboveHUD = ud.object(forKey: "memeet.showLiveCaption") as? Bool ?? true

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
                    rawText: "Смотри, появился пакетик Tiny ASR от команды Telegram. Я использую приложение Гранула, оно потихонечку учится.",
                    finalText: "Смотри, появился пакетик TinyASR от команды Telegram. Я использую приложение Granola, оно потихонечку учится.",
                    appName: "Telegram",
                    appBundleId: "ru.keepcoder.Telegram",
                    language: "ru",
                    durationMs: 14_200,
                    contextPhrasesCount: 18,
                    appliedCorrectionsCount: 2,
                    createdAt: now
                ),
                DictationRecord(
                    id: 2,
                    title: "Dictation 17:42",
                    rawText: "Нужно поднять локальный Core Audio Process Tap на следующем этапе, чтобы разделять микрофон и системный звук.",
                    finalText: "Нужно поднять локальный Core Audio Process Tap на следующем этапе, чтобы разделять микрофон и системный звук.",
                    appName: "Cursor",
                    appBundleId: "com.todesktop.230313mzl4w4u92",
                    language: "ru",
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
            self.dictionaryTerms = [
                DictionaryTerm(id: 1, phrase: "TinyASR", usageCount: 6, source: .autoEdit),
                DictionaryTerm(id: 2, phrase: "Granola", usageCount: 4, source: .autoEdit),
                DictionaryTerm(id: 3, phrase: "MeMeet", usageCount: 3, source: .manual)
            ]
            self.correctionPairs = [
                CorrectionPair(id: 1, wrongText: "Гранула", rightText: "Granola", confirmCount: 3),
                CorrectionPair(id: 2, wrongText: "с пещеркой нишен", rightText: "speech recognition", confirmCount: 2)
            ]
            self.lastLearningBanner = "Гранула → Granola, Тини АСР → TinyASR"
            return
        }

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

    // MARK: - Setup & Permissions

    func refreshPermissions() {
        hasMicPermission = MicCapture.authorizationStatus() == .authorized
        hasAccessibilityPermission = SmartContextReader.isAccessibilityTrusted(prompt: false)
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
        return "не назначен"
    }

    private func configureCallbacks() {
        hudController.attach(appState: self)

        hotkeyManager.onToggle = { [weak self] in
            Task { @MainActor in self?.toggleDictation() }
        }
        hotkeyManager.onPushToTalkStart = { [weak self] in
            Task { @MainActor in self?.startDictation() }
        }
        hotkeyManager.onPushToTalkStop = { [weak self] in
            Task { @MainActor in self?.finishDictation() }
        }
        hotkeyManager.configure(pushToTalk: pushToTalkHotkey, toggle: toggleHotkey)

        micCapture.onWaveformBars = { [weak self] bars in
            DispatchQueue.main.async {
                guard let self, self.dictationPhase == .recording else { return }
                self.waveformBars = bars
            }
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
    }

    func loadEngineAsync() {
        engineStatus = .loading
        asrWorker.loadModels { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let (loaded, modelFile)):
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
        if selectedDictationId == nil {
            selectedDictationId = dictations.first?.id
        }
    }

    // MARK: - Dictation Lifecycle

    func toggleDictation() {
        switch dictationPhase {
        case .idle:
            startDictation()
        case .recording:
            finishDictation()
        case .finalizing:
            break
        }
    }

    func startDictation() {
        guard dictationPhase == .idle else { return }
        guard isEngineReady else {
            showHUDToast("Модель tinyasr ещё загружается…")
            return
        }

        editWatcher.stop()

        if !hasMicPermission {
            Task {
                let granted = await MicCapture.requestAccess()
                await MainActor.run {
                    self.hasMicPermission = granted
                    if granted {
                        self.startDictationInternal()
                    } else {
                        self.showHUDToast("Нужен доступ к микрофону")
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
        } catch {
            dictationPhase = .idle
            hudController.hide()
            showHUDToast(error.localizedDescription)
        }
    }

    func cancelDictation() {
        guard dictationPhase != .idle else { return }
        activeSessionGeneration &+= 1
        micCapture.stop()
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

        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        let title = "Dictation \(formatter.string(from: Date()))"

        let record = DictationRecord(
            title: title,
            rawText: rawText,
            finalText: corrected.text,
            appName: snapshot.appName.isEmpty ? nil : snapshot.appName,
            appBundleId: bundleId,
            windowTitle: snapshot.windowTitle.isEmpty ? nil : snapshot.windowTitle,
            language: language,
            durationMs: durationMs,
            contextPhrasesCount: contextPhrasesCount,
            appliedCorrectionsCount: corrected.appliedCount
        )

        let savedRecord = (try? database?.insertDictation(record)) ?? record
        reloadData()
        selectedDictationId = savedRecord.id

        hudController.hide()

        let isSelfFrontmost = snapshot.appBundleId == Bundle.main.bundleIdentifier
        if autoPasteEnabled && !isSelfFrontmost {
            let outcome = TextInjector.inject(corrected.text, restoreClipboard: true)
            if outcome == .copiedOnly {
                showHUDToast("Скопировано в буфер (включите Accessibility для автовставки)")
            } else if autoLearnEnabled {
                editWatcher.beginWatching(
                    dictationId: savedRecord.id,
                    insertedText: corrected.text,
                    appBundleId: bundleId
                )
            }
        } else if !isSelfFrontmost {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(corrected.text, forType: .string)
            showHUDToast("Скопировано в буфер обмена")
        }
    }

    // MARK: - Audio File Import

    func importAndTranscribeAudioFile() {
        let panel = NSOpenPanel()
        panel.title = "Выберите аудиофайл для расшифровки"
        panel.allowedContentTypes = [.wav, .mpeg4Audio, .mp3, .aiff]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard isEngineReady else {
            showHUDToast("Модель tinyasr ещё не загружена")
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
                        self.showHUDToast("Речь в файле не обнаружена")
                        return
                    }
                    let pairs = (try? self.database?.fetchCorrections(onlyAutoApply: true)) ?? []
                    let corrected = DiffLearningEngine.applyCorrections(to: raw, pairs: pairs)
                    let record = DictationRecord(
                        title: url.deletingPathExtension().lastPathComponent,
                        rawText: raw,
                        finalText: corrected.text,
                        appName: "Imported File",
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
                    self.showHUDToast("Ошибка файла: \(error.localizedDescription)")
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
            showHUDToast("Выучено: \(summary)")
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

    func deleteDictation(_ record: DictationRecord) {
        try? database?.deleteDictation(id: record.id)
        if selectedDictationId == record.id {
            selectedDictationId = nil
        }
        reloadData()
    }

    func showHUDToast(_ message: String) {
        toastDismissWorkItem?.cancel()
        hudToastMessage = message
        hudController.showToastTemporarily()

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hudToastMessage = nil
            if self.dictationPhase == .idle {
                self.hudController.hide()
            }
        }
        toastDismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8, execute: item)
    }
}
