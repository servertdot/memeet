import Foundation
import AppKit
import CoreGraphics
import MeMeetCore

extension AppState {
    // MARK: - Voice Action Confirmations & Aliases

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

    func deleteLearnedActionAlias(_ alias: LearnedActionAlias) {
        try? database?.deleteActionAlias(id: alias.id)
        learnedActionAliases.removeAll { $0.id == alias.id }
        learningBackupStore.refresh()
    }

    func clearLearnedActionAliases() {
        try? database?.clearActionAliases()
        learnedActionAliases = []
        learningBackupStore.refresh()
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

    func recordLearnedAliasIfApplicable(from proposedPlan: VoiceActionPlan, selectedIndex: Int?) {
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
            learningBackupStore.refresh()
        }
    }

    func appendLiveCommandLog(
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

        let targetLiveDuck: Float? = liveActionDuckVolumePercent < 99.5
            ? Float(liveActionDuckVolumePercent / 100.0)
            : nil

        controller.start()
        liveActionPhase = .listening
        beginMicWarmup(startCue: .liveStart, duckVolume: targetLiveDuck)

        liveTickTimer?.invalidate()
        liveTickTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.liveActionController?.tick()
            }
        }

        micCapture.preferredDeviceUID = selectedMicUID.isEmpty ? nil : selectedMicUID
        micCapture.startAsync { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.liveControllerToken == token, self.isLiveActionActive else {
                    if case .success = result {
                        self.micCapture.stop()
                    }
                    return
                }
                if case .failure(let error) = result {
                    self.cancelMicWarmup()
                    self.liveTickTimer?.invalidate()
                    self.liveTickTimer = nil
                    self.outputRouteDetector.stopObserving()
                    self.teardownLiveEchoCancellation()
                    self.liveControllerToken &+= 1
                    controller.stop(reason: .error(error.localizedDescription))
                    self.liveActionController = nil
                    self.liveActionPhase = .inactive
                    self.showHUDToast(error.localizedDescription, icon: "exclamationmark.triangle.fill")
                }
            }
        }
    }

    func stopLiveActionMode(reason: LiveActionStopReason = .userButton) {
        guard !isTearingDownLiveMode else { return }
        guard isLiveActionActive || liveActionController != nil || liveTickTimer != nil else { return }
        isTearingDownLiveMode = true
        defer { isTearingDownLiveMode = false }

        cancelMicWarmup()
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

        EarconEngine.shared.play(.liveStop, enabled: earconsEnabled, volume: earconVolume)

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

    func refreshLiveEchoCancellation(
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

    func teardownLiveEchoCancellation() {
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

    private func playLiveEarcon(_ cue: EarconCue) {
        EarconEngine.shared.play(
            cue,
            enabled: earconsEnabled && liveActionSoundCuesEnabled,
            volume: earconVolume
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
                playLiveEarcon(.liveErrorOrCancel)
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
            playLiveEarcon(.liveErrorOrCancel)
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
            playLiveEarcon(timedOut ? .liveErrorOrCancel : .liveActionSuccess)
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

        playLiveEarcon(.liveCommandAccepted)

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

        // 2. Instant background media controls & relative volume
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

        // 4. Learned action aliases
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

        // 6. Instant local System-1 CoreML router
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

            // 8a. Cross-window & background browser tab matching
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

            // 8b. Deep Query-Guided AX Search for heavy Electron/Chrome/Spotify trees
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
                self.playLiveEarcon(.liveErrorOrCancel)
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
                    self.playLiveEarcon(.liveActionSuccess)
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
                self.playLiveEarcon(.liveErrorOrCancel)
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
            playLiveEarcon(.liveConfirmationPrompt)
            liveActionController?.enterConfirmation(plan: plan)
        } else {
            runLiveSingleAction(plan, command: command)
        }
    }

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

                self.playLiveEarcon(.liveActionSuccess)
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
                self.playLiveEarcon(.liveConfirmationPrompt)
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
                self.playLiveEarcon(.liveErrorOrCancel)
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

    // MARK: - Multi-Step macOS Agent (with Opt-in Vision Fallback)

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

    func runMultiStepAgent(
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
        let visionEnabled = visionFallbackEnabled

        let runner = MultiStepAgentRunner(
            observeUI: {
                await MainActor.run {
                    UIInspectorEngine.captureFrontmostWindow()
                }
            },
            observeVision: {
                await Task.detached(priority: .userInitiated) {
                    VisionScreenCapture.captureFrontmostWindow()
                }.value
            },
            planTurnWithVision: { goal, stepIndex, maxSteps, history, uiSnapshot, meetings, visionSnapshot in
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
                    isLiveActionMode: isLiveActionMode,
                    visionSnapshot: visionSnapshot,
                    visionFallbackEnabled: visionEnabled
                )
            },
            executeActionWithVision: { plan, uiSnapshot, visionWindowFrame in
                try await VoiceActionEngine.execute(
                    plan: plan,
                    mcpServers: serversSnapshot,
                    uiSnapshot: uiSnapshot,
                    installedApps: PartialMatchResolver.cachedInstalledApps(),
                    availableShortcuts: shortcutsSnapshot,
                    isLiveActionMode: isLiveActionMode,
                    visionWindowFrame: visionWindowFrame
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
                initialMeetings: preloadedMeetings,
                visionFallbackEnabled: visionEnabled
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
                playLiveEarcon(.liveConfirmationPrompt)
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
                playLiveEarcon(.liveActionSuccess)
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
                playLiveEarcon(.liveErrorOrCancel)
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

    func runVoiceAction(_ plan: VoiceActionPlan) {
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

    // MARK: - Shortcuts & MCP Server Management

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
}
