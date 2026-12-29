import Foundation
import Observation
import MeMeetCore

@Observable @MainActor
final class GlobalMeetingsChatStore {
    var threads: [GlobalChatThread] = []
    var selectedThreadId: Int64?
    var messages: [GlobalChatMessage] = []
    var isStreaming: Bool = false
    var streamingAssistantText: String = ""
    var errorMessage: String?
    var lastRetrievedCount: Int = 0

    @ObservationIgnored private var database: MeMeetDatabase?
    @ObservationIgnored private let llmService: LLMService
    @ObservationIgnored private var streamingTask: Task<Void, Never>?
    @ObservationIgnored private var activeStreamToken: UUID?
    @ObservationIgnored private var nextLocalThreadId: Int64 = -1
    @ObservationIgnored private var nextLocalMessageId: Int64 = -1
    @ObservationIgnored private var inMemoryMessagesByThread: [Int64: [GlobalChatMessage]] = [:]

    init(database: MeMeetDatabase?, llmService: LLMService) {
        self.database = database
        self.llmService = llmService
        if database != nil {
            reloadThreads()
        }
    }

    func configure(database: MeMeetDatabase?) {
        self.database = database
        if database != nil {
            reloadThreads()
        }
    }

    func reloadThreads() {
        if let database {
            let fetched = database.fetchGlobalChatThreads(limit: 50)
            threads = fetched
            if let currentId = selectedThreadId, fetched.contains(where: { $0.id == currentId }) {
                messages = database.fetchGlobalChatMessages(threadId: currentId)
            } else if let first = fetched.first {
                selectedThreadId = first.id
                messages = database.fetchGlobalChatMessages(threadId: first.id)
            } else {
                selectedThreadId = nil
                messages = []
            }
        } else {
            if let currentId = selectedThreadId, threads.contains(where: { $0.id == currentId }) {
                messages = inMemoryMessagesByThread[currentId] ?? []
            } else if let first = threads.first {
                selectedThreadId = first.id
                messages = inMemoryMessagesByThread[first.id] ?? []
            } else {
                selectedThreadId = nil
                messages = []
            }
        }
    }

    func selectThread(id: Int64) {
        if selectedThreadId != id && isStreaming {
            cancelStreaming()
        }
        selectedThreadId = id
        errorMessage = nil
        if let database {
            messages = database.fetchGlobalChatMessages(threadId: id)
        } else {
            messages = inMemoryMessagesByThread[id] ?? []
        }
    }

    func createNewThread() {
        if isStreaming {
            cancelStreaming()
        }
        errorMessage = nil
        lastRetrievedCount = 0

        let defaultTitle = L10n.tr("New Question", ru: "Новый вопрос")
        if let database {
            let created = database.createGlobalChatThread(title: defaultTitle)
            threads.removeAll { $0.id == created.id }
            threads.insert(created, at: 0)
            selectedThreadId = created.id
            messages = []
        } else {
            let localId = allocateLocalThreadId()
            let created = GlobalChatThread(id: localId, title: defaultTitle)
            threads.insert(created, at: 0)
            selectedThreadId = localId
            inMemoryMessagesByThread[localId] = []
            messages = []
        }
    }

    func deleteThread(_ thread: GlobalChatThread) {
        if selectedThreadId == thread.id && isStreaming {
            cancelStreaming()
        }
        database?.deleteGlobalChatThread(id: thread.id)
        inMemoryMessagesByThread.removeValue(forKey: thread.id)
        threads.removeAll { $0.id == thread.id }

        if selectedThreadId == thread.id {
            if let next = threads.first {
                selectedThreadId = next.id
                if let database {
                    messages = database.fetchGlobalChatMessages(threadId: next.id)
                } else {
                    messages = inMemoryMessagesByThread[next.id] ?? []
                }
            } else {
                selectedThreadId = nil
                messages = []
            }
        }
        errorMessage = nil
    }

    func sendQuestion(
        _ rawText: String,
        meetings: [MeetingRecord],
        speakerProfiles: [SpeakerProfile],
        semanticEmbedder: SemanticEmbedder?,
        llmConfig: LLMConfiguration,
        apiKey: String?
    ) {
        let question = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isStreaming else { return }

        let activeMode: LLMProcessingMode = llmConfig.meetingSummaryMode != .off
            ? llmConfig.meetingSummaryMode
            : llmConfig.dictationMode
        guard activeMode != .off else {
            errorMessage = L10n.tr(
                "Configure a model (Offline LLM or Hybrid Cloud API) in Settings → AI & Models.",
                ru: "Подключите модель (Offline LLM или Hybrid Cloud API) в Settings → AI и модели."
            )
            return
        }

        let threadId = ensureActiveThread(forQuestion: question)

        // Persist and display the user message immediately
        let savedUser: GlobalChatMessage
        if let database {
            savedUser = database.insertGlobalChatMessage(
                threadId: threadId,
                role: .user,
                text: question,
                citations: []
            )
        } else {
            let localMsg = GlobalChatMessage(
                id: allocateLocalMessageId(),
                threadId: threadId,
                role: .user,
                text: question,
                citations: [],
                createdAt: Date()
            )
            inMemoryMessagesByThread[threadId, default: []].append(localMsg)
            savedUser = localMsg
        }

        messages.append(savedUser)
        touchThreadInList(id: threadId)

        let historySnapshot = messages
        let db = database
        let service = llmService
        let referenceDate = Date()
        let streamToken = UUID()

        errorMessage = nil
        isStreaming = true
        streamingAssistantText = ""
        lastRetrievedCount = 0
        activeStreamToken = streamToken

        streamingTask?.cancel()
        streamingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let retrieval = await Task.detached(priority: .userInitiated) {
                    Self.retrieveCrossMeetingContext(
                        question: question,
                        database: db,
                        meetings: meetings,
                        speakerProfiles: speakerProfiles,
                        semanticEmbedder: semanticEmbedder,
                        referenceDate: referenceDate
                    )
                }.value

                try Task.checkCancellation()
                guard self.activeStreamToken == streamToken else { return }

                self.lastRetrievedCount = retrieval.contexts.count
                let citations = retrieval.citations

                let result = try await service.chatAcrossAllMeetingsStreaming(
                    question: question,
                    retrievedMeetings: retrieval.contexts,
                    catalog: retrieval.catalog,
                    history: historySnapshot,
                    config: llmConfig,
                    apiKey: apiKey
                ) { [weak self] delta in
                    guard !delta.isEmpty else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.activeStreamToken == streamToken, self.isStreaming else { return }
                        self.streamingAssistantText += delta
                    }
                }

                try Task.checkCancellation()
                guard self.activeStreamToken == streamToken else { return }

                let trimmedResult = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalText = trimmedResult.isEmpty
                    ? self.streamingAssistantText.trimmingCharacters(in: .whitespacesAndNewlines)
                    : trimmedResult

                // Clear streaming state before finalizing so any late queued delta tasks become no-ops
                self.activeStreamToken = nil
                self.streamingTask = nil
                self.isStreaming = false
                self.streamingAssistantText = ""

                guard !finalText.isEmpty else { return }

                let savedAssistant: GlobalChatMessage
                if let database = self.database {
                    savedAssistant = database.insertGlobalChatMessage(
                        threadId: threadId,
                        role: .assistant,
                        text: finalText,
                        citations: citations
                    )
                } else {
                    let localMsg = GlobalChatMessage(
                        id: self.allocateLocalMessageId(),
                        threadId: threadId,
                        role: .assistant,
                        text: finalText,
                        citations: citations,
                        createdAt: Date()
                    )
                    self.inMemoryMessagesByThread[threadId, default: []].append(localMsg)
                    savedAssistant = localMsg
                }

                if self.selectedThreadId == threadId {
                    self.messages.append(savedAssistant)
                }
                self.touchThreadInList(id: threadId)
            } catch is CancellationError {
                guard self.activeStreamToken == streamToken else { return }
                self.activeStreamToken = nil
                self.streamingTask = nil
                self.isStreaming = false
                self.streamingAssistantText = ""
            } catch {
                guard self.activeStreamToken == streamToken else { return }
                self.activeStreamToken = nil
                self.streamingTask = nil
                self.isStreaming = false
                self.streamingAssistantText = ""
                if (error as NSError).domain == NSURLErrorDomain,
                   (error as NSError).code == NSURLErrorCancelled {
                    return
                }
                self.errorMessage = Self.localizedErrorMessage(for: error)
            }
        }
    }

    func cancelStreaming() {
        activeStreamToken = nil
        streamingTask?.cancel()
        streamingTask = nil
        isStreaming = false
        streamingAssistantText = ""
    }

    func populatePreviewData() {
        cancelStreaming()

        let now = Date()
        let thread1 = GlobalChatThread(
            id: 1,
            title: "v0.4 release & audio pipeline decisions",
            createdAt: now.addingTimeInterval(-320),
            updatedAt: now.addingTimeInterval(-45)
        )
        let thread2 = GlobalChatThread(
            id: 2,
            title: "Open action items assigned to Alex",
            createdAt: now.addingTimeInterval(-7_200),
            updatedAt: now.addingTimeInterval(-6_900)
        )

        let audioSyncCitation = GlobalChatCitation(
            meetingId: 1,
            title: "Product Sync — Audio & Diarization",
            dateLabel: "Today 14:20"
        )
        let archReviewCitation = GlobalChatCitation(
            meetingId: 2,
            title: "Architecture Review",
            dateLabel: "Yesterday 16:00"
        )

        let thread1Messages: [GlobalChatMessage] = [
            GlobalChatMessage(
                id: 1,
                threadId: thread1.id,
                role: .user,
                text: "What did we decide about the v0.4 release and audio pipeline?",
                citations: [],
                createdAt: now.addingTimeInterval(-120)
            ),
            GlobalChatMessage(
                id: 2,
                threadId: thread1.id,
                role: .assistant,
                text: """
                Across your recent meetings, the team aligned on the core **v0.4.0** release plan:

                - **Dual-channel `.m4a` recording & playback:** Mix mic + **Core Audio Process Tap** audio into AAC for click-to-seek transcripts and offline re-transcription (*Product Sync*).
                - **Per-app filter & Auto-LID (`tinylid`):** Scope capture to Zoom/Chrome/Slack with a speech-gated language pre-roll buffer.
                - **SSE Streaming & SQLite FTS5:** Live token streaming across Summary, Meeting Chat, and Ask All Meetings with instant full-text search (*Architecture Review*).

                ## Next Steps
                - [ ] **Alex:** Verify AAC mixing sync and click-to-seek accuracy on 60-minute calls.
                - [ ] **Sam:** Test per-app Process Tap recovery if a meeting app restarts mid-call.
                """,
                citations: [audioSyncCitation, archReviewCitation],
                createdAt: now.addingTimeInterval(-45)
            )
        ]

        let thread2Messages: [GlobalChatMessage] = [
            GlobalChatMessage(
                id: 3,
                threadId: thread2.id,
                role: .user,
                text: "What open action items were assigned to Alex this week?",
                citations: [],
                createdAt: now.addingTimeInterval(-7_000)
            ),
            GlobalChatMessage(
                id: 4,
                threadId: thread2.id,
                role: .assistant,
                text: """
                Alex has two open follow-ups from this week's calls:

                - [ ] Validate AAC audio mixing latency and click-to-seek alignment on 60-minute calls (**Product Sync — Audio & Diarization**).
                - [ ] Benchmark dictation accuracy with AirPods in a noisy room (**Product Sync — Audio & Diarization**).
                """,
                citations: [audioSyncCitation],
                createdAt: now.addingTimeInterval(-6_900)
            )
        ]

        threads = [thread1, thread2]
        selectedThreadId = thread1.id
        messages = thread1Messages
        inMemoryMessagesByThread = [
            thread1.id: thread1Messages,
            thread2.id: thread2Messages
        ]
        lastRetrievedCount = 2
        isStreaming = false
        streamingAssistantText = ""
        errorMessage = nil
    }

    // MARK: - Thread Helpers

    private func ensureActiveThread(forQuestion question: String) -> Int64 {
        let autoTitle = Self.makeThreadTitle(from: question)

        if let currentId = selectedThreadId,
           let idx = threads.firstIndex(where: { $0.id == currentId }) {
            let currentTitle = threads[idx].title.trimmingCharacters(in: .whitespacesAndNewlines)
            if messages.isEmpty || Self.isDefaultThreadTitle(currentTitle) {
                threads[idx].title = autoTitle
                threads[idx].updatedAt = Date()
                database?.updateGlobalChatThreadTitle(id: currentId, title: autoTitle)
            }
            return currentId
        }

        if let database {
            let created = database.createGlobalChatThread(title: autoTitle)
            threads.removeAll { $0.id == created.id }
            threads.insert(created, at: 0)
            selectedThreadId = created.id
            messages = []
            return created.id
        } else {
            let localId = allocateLocalThreadId()
            let created = GlobalChatThread(id: localId, title: autoTitle)
            threads.insert(created, at: 0)
            selectedThreadId = localId
            inMemoryMessagesByThread[localId] = []
            messages = []
            return localId
        }
    }

    private func touchThreadInList(id: Int64) {
        guard let idx = threads.firstIndex(where: { $0.id == id }) else { return }
        var thread = threads.remove(at: idx)
        thread.updatedAt = Date()
        threads.insert(thread, at: 0)
    }

    private func allocateLocalThreadId() -> Int64 {
        let id = nextLocalThreadId
        nextLocalThreadId -= 1
        return id
    }

    private func allocateLocalMessageId() -> Int64 {
        let id = nextLocalMessageId
        nextLocalMessageId -= 1
        return id
    }

    private static func isDefaultThreadTitle(_ title: String) -> Bool {
        if title.isEmpty { return true }
        let lower = title.lowercased()
        return lower == "new question"
            || lower == "новый вопрос"
            || lower == "new chat"
            || lower == "новый чат"
    }

    private static func makeThreadTitle(from question: String) -> String {
        let collapsed = question
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > 48 else {
            return collapsed.isEmpty ? L10n.tr("New Question", ru: "Новый вопрос") : collapsed
        }
        return String(collapsed.prefix(48)).trimmingCharacters(in: .whitespaces) + "…"
    }

    // MARK: - Cross-Meeting Hybrid Retrieval (Semantic + Lexical + FTS5)

    private struct CrossMeetingRetrievalResult: Sendable {
        let contexts: [RetrievedMeetingContext]
        let catalog: [MeetingCatalogItem]
        let citations: [GlobalChatCitation]
    }

    nonisolated private static func retrieveCrossMeetingContext(
        question: String,
        database: MeMeetDatabase?,
        meetings: [MeetingRecord],
        speakerProfiles: [SpeakerProfile],
        semanticEmbedder: SemanticEmbedder?,
        referenceDate: Date
    ) -> CrossMeetingRetrievalResult {
        let maxRetrievedMeetings = 8
        let speakerNamesById: [Int64: String] = Dictionary(
            uniqueKeysWithValues: speakerProfiles.map { ($0.id, $0.name) }
        )

        var contexts: [RetrievedMeetingContext] = []
        let catalog: [MeetingCatalogItem]

        if let database {
            // 1. Semantic + lexical + temporal + speaker ranking across meetings
            contexts = MeetingContextRetriever.retrieve(
                query: question,
                selectedText: "",
                database: database,
                referenceDate: referenceDate,
                maxMeetings: 6,
                maxTotalChars: 12_000,
                embedder: semanticEmbedder
            )

            // 2. Exact SQLite FTS5 keyword hits across meetings & transcript segments
            let ftsHits = database.searchFTS(query: question, limit: 20)
            var ftsMeetingOrder: [Int64] = []
            var ftsSegmentIdsByMeeting: [Int64: [Int64]] = [:]

            for hit in ftsHits where hit.kind == .meeting || hit.kind == .segment {
                let meetingId: Int64? = hit.parentMeetingId ?? (hit.kind == .meeting ? hit.recordId : nil)
                guard let meetingId else { continue }
                if !ftsMeetingOrder.contains(meetingId) {
                    ftsMeetingOrder.append(meetingId)
                }
                if hit.kind == .segment {
                    ftsSegmentIdsByMeeting[meetingId, default: []].append(hit.recordId)
                }
            }

            var indexByMeetingId: [Int64: Int] = [:]
            for (idx, ctx) in contexts.enumerated() {
                indexByMeetingId[ctx.meetingId] = idx
            }

            for meetingId in ftsMeetingOrder {
                let matchedSegIds = Set(ftsSegmentIdsByMeeting[meetingId] ?? [])

                if let existingIdx = indexByMeetingId[meetingId] {
                    // Ensure exact FTS-matched transcript lines are present in the existing meeting's excerpts
                    if !matchedSegIds.isEmpty,
                       let allSegments = try? database.fetchMeetingSegments(meetingId: meetingId),
                       !allSegments.isEmpty {
                        let existing = contexts[existingIdx]
                        let enrichedExcerpts = mergeFTSExcerpts(
                            existingExcerpts: existing.excerpts,
                            segments: allSegments,
                            matchedSegmentIds: matchedSegIds,
                            speakerNamesById: speakerNamesById
                        )
                        contexts[existingIdx] = RetrievedMeetingContext(
                            meetingId: existing.meetingId,
                            title: existing.title,
                            startedAt: existing.startedAt,
                            speakers: existing.speakers,
                            summaryMarkdown: existing.summaryMarkdown,
                            excerpts: enrichedExcerpts,
                            relevanceScore: existing.relevanceScore + 2.0
                        )
                    }
                } else if contexts.count < maxRetrievedMeetings {
                    if let ftsContext = buildFTSMeetingContext(
                        meetingId: meetingId,
                        matchedSegmentIds: matchedSegIds,
                        database: database,
                        fallbackMeetings: meetings,
                        speakerNamesById: speakerNamesById,
                        maxChars: 2_200
                    ) {
                        indexByMeetingId[meetingId] = contexts.count
                        contexts.append(ftsContext)
                    }
                }
            }

            // 3. Recent meetings catalog so the LLM knows what else exists
            catalog = MeetingContextRetriever.recentCatalog(
                database: database,
                limit: 25,
                referenceDate: referenceDate
            )
        } else {
            // In-memory fallback when database is unavailable (e.g. previews / unit tests)
            contexts = buildInMemoryFallbackContexts(
                question: question,
                meetings: meetings,
                maxMeetings: 5
            )
            catalog = meetings.prefix(25).map { meeting in
                MeetingCatalogItem(
                    id: meeting.id,
                    title: meeting.title,
                    dateLabel: formatCitationDate(meeting.startedAt, relativeTo: referenceDate),
                    speakers: []
                )
            }
        }

        // Build clickable citations from top retrieved meetings
        var seenCitationIds = Set<Int64>()
        var citations: [GlobalChatCitation] = []
        for ctx in contexts.prefix(6) {
            guard seenCitationIds.insert(ctx.meetingId).inserted else { continue }
            let cleanTitle = ctx.title.trimmingCharacters(in: .whitespacesAndNewlines)
            citations.append(GlobalChatCitation(
                meetingId: ctx.meetingId,
                title: cleanTitle.isEmpty
                    ? L10n.tr("Untitled Meeting", ru: "Встреча без названия")
                    : cleanTitle,
                dateLabel: formatCitationDate(ctx.startedAt, relativeTo: referenceDate)
            ))
        }

        return CrossMeetingRetrievalResult(
            contexts: contexts,
            catalog: catalog,
            citations: citations
        )
    }

    nonisolated private static func mergeFTSExcerpts(
        existingExcerpts: [String],
        segments: [MeetingSegment],
        matchedSegmentIds: Set<Int64>,
        speakerNamesById: [Int64: String]
    ) -> [String] {
        var result = existingExcerpts
        var existingSet = Set(existingExcerpts)
        var added = 0

        for seg in segments where matchedSegmentIds.contains(seg.id) {
            let line = formattedSegmentLine(seg, speakerNamesById: speakerNamesById)
            if existingSet.insert(line).inserted {
                result.append(line)
                added += 1
                if added >= 4 { break }
            }
        }
        return result
    }

    nonisolated private static func buildFTSMeetingContext(
        meetingId: Int64,
        matchedSegmentIds: Set<Int64>,
        database: MeMeetDatabase,
        fallbackMeetings: [MeetingRecord],
        speakerNamesById: [Int64: String],
        maxChars: Int
    ) -> RetrievedMeetingContext? {
        guard let meeting = database.fetchMeeting(id: meetingId)
            ?? fallbackMeetings.first(where: { $0.id == meetingId }) else {
            return nil
        }

        let segments = (try? database.fetchMeetingSegments(meetingId: meetingId)) ?? []
        var speakerSet = Set<String>()
        var speakers: [String] = []
        for seg in segments {
            let label = resolvedSpeakerLabel(for: seg, speakerNamesById: speakerNamesById)
            guard !label.isEmpty else { continue }
            if speakerSet.insert(label.lowercased()).inserted {
                speakers.append(label)
            }
        }

        var summary = meeting.summaryMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxSummary = max(500, Int(Double(maxChars) * 0.45))
        if summary.count > maxSummary {
            summary = String(summary.prefix(maxSummary)) + "…"
        }
        let excerptBudget = max(500, maxChars - summary.count)

        var selectedIndices = Set<Int>()
        if !matchedSegmentIds.isEmpty {
            for (idx, seg) in segments.enumerated() where matchedSegmentIds.contains(seg.id) {
                if idx > 0 { selectedIndices.insert(idx - 1) }
                selectedIndices.insert(idx)
                if idx + 1 < segments.count { selectedIndices.insert(idx + 1) }
            }
        }

        let orderedIndices = selectedIndices.isEmpty ? Array(segments.indices) : selectedIndices.sorted()
        var excerpts: [String] = []
        var used = 0
        for idx in orderedIndices {
            let line = formattedSegmentLine(segments[idx], speakerNamesById: speakerNamesById)
            if used + line.count + 1 > excerptBudget && !excerpts.isEmpty {
                break
            }
            excerpts.append(line)
            used += line.count + 1
        }

        return RetrievedMeetingContext(
            meetingId: meeting.id,
            title: meeting.title,
            startedAt: meeting.startedAt,
            speakers: speakers,
            summaryMarkdown: summary,
            excerpts: excerpts,
            relevanceScore: 5.5
        )
    }

    nonisolated private static func buildInMemoryFallbackContexts(
        question: String,
        meetings: [MeetingRecord],
        maxMeetings: Int
    ) -> [RetrievedMeetingContext] {
        guard !meetings.isEmpty else { return [] }
        let tokens = question
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 }

        let scored: [(meeting: MeetingRecord, score: Double)] = meetings.enumerated().map { idx, meeting in
            let haystack = "\(meeting.title) \(meeting.contextHint) \(meeting.summaryMarkdown) \(meeting.previewText)".lowercased()
            var score = max(0.0, 1.5 - Double(idx) * 0.1)
            for token in tokens where haystack.contains(token) {
                score += 2.5
            }
            return (meeting, score)
        }
        .sorted { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.01 { return lhs.score > rhs.score }
            return lhs.meeting.startedAt > rhs.meeting.startedAt
        }

        return scored.prefix(maxMeetings).map { item in
            let preview = item.meeting.previewText.trimmingCharacters(in: .whitespacesAndNewlines)
            return RetrievedMeetingContext(
                meetingId: item.meeting.id,
                title: item.meeting.title,
                startedAt: item.meeting.startedAt,
                speakers: [],
                summaryMarkdown: item.meeting.summaryMarkdown,
                excerpts: preview.isEmpty ? [] : [preview],
                relevanceScore: item.score
            )
        }
    }

    nonisolated private static func resolvedSpeakerLabel(
        for segment: MeetingSegment,
        speakerNamesById: [Int64: String]
    ) -> String {
        let trimmed = segment.speakerLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let profileId = segment.speakerProfileId, let name = speakerNamesById[profileId] {
            return name
        }
        return segment.channel.defaultSpeakerLabel
    }

    nonisolated private static func formattedSegmentLine(
        _ segment: MeetingSegment,
        speakerNamesById: [Int64: String]
    ) -> String {
        let speaker = resolvedSpeakerLabel(for: segment, speakerNamesById: speakerNamesById)
        return "[\(LLMService.formatTimestamp(segment.startSec))] \(speaker): \(segment.displayText)"
    }

    nonisolated private static func formatCitationDate(_ date: Date, relativeTo now: Date) -> String {
        let cal = Calendar.current
        let timeFmt = DateFormatter()
        timeFmt.dateFormat = "HH:mm"
        let timeStr = timeFmt.string(from: date)

        if cal.isDate(date, inSameDayAs: now) {
            return "\(L10n.tr("Today", ru: "Сегодня")) \(timeStr)"
        }
        if let yesterday = cal.date(byAdding: .day, value: -1, to: now),
           cal.isDate(date, inSameDayAs: yesterday) {
            return "\(L10n.tr("Yesterday", ru: "Вчера")) \(timeStr)"
        }
        let dateFmt = DateFormatter()
        dateFmt.locale = L10n.language.locale
        dateFmt.dateFormat = "MMM d, HH:mm"
        return dateFmt.string(from: date)
    }

    private static func localizedErrorMessage(for error: Error) -> String {
        if let llmError = error as? LLMError, let description = llmError.errorDescription {
            return description
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet:
                return L10n.tr(
                    "No internet connection. Check your network or switch to Offline LLM.",
                    ru: "Нет подключения к интернету. Проверьте сеть или переключитесь на Offline LLM."
                )
            case .cannotConnectToHost, .cannotFindHost:
                return L10n.tr(
                    "Could not reach the LLM server. Make sure Ollama / LM Studio or your API endpoint is running.",
                    ru: "Не удалось подключиться к LLM-серверу. Убедитесь, что Ollama / LM Studio или API-сервер запущен."
                )
            case .timedOut:
                return L10n.tr(
                    "The LLM request timed out. Please try again.",
                    ru: "Превышено время ожидания ответа от LLM. Попробуйте ещё раз."
                )
            default:
                break
            }
        }
        return error.localizedDescription
    }
}
