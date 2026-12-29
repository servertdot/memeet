import Foundation
import SwiftUI
import AppKit
import UniformTypeIdentifiers
import MeMeetCore

extension AppState {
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
        let usingWhisperHTTP = (modelAndUpdateStore.asrBackendKind == .whisperHTTP)
        guard isEngineReady || usingWhisperHTTP else {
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

        let useWhisperHTTP = (modelAndUpdateStore.asrBackendKind == .whisperHTTP)
        let captureAudioMaxSamples: Int = {
            if useWhisperHTTP {
                return 16_000 * 180 // up to 3 minutes for batch Whisper HTTP transcription
            }
            if learningBackupStore.saveLearningClipsEnabled {
                return 16_000 * 45 // up to 45 seconds for opt-in learning clip archive
            }
            return 0
        }()

        activeSessionGeneration &+= 1
        let gen = activeSessionGeneration
        activeContextSnapshot = snapshot
        activeUIInspectionSnapshot = nil
        activeContextPhrasesCount = phrases.count
        activeDictationContextPhrases = phrases
        activeDictationUsesWhisperHTTP = useWhisperHTTP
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
            snapshot: snapshot,
            bufferOnly: useWhisperHTTP,
            captureAudioMaxSamples: captureAudioMaxSamples
        )

        micCapture.preferredDeviceUID = selectedMicUID.isEmpty ? nil : selectedMicUID
        micCapture.audioPreprocessor = nil
        let targetDuck: Float? = dictationDuckVolumePercent < 99.5
            ? Float(dictationDuckVolumePercent / 100.0)
            : nil
        beginMicWarmup(startCue: .dictationStart, duckVolume: targetDuck)
        if trackSelection {
            startVoiceCommandSelectionPolling()
        }

        // Start asynchronously off @MainActor so AirPods Pro 2 Bluetooth HFP negotiation (1–2s)
        // never freezes the HUD. Tactile start click + ducking trigger the exact millisecond
        // the first live audio frame arrives.
        micCapture.startAsync { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.activeSessionGeneration == gen, self.dictationPhase == .recording else {
                    if case .success = result {
                        self.micCapture.stop()
                    }
                    return
                }
                if case .failure(let error) = result {
                    self.cancelMicWarmup()
                    self.stopVoiceCommandSelectionPolling()
                    self.volumeDucker.restore()
                    self.dictationPhase = .idle
                    self.activeDictationIntent = .dictate
                    self.activeDictationUsesWhisperHTTP = false
                    self.voiceCommandSelectionChars = 0
                    self.hudController.hide()
                    self.showHUDToast(error.localizedDescription)
                }
            }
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
        cancelMicWarmup()
        stopVoiceCommandSelectionPolling()
        activeSessionGeneration &+= 1
        micCapture.stop()
        volumeDucker.restore()
        dictationPhase = .idle
        activeDictationIntent = .dictate
        activeDictationUsesWhisperHTTP = false
        voiceCommandStatusText = nil
        voiceCommandSelectionChars = 0
        liveCommittedText = ""
        livePartialText = ""
        waveformBars = Array(repeating: 0.14, count: 9)
        hudController.hide()
        asrWorker.cancelSession(newGeneration: activeSessionGeneration)
        EarconEngine.shared.play(.dictationCancel, enabled: earconsEnabled, volume: earconVolume)
    }

    func finishDictation() {
        guard dictationPhase == .recording else { return }
        let neverReceivedAudio = !micHasReceivedAudioInCurrentSession
        cancelMicWarmup()
        if neverReceivedAudio {
            // User released Push-to-Talk or finished before Bluetooth mic even connected; cancel cleanly
            cancelDictation()
            return
        }
        stopVoiceCommandSelectionPolling()
        dictationPhase = .finalizing
        let useWhisperHTTP = activeDictationUsesWhisperHTTP
        activeDictationUsesWhisperHTTP = false
        if useWhisperHTTP {
            voiceCommandStatusText = tr("Transcribing (Whisper)…", ru: "Расшифровка (Whisper)…")
        } else if activeDictationIntent == .voiceCommand {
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
        let contextPhrases = activeDictationContextPhrases
        let requestedLang = languageMode == .auto ? "auto" : languageMode.rawValue
        let whisperConfig = modelAndUpdateStore.whisperConfig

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

        asrWorker.finishSession(expectedGeneration: gen) { [weak self] finishedGen, rawText, usedLang, capturedSamples in
            DispatchQueue.main.async {
                guard let self, self.activeSessionGeneration == finishedGen else { return }

                if useWhisperHTTP {
                    guard !capturedSamples.isEmpty else {
                        self.dictationPhase = .idle
                        self.activeDictationIntent = .dictate
                        self.voiceCommandStatusText = nil
                        self.liveCommittedText = ""
                        self.livePartialText = ""
                        self.hudController.hide()
                        return
                    }
                    let engine = WhisperHTTPASREngine(config: whisperConfig)
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        do {
                            let transcribed = try await engine.transcribeBatch(
                                samples: capturedSamples,
                                language: requestedLang,
                                contextPhrases: contextPhrases
                            )
                            guard self.activeSessionGeneration == finishedGen else { return }
                            let finalLang = requestedLang == "auto" ? usedLang : requestedLang
                            if intent == .voiceCommand {
                                self.voiceCommandStatusText = self.tr("Thinking…", ru: "Думаю…")
                                self.executeVoiceCommand(
                                    generation: finishedGen,
                                    rawCommand: transcribed,
                                    snapshot: finalSnapshot
                                )
                            } else {
                                self.voiceCommandStatusText = nil
                                self.completeDictation(
                                    rawText: transcribed,
                                    language: finalLang,
                                    durationMs: durationMs,
                                    snapshot: finalSnapshot,
                                    contextPhrasesCount: phrasesCount,
                                    capturedAudioSamples: capturedSamples
                                )
                            }
                        } catch {
                            guard self.activeSessionGeneration == finishedGen else { return }
                            self.dictationPhase = .idle
                            self.activeDictationIntent = .dictate
                            self.voiceCommandStatusText = nil
                            self.liveCommittedText = ""
                            self.livePartialText = ""
                            self.hudController.hide()
                            self.showHUDToast(error.localizedDescription, icon: "exclamationmark.triangle.fill")
                        }
                    }
                    return
                }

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
                        contextPhrasesCount: phrasesCount,
                        capturedAudioSamples: capturedSamples
                    )
                }
            }
        }
    }

    // MARK: - Voice Command Execution

    func executeVoiceCommand(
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

        // Fast offline System-1 path (~2 ms on Apple Neural Engine)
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

    func deliverVoiceCommandResult(_ result: VoiceCommandResult, snapshot: SmartContextSnapshot) {
        dictationPhase = .idle
        activeDictationIntent = .dictate
        voiceCommandStatusText = nil
        voiceCommandSelectionChars = 0
        liveCommittedText = ""
        livePartialText = ""
        waveformBars = Array(repeating: 0.14, count: 9)

        // Structured macOS Action / Shortcut / MCP Tool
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
                EarconEngine.shared.play(.dictationInsert, enabled: earconsEnabled, volume: earconVolume)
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

        // Answer card flow (read-only selection, desktop question, or paste unavailable)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(result.outputText, forType: .string)
        voiceCommandCardCopied = true
        voiceCommandCard = result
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
                EarconEngine.shared.play(.dictationInsert, enabled: earconsEnabled, volume: earconVolume)
                showHUDToast(tr("Pasted as text · Learned", ru: "Вставлено как текст · Запомнил"), icon: "text.cursor")
                return
            }
        }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rawText, forType: .string)
        EarconEngine.shared.play(.dictationInsert, enabled: earconsEnabled, volume: earconVolume)
        showHUDToast(tr("Copied as text · Learned", ru: "Скопировано как текст · Запомнил"), icon: "doc.on.clipboard.fill")
    }

    func resetSmartRouterOverrides() {
        try? database?.clearRouterNegativeExamples()
        showHUDToast(tr("Smart router overrides cleared", ru: "Исключения роутера очищены"), icon: "arrow.counterclockwise")
    }

    private func completeDictation(
        rawText: String,
        language: String,
        durationMs: Int,
        snapshot: SmartContextSnapshot,
        contextPhrasesCount: Int,
        capturedAudioSamples: [Float]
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
                    appliedCorrectionsCount: corrected.appliedCount,
                    capturedAudioSamples: capturedAudioSamples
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
                appliedCorrectionsCount: corrected.appliedCount,
                capturedAudioSamples: capturedAudioSamples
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
        appliedCorrectionsCount: Int,
        capturedAudioSamples: [Float]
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
        if learningBackupStore.saveLearningClipsEnabled && !capturedAudioSamples.isEmpty {
            lastDictationAudioClip = LastDictationAudioClip(
                dictationId: savedRecord.id,
                samples: capturedAudioSamples,
                rawText: rawText,
                language: language,
                appBundleId: bundleId
            )
        } else {
            lastDictationAudioClip = nil
        }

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
                EarconEngine.shared.play(.dictationInsert, enabled: earconsEnabled, volume: earconVolume)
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
                EarconEngine.shared.play(.dictationInsert, enabled: earconsEnabled, volume: earconVolume)
                showHUDToast(tr("Copied to clipboard", ru: "Текст скопирован в буфер"))
            }
        } else {
            // No editable input focused (or auto-paste disabled) -> copy to clipboard and show compact HUD pill
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(finalText, forType: .string)
            EarconEngine.shared.play(.dictationInsert, enabled: earconsEnabled, volume: earconVolume)
            showHUDToast(tr("Copied to clipboard", ru: "Текст скопирован в буфер"))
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
}
