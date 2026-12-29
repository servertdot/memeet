import Foundation
import AppKit
import UniformTypeIdentifiers
import MeMeetCore

extension AppState {
    // MARK: - Meeting Selection & Chat Threads

    func selectMeeting(id: Int64) {
        if selectedMeetingId != id {
            cancelMeetingChatStream()
            cancelMeetingSummaryStream()
        }
        selectedMeetingId = id
        summaryError = nil
        chatError = nil
        if let database {
            activeMeetingSegments = (try? database.fetchMeetingSegments(meetingId: id)) ?? []
            reloadMeetingChats(meetingId: id, resetSelection: true)
            let meeting = meetings.first(where: { $0.id == id }) ?? database.fetchMeeting(id: id)
            playbackStore.prepare(meetingId: id, audioPath: meeting?.audioPath)
        } else {
            let meeting = meetings.first(where: { $0.id == id })
            playbackStore.prepare(meetingId: id, audioPath: meeting?.audioPath)
        }
    }

    func reloadMeetingChats(meetingId: Int64, resetSelection: Bool = false) {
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
        cancelMeetingChatStream()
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
        if selectedChatThreadId != id {
            cancelMeetingChatStream()
        }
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
        if selectedChatThreadId == thread.id {
            cancelMeetingChatStream()
            selectedChatThreadId = nil
        }
        try? database?.deleteChatThread(id: thread.id)
        lastChatUsageByThread.removeValue(forKey: thread.id)
        reloadMeetingChats(meetingId: thread.meetingId)
    }

    // MARK: - Global Meetings Chat Forwarding

    func sendGlobalMeetingsQuestion(_ text: String) {
        globalChatStore.sendQuestion(
            text,
            meetings: meetings,
            speakerProfiles: speakerProfiles,
            semanticEmbedder: asrWorker.currentSemanticEmbedder(),
            llmConfig: llmConfig,
            apiKey: cloudAPIKey
        )
    }

    // MARK: - SSE Streaming: Meeting Chat & Meeting Summary

    func cancelMeetingChatStream() {
        meetingChatStreamToken = nil
        meetingChatTask?.cancel()
        meetingChatTask = nil
        isSendingChatMessage = false
        streamingMeetingChatText = ""
    }

    func cancelMeetingSummaryStream() {
        meetingSummaryStreamToken = nil
        meetingSummaryTask?.cancel()
        meetingSummaryTask = nil
        isGeneratingSummary = false
        streamingMeetingSummaryText = ""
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

        let historySnapshot = activeChatMessages
        let segments = (try? database?.fetchMeetingSegments(meetingId: meeting.id)) ?? activeMeetingSegments
        let cfg = llmConfig
        let apiKey = cloudAPIKey
        let service = llmService
        let streamToken = UUID()

        chatError = nil
        isSendingChatMessage = true
        streamingMeetingChatText = ""
        meetingChatStreamToken = streamToken
        meetingChatTask?.cancel()

        meetingChatTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let response = try await service.chatAboutMeetingStreaming(
                    meetingTitle: meeting.title,
                    contextHint: meeting.contextHint,
                    summaryMarkdown: meeting.summaryMarkdown,
                    segments: segments,
                    history: historySnapshot,
                    question: prompt,
                    config: cfg,
                    apiKey: apiKey
                ) { [weak self] delta in
                    guard !delta.isEmpty else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.meetingChatStreamToken == streamToken, self.isSendingChatMessage else { return }
                        self.streamingMeetingChatText += delta
                    }
                }
                try Task.checkCancellation()
                guard self.meetingChatStreamToken == streamToken else { return }

                let trimmed = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalText = trimmed.isEmpty
                    ? self.streamingMeetingChatText.trimmingCharacters(in: .whitespacesAndNewlines)
                    : trimmed

                self.meetingChatStreamToken = nil
                self.meetingChatTask = nil
                self.isSendingChatMessage = false
                self.streamingMeetingChatText = ""

                if let usage = response.usage {
                    self.lastChatUsageByThread[threadId] = usage
                }
                guard !finalText.isEmpty else { return }

                let assistantMsg = MeetingChatMessage(
                    meetingId: meeting.id,
                    threadId: threadId,
                    role: .assistant,
                    text: finalText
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
            } catch is CancellationError {
                guard self.meetingChatStreamToken == streamToken else { return }
                self.meetingChatStreamToken = nil
                self.meetingChatTask = nil
                self.isSendingChatMessage = false
                self.streamingMeetingChatText = ""
            } catch {
                guard self.meetingChatStreamToken == streamToken else { return }
                self.meetingChatStreamToken = nil
                self.meetingChatTask = nil
                self.isSendingChatMessage = false
                self.streamingMeetingChatText = ""
                if (error as NSError).domain == NSURLErrorDomain,
                   (error as NSError).code == NSURLErrorCancelled {
                    return
                }
                self.chatError = error.localizedDescription
            }
        }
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

        let cfg = llmConfig
        let apiKey = cloudAPIKey
        let service = llmService
        let streamToken = UUID()

        isGeneratingSummary = true
        streamingMeetingSummaryText = ""
        summaryError = nil
        meetingSummaryStreamToken = streamToken
        meetingSummaryTask?.cancel()

        meetingSummaryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let md = try await service.summarizeMeetingStreaming(
                    meetingTitle: meeting.title,
                    contextHint: meeting.contextHint,
                    segments: segments,
                    config: cfg,
                    apiKey: apiKey
                ) { [weak self] delta in
                    guard !delta.isEmpty else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.meetingSummaryStreamToken == streamToken, self.isGeneratingSummary else { return }
                        self.streamingMeetingSummaryText += delta
                    }
                }
                try Task.checkCancellation()
                guard self.meetingSummaryStreamToken == streamToken else { return }

                let trimmed = md.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalMarkdown = trimmed.isEmpty
                    ? self.streamingMeetingSummaryText.trimmingCharacters(in: .whitespacesAndNewlines)
                    : trimmed

                self.meetingSummaryStreamToken = nil
                self.meetingSummaryTask = nil
                self.isGeneratingSummary = false
                self.streamingMeetingSummaryText = ""

                if !finalMarkdown.isEmpty {
                    try? self.database?.updateMeetingMeta(id: meeting.id, summaryMarkdown: finalMarkdown)
                    self.reloadData()
                    self.indexMeetingEmbeddingAsync(meetingId: meeting.id)
                }
            } catch is CancellationError {
                guard self.meetingSummaryStreamToken == streamToken else { return }
                self.meetingSummaryStreamToken = nil
                self.meetingSummaryTask = nil
                self.isGeneratingSummary = false
                self.streamingMeetingSummaryText = ""
            } catch {
                guard self.meetingSummaryStreamToken == streamToken else { return }
                self.meetingSummaryStreamToken = nil
                self.meetingSummaryTask = nil
                self.isGeneratingSummary = false
                self.streamingMeetingSummaryText = ""
                if (error as NSError).domain == NSURLErrorDomain,
                   (error as NSError).code == NSURLErrorCancelled {
                    return
                }
                self.summaryError = error.localizedDescription
            }
        }
    }

    // MARK: - Dual-Channel Meetings Lifecycle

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
            case .auto: return "auto"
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

        let preferredMic = selectedMicUID.isEmpty ? nil : selectedMicUID
        let targetBundles = systemAudioFilterEnabled ? systemAudioTargetBundleIds : []
        let saveURL = saveMeetingAudioEnabled ? MeetingAudioStore.audioURL(forMeetingId: saved.id) : nil

        playbackStore.stop()

        do {
            try meetingRecorder.start(
                meetingId: saved.id,
                engine: engine,
                language: lang,
                contextPhrases: phrases,
                corrections: corrections,
                speakerEmbedder: asrWorker.currentEmbedder(),
                savedProfiles: profiles,
                preferredMicUID: preferredMic,
                targetAppBundleIds: targetBundles,
                saveAudioURL: saveURL
            )
            activeRecordingMeetingId = saved.id
            activeRecordingAudioURL = saveURL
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
            activeRecordingAudioURL = nil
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
        let savedAudioURL = activeRecordingAudioURL
        activeRecordingAudioURL = nil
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

            if let meetingId, let db {
                // Persist saved meeting .m4a path when recording succeeded with non-empty file
                if let url = savedAudioURL,
                   let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                   let size = attrs[.size] as? NSNumber,
                   size.int64Value > 0 {
                    db.updateMeetingAudioPath(id: meetingId, audioPath: url.path)
                }

                // Post-meeting agglomerative clustering refinement over all remote segment embeddings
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
                    if self.selectedMeeting?.id == meetingId {
                        self.playbackStore.prepare(meetingId: meetingId, audioPath: self.selectedMeeting?.audioPath)
                    }
                    self.indexMeetingEmbeddingAsync(meetingId: meetingId)
                }
            }
        }
    }

    // MARK: - Offline Re-Transcribe & Re-Diarize Meeting Audio

    func retranscribeMeeting(_ meeting: MeetingRecord) {
        guard !isRetranscribingMeeting else { return }
        guard let database else { return }
        guard let audioPath = meeting.audioPath,
              !audioPath.isEmpty,
              FileManager.default.fileExists(atPath: audioPath) else {
            showHUDToast(
                tr("No saved audio file for this meeting", ru: "Для этого созвона нет сохранённого аудиофайла"),
                icon: "waveform.slash"
            )
            return
        }
        guard let engine = asrWorker.currentEngine() else {
            showHUDToast(tr("tinyasr model is still loading…", ru: "Модель tinyasr ещё загружается…"))
            return
        }

        if playbackStore.loadedMeetingId == meeting.id {
            playbackStore.pause()
        }

        isRetranscribingMeeting = true
        let audioURL = URL(fileURLWithPath: audioPath)
        let meetingId = meeting.id
        let lang = languageMode == .auto ? "auto" : languageMode.rawValue
        let terms = (try? database.fetchTerms(limit: 200)) ?? []
        let profiles = (try? database.fetchSpeakerProfiles()) ?? []
        let combinedHint = ([meeting.contextHint] + profiles.map(\.name)).filter { !$0.isEmpty }.joined(separator: ", ")
        let hintSnapshot = combinedHint.isEmpty ? nil : SmartContextSnapshot(windowTitle: combinedHint, nearbyText: combinedHint)
        let phrases = DiffLearningEngine.buildContextPhrases(terms: terms, smartContext: hintSnapshot, maxPhrases: 220)
        let corrections = (try? database.fetchCorrections(onlyAutoApply: true)) ?? []
        let embedder = asrWorker.currentEmbedder()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let newSegments = try await Task.detached(priority: .userInitiated) {
                    try MeetingRecorder.retranscribeMeetingAudio(
                        url: audioURL,
                        meetingId: meetingId,
                        engine: engine,
                        language: lang,
                        contextPhrases: phrases,
                        corrections: corrections,
                        speakerEmbedder: embedder,
                        savedProfiles: profiles
                    )
                }.value

                try database.deleteMeetingSegments(meetingId: meetingId)
                for seg in newSegments {
                    _ = try database.insertMeetingSegment(seg)
                }

                self.isRetranscribingMeeting = false
                self.reloadData()
                self.indexMeetingEmbeddingAsync(meetingId: meetingId)
                self.showHUDToast(
                    self.tr(
                        "Re-transcribed \(newSegments.count) segments",
                        ru: "Перерасшифровано реплик: \(newSegments.count)"
                    ),
                    icon: "arrow.triangle.2.circlepath"
                )
            } catch {
                self.isRetranscribingMeeting = false
                self.showHUDToast(
                    self.tr(
                        "Re-transcribe failed: \(error.localizedDescription)",
                        ru: "Ошибка перерасшифровки: \(error.localizedDescription)"
                    ),
                    icon: "exclamationmark.triangle.fill"
                )
            }
        }
    }

    // MARK: - Live Segment Handling & Speaker Diarization CRUD

    func handleCommittedMeetingSegment(_ segment: MeetingSegment) {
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
        if playbackStore.loadedMeetingId == meeting.id {
            playbackStore.stop()
        }
        if let audioPath = meeting.audioPath, !audioPath.isEmpty {
            try? FileManager.default.removeItem(atPath: audioPath)
        }
        try? database?.deleteMeeting(id: meeting.id)
        if selectedMeetingId == meeting.id {
            selectedMeetingId = nil
        }
        reloadData()
    }

    // MARK: - Semantic Indexing & Export & LLM Test

    func indexMeetingEmbeddingAsync(meetingId: Int64) {
        guard let db = database, let embedder = asrWorker.currentSemanticEmbedder() else { return }
        DispatchQueue.global(qos: .utility).async {
            guard let meeting = db.fetchMeeting(id: meetingId)
                ?? (try? db.fetchMeetings(limit: 200))?.first(where: { $0.id == meetingId }) else { return }
            let segs = (try? db.fetchMeetingSegments(meetingId: meetingId)) ?? []
            _ = MeetingContextRetriever.indexMeetingIfNeeded(
                meeting: meeting,
                segments: segs,
                database: db,
                embedder: embedder
            )
        }
    }

    func indexRecentMeetingsInBackground() {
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
}
