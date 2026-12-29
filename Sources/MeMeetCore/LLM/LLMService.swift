import Foundation

public enum LLMError: LocalizedError {
    case disabled
    case missingAPIKey(String)
    case invalidURL(String)
    case httpError(Int, String)
    case reasoningTruncated
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .disabled:
            return L10n.tr("LLM processing is disabled in Settings.", ru: "LLM-обработка выключена в настройках.")
        case .missingAPIKey(let provider):
            return L10n.tr("API key is not set for \(provider).", ru: "Не задан API-ключ для \(provider).")
        case .invalidURL(let u):
            return L10n.tr("Invalid server URL: \(u)", ru: "Некорректный URL сервера: \(u)")
        case .httpError(let code, let body):
            return "HTTP \(code): \(body.prefix(240))"
        case .reasoningTruncated:
            return L10n.tr(
                "The model exhausted its token limit on reasoning and returned no text. Try a non-reasoning model or increase provider limits.",
                ru: "Модель израсходовала лимит токенов на рассуждение (reasoning) и не вернула текст. Попробуйте не-reasoning модель или проверьте лимиты провайдера."
            )
        case .emptyResponse:
            return L10n.tr("The model returned an empty response.", ru: "Модель вернула пустой ответ.")
        }
    }
}

public typealias LLMServiceError = LLMError

public struct LLMUsageStats: Equatable, Sendable {
    public let inputTokens: Int
    public let outputTokens: Int
    public let cachedInputTokens: Int
    public let cacheWriteTokens: Int

    public init(
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cachedInputTokens: Int = 0,
        cacheWriteTokens: Int = 0
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.cacheWriteTokens = cacheWriteTokens
    }

    public var cacheHitRatio: Double {
        guard inputTokens > 0 else { return 0 }
        return min(1.0, Double(cachedInputTokens) / Double(inputTokens))
    }

    public var hasData: Bool {
        inputTokens > 0 || outputTokens > 0 || cachedInputTokens > 0 || cacheWriteTokens > 0
    }
}

public struct LLMChatResponse: Equatable, Sendable {
    public let text: String
    public let usage: LLMUsageStats?

    public init(text: String, usage: LLMUsageStats? = nil) {
        self.text = text
        self.usage = usage
    }
}

public typealias LLMTextResult = LLMChatResponse

public enum SSEChunkResult: Equatable, Sendable {
    case delta(String)
    case done
    case ignore
}

public struct SystemPromptBlock: Equatable, Sendable {
    public let text: String
    public let cacheable: Bool
    /// Separator used when flattening blocks into a single string (OpenAI / local KV-cache).
    public let joinSeparator: String

    public init(text: String, cacheable: Bool = false, joinSeparator: String = "\n\n") {
        self.text = text
        self.cacheable = cacheable
        self.joinSeparator = joinSeparator
    }

    public static func flatten(_ blocks: [SystemPromptBlock]) -> String {
        let nonEmpty = blocks.filter { !$0.text.isEmpty }
        guard let first = nonEmpty.first else { return "" }
        var out = first.text
        for block in nonEmpty.dropFirst() {
            out += block.joinSeparator + block.text
        }
        return out
    }
}

public struct PromptCacheOptions: Equatable, Sendable {
    /// Stable routing key (<= 64 chars) used as OpenAI `prompt_cache_key` and OpenRouter `session_id`.
    public let cacheKey: String?
    /// Place an explicit cache breakpoint on the latest conversation turn for explicit-caching providers (Anthropic, OpenRouter Claude/Gemini).
    public let cacheConversationTail: Bool

    public init(cacheKey: String? = nil, cacheConversationTail: Bool = false) {
        self.cacheKey = cacheKey
        self.cacheConversationTail = cacheConversationTail
    }

    public static let none = PromptCacheOptions()
}

public final class LLMService: @unchecked Sendable {
    public static let defaultChatMaxTurns = 40
    public static let defaultChatTrimBatch = 16
    public static let defaultLiveTranscriptChunkSize = 25

    private let session: URLSession
    private let fallbackLock = NSLock()
    private var modelsRequiringMinimalEffort: Set<String> = []
    private var modelsDisallowingThinkingParam: Set<String> = []

    public enum ThinkingParamStrategy: String, Sendable {
        case disable
        case minimal
        case omit
    }

    private func thinkingPreference(for cacheKey: String) -> ThinkingParamStrategy {
        fallbackLock.lock()
        defer { fallbackLock.unlock() }
        if modelsDisallowingThinkingParam.contains(cacheKey) { return .omit }
        if modelsRequiringMinimalEffort.contains(cacheKey) { return .minimal }
        return .disable
    }

    private func recordThinkingFallback(_ strategy: ThinkingParamStrategy, for cacheKey: String) {
        fallbackLock.lock()
        defer { fallbackLock.unlock() }
        switch strategy {
        case .minimal:
            modelsRequiringMinimalEffort.insert(cacheKey)
        case .omit:
            modelsDisallowingThinkingParam.insert(cacheKey)
        case .disable:
            break
        }
    }

    public init(timeoutSeconds: TimeInterval = 45) {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = timeoutSeconds
        cfg.timeoutIntervalForResource = timeoutSeconds + 15
        self.session = URLSession(configuration: cfg)
    }

    public init(session: URLSession) {
        self.session = session
    }

    /// Polishes a voice dictation using user's dictionary and recent learned correction pairs as few-shot context.
    public func polishDictation(
        text: String,
        config: LLMConfiguration,
        apiKey: String,
        dictionaryTerms: [String],
        recentCorrections: [CorrectionPair],
        appContext: String?
    ) async throws -> String {
        guard config.dictationMode != .off else { return text }

        let dictList = dictionaryTerms.prefix(40).joined(separator: ", ")
        let fewShot = recentCorrections.prefix(15)
            .map { "- \"\($0.wrongText)\" -> \"\($0.rightText)\"" }
            .joined(separator: "\n")

        var system = """
        You are an ultra-fast, faithful voice-dictation post-processor for Russian and English (including mixed Ru+En tech speech).
        Rules:
        1. Fix obvious speech-recognition typos, English technical terms/brands, punctuation, and capitalization.
        2. Remove verbal fillers ("um", "uh", "ээ", "мм", "ну типа") only if they are pure hesitation; preserve the speaker's exact meaning, language, and tone.
        3. NEVER add commentary, explanations, quotes, or prefixes. Return ONLY the cleaned text.
        """
        if !dictList.isEmpty {
            system += "\nUser personal dictionary (prefer exact spelling): \(dictList)"
        }
        if !fewShot.isEmpty {
            system += "\nUser's past corrections (apply similar patterns):\n\(fewShot)"
        }
        if let appContext, !appContext.isEmpty {
            system += "\nActive app context: \(appContext)"
        }

        let cleaned = try await complete(
            mode: config.dictationMode,
            config: config,
            apiKey: apiKey,
            systemPrompt: system,
            userPrompt: text,
            temperature: 0.1,
            maxTokens: 2048,
            disableThinking: true
        )
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? text : trimmed
    }

    private static func buildMeetingSummaryPrompts(
        title: String,
        contextHint: String,
        segments: [MeetingSegment]
    ) -> (system: String, user: String) {
        let transcript = segments.map { seg in
            "[\(Self.formatTimestamp(seg.startSec))] \(seg.speakerLabel): \(seg.displayText)"
        }.joined(separator: "\n")

        let system = """
        You are a meeting notes assistant (like Granola). Write the summary in the primary language spoken in the meeting, keeping technical terms and proper names in their original spelling.
        Output format (clean Markdown, concise, no fluff):
        1. Start IMMEDIATELY with 2–3 concise sentences capturing the essence of the conversation — WITHOUT a "Summary" or "Overview" heading!
        2. Below, include only the sections that actually have content from the transcript (omit empty sections completely), using headings in the meeting's language:
        ## Key Decisions
        ## Action Items
        (use a checklist `- [ ] **Owner:** task`)
        ## Details & Context
        Rely strictly on facts from the transcript; never fabricate details.
        """

        var user = "Meeting: \(title)\n"
        if !contextHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            user += "Context / participants: \(contextHint)\n"
        }
        user += "\nTranscript:\n\(transcript)"
        return (system, user)
    }

    /// Generates structured meeting notes (Summary, Decisions, Action Items, Open Questions) from speaker-labeled segments.
    public func generateMeetingSummary(
        title: String,
        contextHint: String,
        segments: [MeetingSegment],
        config: LLMConfiguration,
        apiKey: String
    ) async throws -> String {
        guard config.meetingSummaryMode != .off else {
            throw LLMError.disabled
        }
        guard !segments.isEmpty else {
            throw LLMError.emptyResponse
        }

        let prompts = Self.buildMeetingSummaryPrompts(
            title: title,
            contextHint: contextHint,
            segments: segments
        )

        return try await complete(
            mode: config.meetingSummaryMode,
            config: config,
            apiKey: apiKey,
            systemPrompt: prompts.system,
            userPrompt: prompts.user,
            temperature: 0.25,
            maxTokens: 4096
        )
    }

    /// Streaming variant of meeting summary generation using SSE.
    public func summarizeMeetingStreaming(
        meetingTitle: String,
        contextHint: String,
        segments: [MeetingSegment],
        config: LLMConfiguration,
        apiKey: String?,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        guard config.meetingSummaryMode != .off else {
            throw LLMError.disabled
        }
        guard !segments.isEmpty else {
            throw LLMError.emptyResponse
        }

        let prompts = Self.buildMeetingSummaryPrompts(
            title: meetingTitle,
            contextHint: contextHint,
            segments: segments
        )

        let result = try await streamTurnsWithUsage(
            mode: config.meetingSummaryMode,
            config: config,
            apiKey: apiKey ?? "",
            systemBlocks: [SystemPromptBlock(text: prompts.system, cacheable: false)],
            turns: [(role: "user", content: prompts.user)],
            temperature: 0.25,
            maxTokens: 4096,
            cacheOptions: .none,
            onDelta: onDelta
        )
        return result.text
    }

    /// Multi-turn chat about a meeting's transcript, summary, and notes using the user's configured LLM.
    public func chatAboutMeeting(
        meetingId: Int64? = nil,
        title: String,
        contextHint: String,
        summaryMarkdown: String,
        segments: [MeetingSegment],
        history: [MeetingChatMessage],
        isLiveRecording: Bool = false,
        config: LLMConfiguration,
        apiKey: String
    ) async throws -> String {
        let result = try await chatAboutMeetingWithUsage(
            meetingId: meetingId,
            title: title,
            contextHint: contextHint,
            summaryMarkdown: summaryMarkdown,
            segments: segments,
            history: history,
            isLiveRecording: isLiveRecording,
            config: config,
            apiKey: apiKey
        )
        return result.text
    }

    /// Multi-turn meeting chat returning both assistant text and normalized prompt-cache usage metrics.
    /// Structures the prompt for maximum cache hit rate across multiple turns AND multiple chat threads
    /// on the same meeting (Anthropic, OpenRouter, OpenAI, Gemini, and local KV-cache servers).
    public func chatAboutMeetingWithUsage(
        meetingId: Int64? = nil,
        title: String,
        contextHint: String,
        summaryMarkdown: String,
        segments: [MeetingSegment],
        history: [MeetingChatMessage],
        isLiveRecording: Bool = false,
        config: LLMConfiguration,
        apiKey: String
    ) async throws -> LLMChatResponse {
        let mode: LLMProcessingMode = config.meetingSummaryMode != .off
            ? config.meetingSummaryMode
            : config.dictationMode
        guard mode != .off else {
            throw LLMError.disabled
        }

        let systemBlocks = Self.buildMeetingChatSystemBlocks(
            title: title,
            contextHint: contextHint,
            summaryMarkdown: summaryMarkdown,
            segments: segments,
            isLiveRecording: isLiveRecording
        )
        let turns = Self.prepareChatTurns(
            history: history,
            maxTurns: Self.defaultChatMaxTurns,
            trimBatch: Self.defaultChatTrimBatch
        )
        guard !turns.isEmpty else {
            throw LLMError.emptyResponse
        }

        let cacheOptions = PromptCacheOptions(
            cacheKey: Self.meetingCacheKey(meetingId: meetingId, title: title),
            cacheConversationTail: true
        )

        return try await completeTurnsWithUsage(
            mode: mode,
            config: config,
            apiKey: apiKey,
            systemBlocks: systemBlocks,
            turns: turns,
            temperature: 0.3,
            maxTokens: 2048,
            cacheOptions: cacheOptions
        )
    }

    /// Streaming multi-turn chat about a single meeting, reusing the prompt-cached system/context/history structure.
    public func chatAboutMeetingStreaming(
        meetingTitle: String,
        contextHint: String,
        summaryMarkdown: String,
        segments: [MeetingSegment],
        history: [MeetingChatMessage],
        question: String,
        config: LLMConfiguration,
        apiKey: String?,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> LLMTextResult {
        let mode: LLMProcessingMode = config.meetingSummaryMode != .off
            ? config.meetingSummaryMode
            : config.dictationMode
        guard mode != .off else {
            throw LLMError.disabled
        }

        let systemBlocks = Self.buildMeetingChatSystemBlocks(
            title: meetingTitle,
            contextHint: contextHint,
            summaryMarkdown: summaryMarkdown,
            segments: segments,
            isLiveRecording: false
        )

        var rawTurns: [(role: String, content: String)] = history.map { (role: $0.role.rawValue, content: $0.text) }
        let cleanQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanQuestion.isEmpty {
            let alreadyTrailingUser = history.last.map {
                $0.role == .user && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == cleanQuestion
            } ?? false
            if !alreadyTrailingUser {
                rawTurns.append((role: "user", content: cleanQuestion))
            }
        }

        let turns = Self.prepareNormalizedTurns(
            rawTurns,
            maxTurns: Self.defaultChatMaxTurns,
            trimBatch: Self.defaultChatTrimBatch
        )
        guard !turns.isEmpty else {
            throw LLMError.emptyResponse
        }

        let meetingId = history.first(where: { $0.meetingId > 0 })?.meetingId
        let cacheOptions = PromptCacheOptions(
            cacheKey: Self.meetingCacheKey(meetingId: meetingId, title: meetingTitle),
            cacheConversationTail: true
        )

        return try await streamTurnsWithUsage(
            mode: mode,
            config: config,
            apiKey: apiKey ?? "",
            systemBlocks: systemBlocks,
            turns: turns,
            temperature: 0.3,
            maxTokens: 2048,
            cacheOptions: cacheOptions,
            onDelta: onDelta
        )
    }

    /// Streaming cross-meeting Q&A grounded in retrieved meeting summaries, speaker excerpts, dates, and catalog.
    public func chatAcrossAllMeetingsStreaming(
        question: String,
        retrievedMeetings: [RetrievedMeetingContext],
        catalog: [MeetingCatalogItem],
        history: [GlobalChatMessage],
        config: LLMConfiguration,
        apiKey: String?,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> LLMTextResult {
        let mode: LLMProcessingMode = config.meetingSummaryMode != .off
            ? config.meetingSummaryMode
            : config.dictationMode
        guard mode != .off else {
            throw LLMError.disabled
        }

        let systemBlocks = Self.buildGlobalMeetingsChatSystemBlocks(
            retrievedMeetings: retrievedMeetings,
            catalog: catalog
        )

        var rawTurns: [(role: String, content: String)] = history.map { (role: $0.role.rawValue, content: $0.text) }
        let cleanQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanQuestion.isEmpty {
            let alreadyTrailingUser = history.last.map {
                $0.role == .user && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == cleanQuestion
            } ?? false
            if !alreadyTrailingUser {
                rawTurns.append((role: "user", content: cleanQuestion))
            }
        }

        let turns = Self.prepareNormalizedTurns(
            rawTurns,
            maxTurns: Self.defaultChatMaxTurns,
            trimBatch: Self.defaultChatTrimBatch
        )
        guard !turns.isEmpty else {
            throw LLMError.emptyResponse
        }

        let cacheOptions = PromptCacheOptions(
            cacheKey: "memeet-global-meetings-chat",
            cacheConversationTail: true
        )

        return try await streamTurnsWithUsage(
            mode: mode,
            config: config,
            apiKey: apiKey ?? "",
            systemBlocks: systemBlocks,
            turns: turns,
            temperature: 0.3,
            maxTokens: 2048,
            cacheOptions: cacheOptions,
            onDelta: onDelta
        )
    }

    /// Builds prefix-stable system prompt blocks for cross-meeting global Q&A.
    public static func buildGlobalMeetingsChatSystemBlocks(
        retrievedMeetings: [RetrievedMeetingContext],
        catalog: [MeetingCatalogItem]
    ) -> [SystemPromptBlock] {
        let instructions = """
        You are a helpful AI assistant inside MeMeet that answers questions across all of the user's recorded meetings.
        Rules:
        1. Reply concisely and clearly in the language of the user's question, using clean Markdown formatting.
        2. Ground every answer strictly in the provided meeting summaries, speaker excerpts, dates, and catalog. Never fabricate decisions, action items, owners, dates, or quotes.
        3. Whenever you reference a decision, action item, quote, or fact from a meeting, cite the exact meeting title and date (e.g. **"Sprint Planning" (2026-04-12 14:00)**).
        4. If the answer cannot be found in the provided meetings, say so honestly instead of guessing.
        """

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm"

        var contextSections: [String] = []
        if !retrievedMeetings.isEmpty {
            var block = "=== RETRIEVED RELEVANT MEETINGS ===\n"
            for ctx in retrievedMeetings {
                let dateStr = df.string(from: ctx.startedAt)
                block += "\n[Meeting #\(ctx.meetingId)] \(ctx.title) | Date: \(dateStr)"
                if !ctx.speakers.isEmpty {
                    block += " | Speakers: \(ctx.speakers.joined(separator: ", "))"
                }
                block += "\n"
                let cleanSummary = ctx.summaryMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanSummary.isEmpty {
                    block += "Summary:\n\(cleanSummary)\n"
                }
                if !ctx.excerpts.isEmpty {
                    block += "Speaker excerpts:\n\(ctx.excerpts.joined(separator: "\n"))\n"
                }
            }
            contextSections.append(block.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        if !catalog.isEmpty {
            let loadedIds = Set(retrievedMeetings.map(\.meetingId))
            let otherItems = catalog.filter { !loadedIds.contains($0.id) }
            let catalogItems = otherItems.isEmpty ? catalog : otherItems
            var catalogBlock = "=== RECORDED MEETINGS CATALOG ===\n"
            for item in catalogItems {
                let spk = item.speakers.isEmpty ? "" : " · Speakers: \(item.speakers.joined(separator: ", "))"
                catalogBlock += "- #\(item.id): \(item.title) (\(item.dateLabel))\(spk)\n"
            }
            contextSections.append(catalogBlock.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        if contextSections.isEmpty {
            contextSections.append("=== RECORDED MEETINGS ===\nNo recorded meetings are currently available.")
        }

        return [
            SystemPromptBlock(text: instructions, cacheable: true),
            SystemPromptBlock(text: contextSections.joined(separator: "\n\n"), cacheable: true)
        ]
    }

    /// Builds prefix-stable system prompt blocks for meeting chat:
    /// 1. Stable block (cacheable): static assistant instructions + immutable meeting transcript
    ///    (for live recordings, locked in fixed-size segment chunks so growing utterances don't invalidate the prefix).
    /// 2. Secondary block: mutable meeting metadata (title, notes, summary) + any unchunked live tail.
    /// Keeping transcript first ensures editing title/summary or opening a new chat thread still hits the transcript cache.
    public static func buildMeetingChatSystemBlocks(
        title: String,
        contextHint: String,
        summaryMarkdown: String,
        segments: [MeetingSegment],
        isLiveRecording: Bool = false,
        liveChunkSize: Int = LLMService.defaultLiveTranscriptChunkSize
    ) -> [SystemPromptBlock] {
        let instructions = """
        You are a helpful AI assistant inside MeMeet. Answer the user's questions strictly based on the contents of this specific meeting.
        Rules:
        1. Reply in the language of the user's question, concisely and clearly, with clean Markdown formatting.
        2. Ground every answer in facts and quotes from the transcript and notes. If something was not mentioned in the recording, say so honestly instead of guessing.
        3. When referencing a specific moment, briefly cite the speaker or timestamp.
        """

        let formatSegments: (ArraySlice<MeetingSegment>) -> String = { slice in
            slice.map { seg in
                "[\(Self.formatTimestamp(seg.startSec))] \(seg.speakerLabel): \(seg.displayText)"
            }.joined(separator: "\n")
        }

        let stableTranscript: String
        let liveTailTranscript: String

        if segments.isEmpty {
            stableTranscript = ""
            liveTailTranscript = ""
        } else if isLiveRecording {
            let chunk = max(1, liveChunkSize)
            let stableCount = (segments.count / chunk) * chunk
            stableTranscript = stableCount > 0 ? formatSegments(segments.prefix(stableCount)) : ""
            liveTailTranscript = stableCount < segments.count ? formatSegments(segments.dropFirst(stableCount)) : ""
        } else {
            stableTranscript = formatSegments(segments[...])
            liveTailTranscript = ""
        }

        var primaryText = instructions
        if !stableTranscript.isEmpty {
            primaryText += "\n\n=== MEETING TRANSCRIPT ===\n\(stableTranscript)"
        } else if segments.isEmpty {
            primaryText += "\n\n=== MEETING TRANSCRIPT ===\nTranscript is currently empty."
        } else {
            // Live recording before the first chunk boundary: keep header in Block 1 so live tail continues seamlessly
            primaryText += "\n\n=== MEETING TRANSCRIPT ==="
        }

        var blocks: [SystemPromptBlock] = [
            SystemPromptBlock(text: primaryText, cacheable: true)
        ]

        // Live tail immediately follows Block 1 with a single "\n" join separator so flat-prefix providers
        // (OpenAI, Gemini implicit, Ollama/MLX) see one continuous transcript even across chunk rollovers,
        // while explicit-breakpoint providers (Anthropic, OpenRouter Claude/Gemini) keep Block 1 frozen per chunk.
        if !liveTailTranscript.isEmpty {
            blocks.append(SystemPromptBlock(text: liveTailTranscript, cacheable: false, joinSeparator: "\n"))
        }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHint = contextHint.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSummary = summaryMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)

        var metaLines: [String] = []
        if !cleanTitle.isEmpty {
            metaLines.append("Title: \(cleanTitle)")
        }
        if !cleanHint.isEmpty {
            metaLines.append("Context / notes: \(cleanHint)")
        }
        if !metaLines.isEmpty || !cleanSummary.isEmpty {
            var metaSection = "=== MEETING METADATA ==="
            if !metaLines.isEmpty {
                metaSection += "\n" + metaLines.joined(separator: "\n")
            }
            if !cleanSummary.isEmpty {
                metaSection += "\n\nSummary:\n\(cleanSummary)"
            }
            // Cache metadata block when static (not sitting behind an actively growing live tail)
            let metadataCacheable = !isLiveRecording || liveTailTranscript.isEmpty
            blocks.append(SystemPromptBlock(text: metaSection, cacheable: metadataCacheable))
        }

        return blocks
    }

    /// Normalizes chat history into valid alternating user/assistant turns and applies deterministic
    /// batch trimming (instead of a sliding window) so conversation prefixes remain cache-stable.
    public static func prepareChatTurns(
        history: [MeetingChatMessage],
        maxTurns: Int = LLMService.defaultChatMaxTurns,
        trimBatch: Int = LLMService.defaultChatTrimBatch
    ) -> [(role: String, content: String)] {
        let rawTurns = history.map { (role: $0.role.rawValue, content: $0.text) }
        return prepareNormalizedTurns(rawTurns, maxTurns: maxTurns, trimBatch: trimBatch)
    }

    private static func prepareNormalizedTurns(
        _ rawTurns: [(role: String, content: String)],
        maxTurns: Int = LLMService.defaultChatMaxTurns,
        trimBatch: Int = LLMService.defaultChatTrimBatch
    ) -> [(role: String, content: String)] {
        var normalized: [(role: String, content: String)] = []

        for msg in rawTurns {
            let text = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let role = msg.role

            // Anthropic and Gemini require conversations to begin with a user turn
            if normalized.isEmpty && role != "user" {
                continue
            }

            if let last = normalized.last, last.role == role {
                normalized[normalized.count - 1].content += "\n\n" + text
            } else {
                normalized.append((role: role, content: text))
            }
        }

        let safeMax = max(2, maxTurns)
        guard normalized.count > safeMax else {
            return normalized
        }

        let safeBatch = max(2, trimBatch % 2 == 0 ? trimBatch : trimBatch + 1)
        let overflow = normalized.count - safeMax
        let batchesToDrop = ((overflow - 1) / safeBatch) + 1
        var start = min(batchesToDrop * safeBatch, max(0, normalized.count - 1))
        while start < normalized.count - 1 && normalized[start].role != "user" {
            start += 1
        }
        return Array(normalized[start...])
    }

    /// Stable <=64-char routing key shared across all chat threads of the same meeting.
    public static func meetingCacheKey(meetingId: Int64?, title: String) -> String {
        if let meetingId, meetingId > 0 {
            return "memeet-meeting-\(meetingId)"
        }
        var hash: UInt64 = 14695981039346656037
        for byte in title.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(format: "memeet-meeting-%016llx", hash)
    }

    public static func isOpenRouterEndpoint(_ baseURL: String) -> Bool {
        baseURL.localizedCaseInsensitiveContains("openrouter.ai")
    }

    public static func isOpenAIEndpoint(_ baseURL: String) -> Bool {
        guard let host = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() else {
            return false
        }
        return host == "api.openai.com" || host.hasSuffix(".openai.com")
    }

    /// OpenRouter forwards explicit Anthropic-style `cache_control` breakpoints for Claude and Gemini models.
    public static func openRouterSupportsExplicitCacheControl(model: String) -> Bool {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("anthropic/")
            || lower.contains("claude")
            || lower.hasPrefix("google/gemini")
    }

    /// Anthropic supports up to 4 concurrent breakpoints (system + rolling conversation tail).
    /// Gemini on OpenRouter honors ONLY the final `cache_control` breakpoint, so marking the
    /// changing last user message would miss on every turn; keep Gemini's breakpoint pinned on `system`.
    public static func openRouterSupportsTailCacheBreakpoint(model: String) -> Bool {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("anthropic/") || lower.contains("claude")
    }

    /// Formats the most recent Live Action session history entries (up to 5) for LLM context injection.
    /// Returns an empty string when `history` is empty.
    public static func formatLiveSessionHistory(_ history: [LiveActionHistoryEntry]) -> String {
        let recent = Array(history.suffix(5))
        guard !recent.isEmpty else { return "" }

        var lines: [String] = [
            "=== LIVE ACTION SESSION HISTORY (recent commands in this continuous voice session) ==="
        ]
        for (index, entry) in recent.enumerated() {
            let status = entry.succeeded ? "ok" : "error"
            let command = sanitizeLiveHistoryField(entry.command)
            let tool = sanitizeLiveHistoryField(entry.tool)
            let summary = sanitizeLiveHistoryField(entry.summary)
            let outcome = sanitizeLiveHistoryField(entry.outcome)

            var detailParts: [String] = []
            if !tool.isEmpty {
                detailParts.append("tool=\(tool)")
            }
            if !summary.isEmpty {
                detailParts.append(summary)
            }
            let details = detailParts.joined(separator: " — ")

            var line = "\(index + 1). [\(status)] User: \"\(command)\""
            if !details.isEmpty {
                line += " | \(details)"
            }
            if !outcome.isEmpty {
                line += " -> \(outcome)"
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private static func sanitizeLiveHistoryField(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Executes an inline Voice Command (rewrite selected text, draft a reply, or answer using local recorded meetings).
    /// Supports both zero-extra-latency preloaded meeting retrieval AND an on-demand `[[FETCH_MEETING: id]]` fallback
    /// that works uniformly across Ollama, LM Studio, MLX, OpenAI, OpenRouter, Claude, and Gemini.
    public func runVoiceCommand(
        command: String,
        context: SmartContextSnapshot,
        meetingContexts: [RetrievedMeetingContext],
        meetingCatalog: [MeetingCatalogItem],
        dictionaryTerms: [String],
        config: LLMConfiguration,
        apiKey: String,
        availableShortcuts: [String] = [],
        availableMCPTools: [MCPToolDescriptor] = [],
        uiSnapshot: UIInspectionSnapshot? = nil,
        referenceDate: Date = Date(),
        fetchMeetingById: (@Sendable (Int64) -> RetrievedMeetingContext?)? = nil,
        onStatusUpdate: (@Sendable (String) -> Void)? = nil,
        liveSessionHistory: [LiveActionHistoryEntry] = [],
        isLiveActionMode: Bool = false
    ) async throws -> VoiceCommandResult {
        let mode = config.voiceCommandMode
        guard mode != .off else {
            throw LLMError.disabled
        }
        let cleanCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCommand.isEmpty else {
            throw LLMError.emptyResponse
        }

        let outcomeMode: VoiceCommandOutcomeMode
        if isLiveActionMode {
            outcomeMode = .action
        } else if context.hasEditableInput && !context.selectedText.isEmpty {
            outcomeMode = .replaceSelection
        } else if context.hasEditableInput {
            outcomeMode = .insertAtCursor
        } else {
            outcomeMode = .answerCard
        }

        var loadedContexts = meetingContexts
        let canFetchMore = fetchMeetingById != nil && !meetingCatalog.isEmpty
        let enableActions = config.voiceCommandEnableActions || isLiveActionMode

        let firstBlocks = buildVoiceCommandSystemBlocks(
            outcomeMode: outcomeMode,
            dictionaryTerms: dictionaryTerms,
            meetingContexts: loadedContexts,
            meetingCatalog: canFetchMore ? meetingCatalog : [],
            allowFetchDirective: canFetchMore,
            enableActions: enableActions,
            availableShortcuts: availableShortcuts,
            availableMCPTools: availableMCPTools,
            uiSnapshot: uiSnapshot,
            referenceDate: referenceDate,
            liveSessionHistory: liveSessionHistory,
            isLiveActionMode: isLiveActionMode
        )
        let userPrompt = buildVoiceCommandUserPrompt(command: cleanCommand, context: context)
        let cacheOpts = PromptCacheOptions(
            cacheKey: isLiveActionMode ? "memeet-live-voice-cmd" : "memeet-voice-cmd",
            cacheConversationTail: false
        )

        let firstResp = try await completeTurnsWithUsage(
            mode: mode,
            config: config,
            apiKey: apiKey,
            systemBlocks: firstBlocks,
            turns: [(role: "user", content: userPrompt)],
            temperature: 0.25,
            maxTokens: 1024,
            cacheOptions: cacheOpts,
            disableThinking: true
        )
        var reply = firstResp.text
        var totalUsage = firstResp.usage

        // Optional 2nd pass if the model realized it needs full details of a listed recent meeting
        if canFetchMore,
           let requestedId = MeetingContextRetriever.parseFetchMeetingDirective(from: reply),
           !loadedContexts.contains(where: { $0.meetingId == requestedId }),
           let fetched = fetchMeetingById?(requestedId) {
            onStatusUpdate?(L10n.tr("Reading meeting…", ru: "Читаю созвон…"))
            loadedContexts.insert(fetched, at: 0)

            let secondBlocks = buildVoiceCommandSystemBlocks(
                outcomeMode: outcomeMode,
                dictionaryTerms: dictionaryTerms,
                meetingContexts: loadedContexts,
                meetingCatalog: [],
                allowFetchDirective: false,
                enableActions: enableActions,
                availableShortcuts: availableShortcuts,
                availableMCPTools: availableMCPTools,
                uiSnapshot: uiSnapshot,
                referenceDate: referenceDate,
                liveSessionHistory: liveSessionHistory,
                isLiveActionMode: isLiveActionMode
            )
            let secondResp = try await completeTurnsWithUsage(
                mode: mode,
                config: config,
                apiKey: apiKey,
                systemBlocks: secondBlocks,
                turns: [(role: "user", content: userPrompt)],
                temperature: 0.25,
                maxTokens: 1024,
                cacheOptions: cacheOpts,
                disableThinking: true
            )
            reply = secondResp.text
            if let u1 = totalUsage, let u2 = secondResp.usage {
                totalUsage = LLMUsageStats(
                    inputTokens: u1.inputTokens + u2.inputTokens,
                    outputTokens: u1.outputTokens + u2.outputTokens,
                    cachedInputTokens: u1.cachedInputTokens + u2.cachedInputTokens,
                    cacheWriteTokens: u1.cacheWriteTokens + u2.cacheWriteTokens
                )
            } else {
                totalUsage = secondResp.usage ?? totalUsage
            }
        }

        let cleanedOutput = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedOutput.isEmpty else {
            throw LLMError.emptyResponse
        }

        if enableActions,
           let plan = VoiceActionEngine.parseActionDirective(
               from: cleanedOutput,
               commandText: cleanCommand,
               referencedMeetings: loadedContexts.map(\.title),
               uiSnapshot: uiSnapshot
           ) {
            return VoiceCommandResult(
                commandText: cleanCommand,
                outputText: plan.summary,
                mode: .action,
                referencedMeetings: loadedContexts.map(\.title),
                usedMeetingsContext: !loadedContexts.isEmpty,
                actionPlan: plan,
                llmUsage: totalUsage
            )
        }

        return VoiceCommandResult(
            commandText: cleanCommand,
            outputText: cleanedOutput,
            mode: isLiveActionMode ? .answerCard : outcomeMode,
            referencedMeetings: loadedContexts.map(\.title),
            usedMeetingsContext: !loadedContexts.isEmpty,
            llmUsage: totalUsage
        )
    }

    /// Builds prefix-stable system prompt blocks for Voice Command & Live Action Mode:
    /// - Block 1 (`cacheable: true`): static instructions, personal dictionary, built-in/Shortcuts/MCP tool schemas
    ///   (no changing timestamps or per-window UI lists so prompt caches stay hot across turns).
    /// - Block 2 (`cacheable: false`): dynamic timestamp, active window UI elements, session history, and meetings.
    private func buildVoiceCommandSystemBlocks(
        outcomeMode: VoiceCommandOutcomeMode,
        dictionaryTerms: [String],
        meetingContexts: [RetrievedMeetingContext],
        meetingCatalog: [MeetingCatalogItem],
        allowFetchDirective: Bool,
        enableActions: Bool,
        availableShortcuts: [String],
        availableMCPTools: [MCPToolDescriptor],
        uiSnapshot: UIInspectionSnapshot?,
        referenceDate: Date,
        liveSessionHistory: [LiveActionHistoryEntry] = [],
        isLiveActionMode: Bool = false
    ) -> [SystemPromptBlock] {
        let modeInstruction: String
        if isLiveActionMode {
            modeInstruction = """
            Mode: LIVE ACTION MODE (PURE COMMAND MODE).
            The user is in a continuous hands-free macOS voice command session.
            Rules:
            1. Every spoken utterance is an actionable macOS command or a follow-up to the LIVE ACTION SESSION HISTORY below — NEVER treat the utterance as raw dictation replacement/paste.
            2. Prefer returning a single [[ACTION]] block that executes the requested command directly.
            3. Only type or insert text via `type_text` (always with a non-empty "text" string) when the user explicitly asks to write, type, enter, or add text (e.g. "напиши ...", "введи ...", "добавь ...", "type ...", "write ..."). NEVER use `type_text` when the user asks to click/select/choose an item ("выбери ...", "нажми ...", "select ...").
            4. Only return plain answer text (floating answer card, without [[ACTION]]) if the user explicitly asks an informational question (e.g. about a recorded meeting) that has no macOS action.
            """
        } else {
            switch outcomeMode {
            case .replaceSelection:
                modeInstruction = """
                Mode: INLINE REWRITE (editable text selection).
                Your output will IMMEDIATELY replace the user's selected text via paste.
                Rules:
                1. Return ONLY the final replacement text — zero preamble, zero explanations, zero surrounding quotation marks, no "Here is the rewritten text:".
                2. Follow the user's spoken instruction faithfully (tone, language, brevity, formatting, reply, translation, grammar fix, etc.).
                3. Preserve technical terms, URLs, mentions, and structure unless the instruction asks to change them.
                """
            case .insertAtCursor:
                modeInstruction = """
                Mode: INLINE COMPOSE (cursor inside an editable input field).
                Your output will IMMEDIATELY be pasted at the user's cursor.
                Rules:
                1. Return ONLY the final text to insert — zero preamble, zero meta-commentary, zero surrounding quotation marks.
                2. Follow the user's spoken instruction concisely and naturally in the requested language (or the instruction's language).
                """
            case .answerCard, .action:
                modeInstruction = """
                Mode: FLOATING ASSISTANT CARD (no editable text field is currently focused).
                Rules:
                1. If the user asks to draft a reply or rewrite the highlighted text, return ONLY the ready-to-copy message text with no preamble.
                2. If the user asks a question (e.g. about recorded meetings, decisions, or action items), answer concisely and clearly in the language of the command.
                """
            }
        }

        let factRuleIndex = isLiveActionMode ? "5." : "4."
        var staticBlock = """
        You are MeMeet Voice Command — an ultra-fast inline AI assistant on macOS invoked by voice.
        \(modeInstruction)
        \(factRuleIndex) Rely strictly on facts from the provided selection, session history, and recorded meetings. Never fabricate decisions, dates, or quotes.
        """

        let dictList = dictionaryTerms.prefix(35).joined(separator: ", ")
        if !dictList.isEmpty {
            staticBlock += "\nUser personal dictionary (prefer exact spelling): \(dictList)"
        }

        if enableActions {
            let staticTools = VoiceActionEngine.buildStaticToolsPromptSection(
                shortcuts: availableShortcuts,
                mcpTools: availableMCPTools,
                includeUITools: true
            )
            staticBlock += "\n\n\(staticTools)"
        }

        var dynamicParts: [String] = []
        if enableActions {
            let dynamicTools = VoiceActionEngine.buildDynamicToolsContextSection(
                uiSnapshot: uiSnapshot,
                referenceDate: referenceDate
            )
            if !dynamicTools.isEmpty {
                dynamicParts.append(dynamicTools)
            }
        }

        let liveHistoryBlock = Self.formatLiveSessionHistory(liveSessionHistory)
        if !liveHistoryBlock.isEmpty {
            dynamicParts.append(liveHistoryBlock)
        }

        let meetingBlock = MeetingContextRetriever.formatForPrompt(
            contexts: meetingContexts,
            catalog: allowFetchDirective ? meetingCatalog : [],
            referenceDate: referenceDate
        )
        if !meetingBlock.isEmpty {
            var block = meetingBlock
            if allowFetchDirective {
                block += "\nIf and ONLY if you need details from one of the unlisted meetings in OTHER RECENT MEETINGS above to answer accurately (or before executing an action that needs meeting details), respond with ONLY `[[FETCH_MEETING: id]]` and nothing else."
            }
            dynamicParts.append(block)
        }

        var blocks: [SystemPromptBlock] = [
            SystemPromptBlock(text: staticBlock, cacheable: true)
        ]
        if !dynamicParts.isEmpty {
            blocks.append(SystemPromptBlock(text: dynamicParts.joined(separator: "\n\n"), cacheable: false))
        }
        return blocks
    }

    private func buildVoiceCommandUserPrompt(command: String, context: SmartContextSnapshot) -> String {
        var parts: [String] = []

        var appMeta: [String] = []
        if !context.appName.isEmpty { appMeta.append("App: \(context.appName)") }
        if !context.windowTitle.isEmpty { appMeta.append("Window: \(context.windowTitle)") }
        if !appMeta.isEmpty {
            parts.append(appMeta.joined(separator: " | "))
        }

        if !context.selectedText.isEmpty {
            parts.append("Selected text:\n\"\"\"\n\(context.selectedText)\n\"\"\"")
        } else if !context.nearbyText.isEmpty {
            parts.append("Active field context:\n\"\"\"\n\(context.nearbyText)\n\"\"\"")
        }

        parts.append("Voice command: \(command)")
        return parts.joined(separator: "\n\n")
    }

    /// Plans the next Observe → Act → Verify turn for a multi-step macOS Voice Agent goal.
    /// Returns either a batch of 1–3 deterministic actions (`[[ACTIONS]]`), a completion confirmation (`[[DONE]]`),
    /// or an on-demand meeting fetch directive (`[[FETCH_MEETING: id]]`).
    public func planNextAgentTurn(
        goal: String,
        stepIndex: Int,
        maxSteps: Int,
        history: [AgentStepRecord],
        uiSnapshot: UIInspectionSnapshot,
        meetingContexts: [RetrievedMeetingContext],
        meetingCatalog: [MeetingCatalogItem],
        availableShortcuts: [String],
        availableMCPTools: [MCPToolDescriptor],
        config: LLMConfiguration,
        apiKey: String,
        referenceDate: Date = Date(),
        liveSessionHistory: [LiveActionHistoryEntry] = [],
        isLiveActionMode: Bool = false,
        visionSnapshot: VisionWindowSnapshot? = nil,
        visionFallbackEnabled: Bool = false
    ) async throws -> AgentTurnDirective {
        let mode = config.voiceCommandMode
        guard mode != .off else {
            throw LLMError.disabled
        }
        let cleanGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanGoal.isEmpty else {
            throw LLMError.emptyResponse
        }

        let effectiveVisionEnabled = visionFallbackEnabled || visionSnapshot != nil
        let systemPrompt = buildMultiStepAgentSystemPrompt(
            stepIndex: stepIndex,
            maxSteps: maxSteps,
            uiSnapshot: uiSnapshot,
            meetingContexts: meetingContexts,
            meetingCatalog: meetingCatalog,
            availableShortcuts: availableShortcuts,
            availableMCPTools: availableMCPTools,
            referenceDate: referenceDate,
            liveSessionHistory: liveSessionHistory,
            isLiveActionMode: isLiveActionMode,
            visionFallbackEnabled: effectiveVisionEnabled
        )
        let userPrompt = buildMultiStepAgentUserPrompt(
            goal: cleanGoal,
            history: history,
            uiSnapshot: uiSnapshot,
            visionSnapshot: visionSnapshot
        )

        let reply = try await complete(
            mode: mode,
            config: config,
            apiKey: apiKey,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            temperature: 0.15,
            maxTokens: 768,
            disableThinking: true,
            visionSnapshot: visionSnapshot
        )

        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if let directive = VoiceActionEngine.parseAgentDirective(
            from: trimmed,
            commandText: cleanGoal,
            referencedMeetings: meetingContexts.map(\.title),
            uiSnapshot: uiSnapshot
        ) {
            return directive
        }
        return .done(message: trimmed)
    }

    private func buildMultiStepAgentSystemPrompt(
        stepIndex: Int,
        maxSteps: Int,
        uiSnapshot: UIInspectionSnapshot,
        meetingContexts: [RetrievedMeetingContext],
        meetingCatalog: [MeetingCatalogItem],
        availableShortcuts: [String],
        availableMCPTools: [MCPToolDescriptor],
        referenceDate: Date,
        liveSessionHistory: [LiveActionHistoryEntry] = [],
        isLiveActionMode: Bool = false,
        visionFallbackEnabled: Bool = false
    ) -> String {
        var system = """
        You are MeMeet Multi-Step macOS Agent operating in an Observe → Act → Verify loop.
        Current turn: Step \(stepIndex) of \(maxSteps).

        RESPONSE FORMAT (output ONLY ONE of these three formats, with zero extra prose outside the tags):
        1. Execute 1 to 3 deterministic actions before re-observing the UI:
        [[ACTIONS]]
        [
          {"tool": "<tool_name>", "args": { ... }, "summary": "<short step summary in the user's language>"}
        ]
        [[/ACTIONS]]
        2. Conclude when the goal is complete (or when draft text is typed and ready for the user):
        [[DONE]] <short confirmation in the user's language> [[/DONE]]
        3. Fetch full context from an unlisted meeting listed under OTHER RECENT MEETINGS (only if needed before acting):
        [[FETCH_MEETING: id]]

        (Note: Always use [[ACTIONS]] [ ... ] [[/ACTIONS]] here rather than single [[ACTION]].)

        MACOS ERGONOMICS & SAFETY RULES:
        - Batch 1–3 deterministic steps together when safe to minimize latency (for example: open_app("Telegram") + press_hotkey("cmd+k") + type_text("Саша") in ONE batch, then observe the search results on the next step).
        - Use ONLY element IDs that actually appear in ACTIVE WINDOW UI ELEMENTS below. Never guess or invent an ID.
        - Prefer fast macOS keyboard shortcuts over hunting UI elements: cmd+k (Quick Search / Switcher in Telegram, Slack, Notion, Linear, Discord), cmd+l (address bar in Chrome/Safari), cmd+t (new tab), cmd+f (find).
        - SAFETY CHECKPOINT: NEVER bury an irreversible submit/send/delete/pay action in the middle of a navigation batch. Put submit: true, press_hotkey("return") to send, or clicking Send/Delete/Pay as the LAST action (or its own step) so MeMeet's safety checkpoint can pause for human confirmation.
        - If the user asked to write and send a message, either type it with submit: false for review or put submit: true on the final send step.
        - If a previous step failed or the window UI did not change, do NOT repeat the exact same failing call — try an alternative approach (e.g. press_hotkey("cmd+k"), click a different element, or scroll) or finish with [[DONE]] explaining what happened.
        - Rely strictly on facts from the UI and recorded meetings. Never fabricate names, dates, or quotes.
        """

        if isLiveActionMode {
            system += "\n\n" + """
            LIVE ACTION SESSION NOTE:
            - This goal is part of a continuous hands-free Live Action voice session.
            - Leverage prior steps in LIVE ACTION SESSION HISTORY below and the active frontmost window to resolve follow-up commands naturally, without repeating already-open apps or already-completed navigation unnecessarily.
            - Only type text via `type_text` when the user explicitly asked to write, type, enter, or add text.
            """
        }

        let toolsBlock = VoiceActionEngine.buildToolsPromptSection(
            shortcuts: availableShortcuts,
            mcpTools: availableMCPTools,
            uiSnapshot: uiSnapshot,
            referenceDate: referenceDate
        )
        if !toolsBlock.isEmpty {
            system += "\n\n\(toolsBlock)"
        }

        if visionFallbackEnabled {
            system += "\n\n" + """
            VISION FALLBACK TOOLS (optional visual interaction for canvas/WebView/unlabeled UIs):
            - click_screen_point: {"x": 0.0..1.0, "y": 0.0..1.0, "label": "<optional target description>", "double_click": false, "right_click": false} — click a normalized point relative to the active window screenshot (0.0,0.0 = top-left; 1.0,1.0 = bottom-right). Prefer `click_ui_element` when an Accessibility element ID exists; use `click_screen_point` when the target is only visible in the screenshot.
            - inspect_screen_vision: {} — capture a fresh screenshot of the frontmost window to inspect visually on the next step when Accessibility elements are missing or insufficient.
            """
        }

        let liveHistoryBlock = Self.formatLiveSessionHistory(liveSessionHistory)
        if !liveHistoryBlock.isEmpty {
            system += "\n\n\(liveHistoryBlock)"
        }

        let meetingBlock = MeetingContextRetriever.formatForPrompt(
            contexts: meetingContexts,
            catalog: meetingCatalog,
            referenceDate: referenceDate
        )
        if !meetingBlock.isEmpty {
            system += "\n\n\(meetingBlock)"
        }

        return system
    }

    private func buildMultiStepAgentUserPrompt(
        goal: String,
        history: [AgentStepRecord],
        uiSnapshot: UIInspectionSnapshot,
        visionSnapshot: VisionWindowSnapshot? = nil
    ) -> String {
        var parts: [String] = []
        parts.append("Goal: \(goal)")

        if !uiSnapshot.appName.isEmpty || !uiSnapshot.windowTitle.isEmpty {
            var meta: [String] = []
            if !uiSnapshot.appName.isEmpty { meta.append("App: \(uiSnapshot.appName)") }
            if !uiSnapshot.windowTitle.isEmpty { meta.append("Window: \(uiSnapshot.windowTitle)") }
            parts.append("Frontmost context: \(meta.joined(separator: " | "))")
        }

        if let visionSnapshot {
            parts.append(
                "Attached screenshot: frontmost window of \(visionSnapshot.appName) (\(visionSnapshot.imageWidth)x\(visionSnapshot.imageHeight) px). Normalized coordinates (x, y) in [0.0, 1.0] map from top-left (0.0, 0.0) to bottom-right (1.0, 1.0) of this window."
            )
        }

        if history.isEmpty {
            parts.append("Completed steps so far:\n(none yet)")
        } else {
            let formatted = history.enumerated().map { idx, record -> String in
                let status = record.succeeded ? "ok" : "error"
                return "\(idx + 1). [step \(record.stepNumber)] \(record.tool) (\(status)): \(record.summary) -> \(record.outcome)"
            }.joined(separator: "\n")
            parts.append("Completed steps so far:\n\(formatted)")
        }

        return parts.joined(separator: "\n\n")
    }

    /// Quick connectivity check for Settings ("Test Connection").
    public func testConnection(mode: LLMProcessingMode, config: LLMConfiguration, apiKey: String) async throws -> String {
        let reply = try await complete(
            mode: mode,
            config: config,
            apiKey: apiKey,
            systemPrompt: "Reply with exactly: OK",
            userPrompt: "Ping",
            temperature: 0.0,
            maxTokens: 512,
            allowReasoningFallback: true
        )
        return reply.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Multimodal Vision & SSE Streaming Helpers

    /// Builds a provider-specific multimodal user message attaching a JPEG window screenshot.
    public static func buildVisionUserMessagePayload(
        text: String,
        snapshot: VisionWindowSnapshot,
        provider: CloudLLMProvider,
        isLocal: Bool
    ) -> [String: Any] {
        if isLocal || provider == .openAICompatible {
            return [
                "role": "user",
                "content": [
                    ["type": "text", "text": text],
                    [
                        "type": "image_url",
                        "image_url": [
                            "url": "data:image/jpeg;base64,\(snapshot.base64JPEG)",
                            "detail": "high"
                        ]
                    ]
                ]
            ]
        }

        switch provider {
        case .openAICompatible:
            return [
                "role": "user",
                "content": [
                    ["type": "text", "text": text],
                    [
                        "type": "image_url",
                        "image_url": [
                            "url": "data:image/jpeg;base64,\(snapshot.base64JPEG)",
                            "detail": "high"
                        ]
                    ]
                ]
            ]
        case .anthropic:
            return [
                "role": "user",
                "content": [
                    [
                        "type": "image",
                        "source": [
                            "type": "base64",
                            "media_type": "image/jpeg",
                            "data": snapshot.base64JPEG
                        ]
                    ],
                    ["type": "text", "text": text]
                ]
            ]
        case .gemini:
            return [
                "role": "user",
                "parts": [
                    ["text": text],
                    [
                        "inlineData": [
                            "mimeType": "image/jpeg",
                            "data": snapshot.base64JPEG
                        ]
                    ]
                ]
            ]
        }
    }

    /// Parses a single Server-Sent Events (SSE) line across OpenAI-compatible/local, Anthropic, and Gemini providers.
    public static func parseSSELine(
        _ line: String,
        provider: CloudLLMProvider,
        isLocal: Bool
    ) -> SSEChunkResult {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .ignore }
        if trimmed.hasPrefix(":") || trimmed.hasPrefix("event:") || trimmed.hasPrefix("id:") || trimmed.hasPrefix("retry:") {
            return .ignore
        }
        guard trimmed.hasPrefix("data:") else {
            return .ignore
        }

        let payload = trimmed.dropFirst("data:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty else { return .ignore }
        if payload == "[DONE]" {
            return .done
        }

        guard let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .ignore
        }

        if isLocal || provider == .openAICompatible {
            guard let choices = json["choices"] as? [[String: Any]],
                  let first = choices.first,
                  let delta = first["delta"] as? [String: Any] else {
                return .ignore
            }
            if let content = delta["content"] as? String {
                return content.isEmpty ? .ignore : .delta(content)
            }
            if let parts = delta["content"] as? [[String: Any]] {
                let text = parts.compactMap { part -> String? in
                    let type = part["type"] as? String
                    if type == nil || type == "text" || type == "output_text" {
                        return part["text"] as? String
                    }
                    return nil
                }.joined()
                return text.isEmpty ? .ignore : .delta(text)
            }
            return .ignore
        }

        switch provider {
        case .openAICompatible:
            return .ignore
        case .anthropic:
            guard let eventType = json["type"] as? String else { return .ignore }
            if eventType == "message_stop" {
                return .done
            }
            if eventType == "content_block_delta",
               let delta = json["delta"] as? [String: Any] {
                let deltaType = delta["type"] as? String
                if deltaType == nil || deltaType == "text_delta",
                   let text = delta["text"] as? String, !text.isEmpty {
                    return .delta(text)
                }
            }
            return .ignore
        case .gemini:
            guard let candidates = json["candidates"] as? [[String: Any]],
                  let first = candidates.first,
                  let content = first["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]] else {
                return .ignore
            }
            let text = parts.compactMap { part -> String? in
                if (part["thought"] as? Bool) == true { return nil }
                return part["text"] as? String
            }.joined()
            return text.isEmpty ? .ignore : .delta(text)
        }
    }

    private struct StreamingUsageAccumulator {
        var inputTokens: Int = 0
        var outputTokens: Int = 0
        var cachedInputTokens: Int = 0
        var cacheWriteTokens: Int = 0

        mutating func ingest(line: String, provider: CloudLLMProvider, isLocal: Bool) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("data:") else { return }
            let payload = trimmed.dropFirst("data:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !payload.isEmpty, payload != "[DONE]",
                  let data = payload.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }

            if isLocal || provider == .openAICompatible {
                if let stats = LLMService.parseOpenAIUsage(from: json["usage"] as? [String: Any]) {
                    inputTokens = stats.inputTokens
                    outputTokens = stats.outputTokens
                    cachedInputTokens = stats.cachedInputTokens
                    cacheWriteTokens = stats.cacheWriteTokens
                }
                return
            }

            switch provider {
            case .openAICompatible:
                break
            case .anthropic:
                let eventType = json["type"] as? String
                if eventType == "message_start",
                   let message = json["message"] as? [String: Any],
                   let usage = message["usage"] as? [String: Any] {
                    let uncached = (usage["input_tokens"] as? Int) ?? 0
                    let cacheWrite = (usage["cache_creation_input_tokens"] as? Int) ?? 0
                    let cacheRead = (usage["cache_read_input_tokens"] as? Int) ?? 0
                    inputTokens = uncached + cacheWrite + cacheRead
                    cacheWriteTokens = cacheWrite
                    cachedInputTokens = cacheRead
                    if let out = usage["output_tokens"] as? Int {
                        outputTokens = max(outputTokens, out)
                    }
                } else if eventType == "message_delta",
                          let usage = json["usage"] as? [String: Any],
                          let out = usage["output_tokens"] as? Int {
                    outputTokens = max(outputTokens, out)
                }
            case .gemini:
                if let usage = json["usageMetadata"] as? [String: Any] {
                    if let inp = usage["promptTokenCount"] as? Int { inputTokens = inp }
                    if let out = usage["candidatesTokenCount"] as? Int { outputTokens = out }
                    if let cached = usage["cachedContentTokenCount"] as? Int { cachedInputTokens = cached }
                }
            }
        }

        func build() -> LLMUsageStats? {
            let stats = LLMUsageStats(
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                cachedInputTokens: cachedInputTokens,
                cacheWriteTokens: cacheWriteTokens
            )
            return stats.hasData ? stats : nil
        }
    }

    private static func parseSSEError(from line: String) -> LLMError? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else { return nil }
        let payload = trimmed.dropFirst("data:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty, payload != "[DONE]",
              let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if let errObj = json["error"] as? [String: Any] {
            let msg = (errObj["message"] as? String) ?? "\(errObj)"
            let code = (errObj["code"] as? Int) ?? 500
            return .httpError(code, msg)
        }
        return nil
    }

    // MARK: - Provider Dispatch

    private func complete(
        mode: LLMProcessingMode,
        config: LLMConfiguration,
        apiKey: String,
        systemPrompt: String,
        userPrompt: String,
        temperature: Double,
        maxTokens: Int,
        allowReasoningFallback: Bool = false,
        disableThinking: Bool = false,
        visionSnapshot: VisionWindowSnapshot? = nil
    ) async throws -> String {
        try await completeTurns(
            mode: mode,
            config: config,
            apiKey: apiKey,
            systemPrompt: systemPrompt,
            turns: [(role: "user", content: userPrompt)],
            temperature: temperature,
            maxTokens: maxTokens,
            allowReasoningFallback: allowReasoningFallback,
            disableThinking: disableThinking,
            visionSnapshot: visionSnapshot
        )
    }

    private func completeTurns(
        mode: LLMProcessingMode,
        config: LLMConfiguration,
        apiKey: String,
        systemPrompt: String,
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int,
        allowReasoningFallback: Bool = false,
        disableThinking: Bool = false,
        visionSnapshot: VisionWindowSnapshot? = nil
    ) async throws -> String {
        let blocks = systemPrompt.isEmpty ? [] : [SystemPromptBlock(text: systemPrompt, cacheable: false)]
        let response = try await completeTurnsWithUsage(
            mode: mode,
            config: config,
            apiKey: apiKey,
            systemBlocks: blocks,
            turns: turns,
            temperature: temperature,
            maxTokens: maxTokens,
            cacheOptions: .none,
            allowReasoningFallback: allowReasoningFallback,
            disableThinking: disableThinking,
            visionSnapshot: visionSnapshot
        )
        return response.text
    }

    private func completeTurnsWithUsage(
        mode: LLMProcessingMode,
        config: LLMConfiguration,
        apiKey: String,
        systemBlocks: [SystemPromptBlock],
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int,
        cacheOptions: PromptCacheOptions = .none,
        allowReasoningFallback: Bool = false,
        disableThinking: Bool = false,
        visionSnapshot: VisionWindowSnapshot? = nil
    ) async throws -> LLMChatResponse {
        switch mode {
        case .off:
            throw LLMError.disabled
        case .offlineLocal:
            return try await callOpenAICompatible(
                baseURL: config.localBaseURL,
                model: config.localModel,
                apiKey: nil,
                isLocal: true,
                systemBlocks: systemBlocks,
                turns: turns,
                temperature: temperature,
                maxTokens: maxTokens,
                cacheOptions: cacheOptions,
                allowReasoningFallback: allowReasoningFallback,
                disableThinking: disableThinking,
                visionSnapshot: visionSnapshot
            )
        case .cloudHybrid:
            let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else {
                throw LLMError.missingAPIKey(config.cloudProvider.displayName)
            }
            switch config.cloudProvider {
            case .openAICompatible:
                return try await callOpenAICompatible(
                    baseURL: config.cloudBaseURL,
                    model: config.cloudModel,
                    apiKey: key,
                    isLocal: false,
                    systemBlocks: systemBlocks,
                    turns: turns,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    cacheOptions: cacheOptions,
                    allowReasoningFallback: allowReasoningFallback,
                    disableThinking: disableThinking,
                    visionSnapshot: visionSnapshot
                )
            case .anthropic:
                return try await callAnthropic(
                    baseURL: config.cloudBaseURL,
                    model: config.cloudModel,
                    apiKey: key,
                    systemBlocks: systemBlocks,
                    turns: turns,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    cacheOptions: cacheOptions,
                    visionSnapshot: visionSnapshot
                )
            case .gemini:
                return try await callGemini(
                    baseURL: config.cloudBaseURL,
                    model: config.cloudModel,
                    apiKey: key,
                    systemBlocks: systemBlocks,
                    turns: turns,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    disableThinking: disableThinking,
                    visionSnapshot: visionSnapshot
                )
            }
        }
    }

    private func streamTurnsWithUsage(
        mode: LLMProcessingMode,
        config: LLMConfiguration,
        apiKey: String,
        systemBlocks: [SystemPromptBlock],
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int,
        cacheOptions: PromptCacheOptions = .none,
        disableThinking: Bool = false,
        visionSnapshot: VisionWindowSnapshot? = nil,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> LLMTextResult {
        switch mode {
        case .off:
            throw LLMError.disabled
        case .offlineLocal:
            return try await streamOpenAICompatible(
                baseURL: config.localBaseURL,
                model: config.localModel,
                apiKey: nil,
                isLocal: true,
                systemBlocks: systemBlocks,
                turns: turns,
                temperature: temperature,
                maxTokens: maxTokens,
                cacheOptions: cacheOptions,
                disableThinking: disableThinking,
                visionSnapshot: visionSnapshot,
                onDelta: onDelta
            )
        case .cloudHybrid:
            let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else {
                throw LLMError.missingAPIKey(config.cloudProvider.displayName)
            }
            switch config.cloudProvider {
            case .openAICompatible:
                return try await streamOpenAICompatible(
                    baseURL: config.cloudBaseURL,
                    model: config.cloudModel,
                    apiKey: key,
                    isLocal: false,
                    systemBlocks: systemBlocks,
                    turns: turns,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    cacheOptions: cacheOptions,
                    disableThinking: disableThinking,
                    visionSnapshot: visionSnapshot,
                    onDelta: onDelta
                )
            case .anthropic:
                return try await streamAnthropic(
                    baseURL: config.cloudBaseURL,
                    model: config.cloudModel,
                    apiKey: key,
                    systemBlocks: systemBlocks,
                    turns: turns,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    cacheOptions: cacheOptions,
                    visionSnapshot: visionSnapshot,
                    onDelta: onDelta
                )
            case .gemini:
                return try await streamGemini(
                    baseURL: config.cloudBaseURL,
                    model: config.cloudModel,
                    apiKey: key,
                    systemBlocks: systemBlocks,
                    turns: turns,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    disableThinking: disableThinking,
                    visionSnapshot: visionSnapshot,
                    onDelta: onDelta
                )
            }
        }
    }

    private func sendStreamingRequest(
        _ request: URLRequest,
        provider: CloudLLMProvider,
        isLocal: Bool,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> LLMTextResult {
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
                if errorData.count >= 16_384 { break }
            }
            let body = String(data: errorData, encoding: .utf8) ?? ""
            throw LLMServiceError.httpError(http.statusCode, body)
        }

        var accumulated = ""
        var usageAcc = StreamingUsageAccumulator()

        for try await line in bytes.lines {
            try Task.checkCancellation()
            usageAcc.ingest(line: line, provider: provider, isLocal: isLocal)
            switch Self.parseSSELine(line, provider: provider, isLocal: isLocal) {
            case .delta(let chunk):
                if !chunk.isEmpty {
                    accumulated += chunk
                    onDelta(chunk)
                }
            case .done:
                let finalText = Self.stripThinkBlocks(accumulated).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !finalText.isEmpty else { throw LLMError.emptyResponse }
                return LLMTextResult(text: finalText, usage: usageAcc.build())
            case .ignore:
                if let streamErr = Self.parseSSEError(from: line) {
                    throw streamErr
                }
            }
        }

        try Task.checkCancellation()
        let finalText = Self.stripThinkBlocks(accumulated).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !finalText.isEmpty else { throw LLMError.emptyResponse }
        return LLMTextResult(text: finalText, usage: usageAcc.build())
    }

    private func streamOpenAICompatible(
        baseURL: String,
        model: String,
        apiKey: String?,
        isLocal: Bool,
        systemBlocks: [SystemPromptBlock],
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int,
        cacheOptions: PromptCacheOptions = .none,
        disableThinking: Bool = false,
        visionSnapshot: VisionWindowSnapshot? = nil,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> LLMTextResult {
        let trimmedBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let endpoint = trimmedBase.hasSuffix("/chat/completions") ? trimmedBase : "\(trimmedBase)/chat/completions"
        guard let url = URL(string: endpoint) else {
            throw LLMError.invalidURL(endpoint)
        }
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let isOpenRouter = !isLocal && Self.isOpenRouterEndpoint(trimmedBase)
        let cacheKey = "\(trimmedBase.lowercased())|\(cleanModel.lowercased())"
        let initialStrategy: ThinkingParamStrategy = disableThinking ? thinkingPreference(for: cacheKey) : .omit

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let apiKey, !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        if isOpenRouter {
            req.setValue("https://github.com/servertdot/memeet", forHTTPHeaderField: "HTTP-Referer")
            req.setValue("MeMeet", forHTTPHeaderField: "X-Title")
        }

        let payload = Self.buildOpenAICompatiblePayload(
            baseURL: trimmedBase,
            model: model,
            isLocal: isLocal,
            systemBlocks: systemBlocks,
            turns: turns,
            temperature: temperature,
            maxTokens: maxTokens,
            cacheOptions: cacheOptions,
            disableThinking: disableThinking,
            thinkingStrategy: initialStrategy,
            visionSnapshot: visionSnapshot,
            stream: true
        )
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        return try await sendStreamingRequest(req, provider: .openAICompatible, isLocal: isLocal, onDelta: onDelta)
    }

    private func streamAnthropic(
        baseURL: String,
        model: String,
        apiKey: String,
        systemBlocks: [SystemPromptBlock],
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int,
        cacheOptions: PromptCacheOptions = .none,
        visionSnapshot: VisionWindowSnapshot? = nil,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> LLMTextResult {
        let trimmedBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let endpoint = trimmedBase.hasSuffix("/messages") ? trimmedBase : "\(trimmedBase)/messages"
        guard let url = URL(string: endpoint) else {
            throw LLMError.invalidURL(endpoint)
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let payload = Self.buildAnthropicPayload(
            model: model,
            systemBlocks: systemBlocks,
            turns: turns,
            temperature: temperature,
            maxTokens: maxTokens,
            cacheOptions: cacheOptions,
            visionSnapshot: visionSnapshot,
            stream: true
        )
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        return try await sendStreamingRequest(req, provider: .anthropic, isLocal: false, onDelta: onDelta)
    }

    private func streamGemini(
        baseURL: String,
        model: String,
        apiKey: String,
        systemBlocks: [SystemPromptBlock],
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int,
        disableThinking: Bool = false,
        visionSnapshot: VisionWindowSnapshot? = nil,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> LLMTextResult {
        let trimmedBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = "\(trimmedBase)/models/\(cleanModel):streamGenerateContent?alt=sse"
        guard let url = URL(string: endpoint) else {
            throw LLMError.invalidURL(endpoint)
        }

        let cacheKey = "gemini|\(cleanModel.lowercased())"
        let useThinkingZero = disableThinking && thinkingPreference(for: cacheKey) != .omit

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        let payload = Self.buildGeminiPayload(
            systemBlocks: systemBlocks,
            turns: turns,
            temperature: temperature,
            maxTokens: maxTokens,
            disableThinking: useThinkingZero,
            visionSnapshot: visionSnapshot
        )
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        return try await sendStreamingRequest(req, provider: .gemini, isLocal: false, onDelta: onDelta)
    }

    private func callOpenAICompatible(
        baseURL: String,
        model: String,
        apiKey: String?,
        isLocal: Bool,
        systemBlocks: [SystemPromptBlock],
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int,
        cacheOptions: PromptCacheOptions = .none,
        allowReasoningFallback: Bool = false,
        disableThinking: Bool = false,
        visionSnapshot: VisionWindowSnapshot? = nil
    ) async throws -> LLMChatResponse {
        let trimmedBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let endpoint = trimmedBase.hasSuffix("/chat/completions") ? trimmedBase : "\(trimmedBase)/chat/completions"
        guard let url = URL(string: endpoint) else {
            throw LLMError.invalidURL(endpoint)
        }
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let isOpenRouter = !isLocal && Self.isOpenRouterEndpoint(trimmedBase)
        let cacheKey = "\(trimmedBase.lowercased())|\(cleanModel.lowercased())"
        let initialStrategy: ThinkingParamStrategy = disableThinking ? thinkingPreference(for: cacheKey) : .omit

        func send(strategy: ThinkingParamStrategy) async throws -> LLMChatResponse {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let apiKey, !apiKey.isEmpty {
                req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            if isOpenRouter {
                req.setValue("https://github.com/servertdot/memeet", forHTTPHeaderField: "HTTP-Referer")
                req.setValue("MeMeet", forHTTPHeaderField: "X-Title")
            }

            let payload = Self.buildOpenAICompatiblePayload(
                baseURL: trimmedBase,
                model: model,
                isLocal: isLocal,
                systemBlocks: systemBlocks,
                turns: turns,
                temperature: temperature,
                maxTokens: maxTokens,
                cacheOptions: cacheOptions,
                disableThinking: disableThinking,
                thinkingStrategy: strategy,
                visionSnapshot: visionSnapshot
            )
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)

            let (data, response) = try await session.data(for: req)
            try validateHTTP(response: response, data: data)

            return try Self.parseOpenAICompatibleCompletion(data: data, allowReasoningFallback: allowReasoningFallback)
        }

        do {
            return try await send(strategy: initialStrategy)
        } catch LLMError.httpError(let code, _) where disableThinking && code == 400 && initialStrategy != .omit {
            if isOpenRouter && initialStrategy == .disable {
                recordThinkingFallback(.minimal, for: cacheKey)
                do {
                    return try await send(strategy: .minimal)
                } catch LLMError.httpError(let code2, _) where code2 == 400 {
                    recordThinkingFallback(.omit, for: cacheKey)
                    return try await send(strategy: .omit)
                }
            } else {
                recordThinkingFallback(.omit, for: cacheKey)
                return try await send(strategy: .omit)
            }
        }
    }

    public static func buildOpenAICompatiblePayload(
        baseURL: String,
        model: String,
        isLocal: Bool,
        systemBlocks: [SystemPromptBlock],
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int,
        cacheOptions: PromptCacheOptions = .none,
        disableThinking: Bool = false,
        thinkingStrategy: ThinkingParamStrategy = .disable,
        visionSnapshot: VisionWindowSnapshot? = nil,
        stream: Bool = false
    ) -> [String: Any] {
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let isOpenRouter = !isLocal && isOpenRouterEndpoint(baseURL)
        let isOpenAI = !isLocal && isOpenAIEndpoint(baseURL)
        let nonEmptySystem = systemBlocks.filter { !$0.text.isEmpty }
        let useExplicitCacheControl = isOpenRouter
            && openRouterSupportsExplicitCacheControl(model: cleanModel)
            && (nonEmptySystem.contains(where: \.cacheable) || cacheOptions.cacheConversationTail)
        let useTailBreakpoint = useExplicitCacheControl
            && cacheOptions.cacheConversationTail
            && openRouterSupportsTailCacheBreakpoint(model: cleanModel)

        var messages: [[String: Any]] = []

        if !nonEmptySystem.isEmpty {
            if useExplicitCacheControl {
                let parts: [[String: Any]] = nonEmptySystem.map { block in
                    var part: [String: Any] = [
                        "type": "text",
                        "text": block.text
                    ]
                    if block.cacheable {
                        part["cache_control"] = ["type": "ephemeral"]
                    }
                    return part
                }
                messages.append(["role": "system", "content": parts])
            } else {
                let joined = SystemPromptBlock.flatten(nonEmptySystem)
                messages.append(["role": "system", "content": joined])
            }
        }

        for (idx, t) in turns.enumerated() {
            let isLast = idx == turns.count - 1
            if isLast, t.role == "user", let visionSnapshot {
                messages.append(
                    buildVisionUserMessagePayload(
                        text: t.content,
                        snapshot: visionSnapshot,
                        provider: .openAICompatible,
                        isLocal: isLocal
                    )
                )
            } else if useTailBreakpoint && isLast && !t.content.isEmpty {
                let part: [String: Any] = [
                    "type": "text",
                    "text": t.content,
                    "cache_control": ["type": "ephemeral"]
                ]
                messages.append(["role": t.role, "content": [part]])
            } else {
                messages.append(["role": t.role, "content": t.content])
            }
        }

        var payload: [String: Any] = [
            "model": cleanModel,
            "temperature": temperature,
            "max_tokens": maxTokens,
            "messages": messages
        ]

        if stream {
            payload["stream"] = true
            if isOpenAI || isOpenRouter {
                payload["stream_options"] = ["include_usage": true]
            }
        }

        if let rawKey = cacheOptions.cacheKey?.trimmingCharacters(in: .whitespacesAndNewlines), !rawKey.isEmpty {
            let safeKey = String(rawKey.prefix(64))
            if isOpenAI {
                payload["prompt_cache_key"] = safeKey
            } else if isOpenRouter {
                payload["session_id"] = safeKey
                if cleanModel.lowercased().hasPrefix("openai/") {
                    payload["prompt_cache_key"] = safeKey
                }
            }
        }

        if disableThinking && thinkingStrategy != .omit {
            let lowerModel = cleanModel.lowercased()
            if isOpenRouter {
                switch thinkingStrategy {
                case .disable:
                    payload["reasoning"] = ["enabled": false]
                case .minimal:
                    payload["reasoning"] = ["effort": "minimal"]
                case .omit:
                    break
                }
            } else if isLocal && baseURL.contains(":11434") {
                payload["think"] = false
            } else if isOpenAI &&
                        (lowerModel.hasPrefix("o1") || lowerModel.hasPrefix("o3") || lowerModel.hasPrefix("o4") || lowerModel.hasPrefix("gpt-5")) {
                payload["reasoning_effort"] = "minimal"
            }
        }

        return payload
    }

    public static func parseOpenAICompatibleResponse(data: Data, allowReasoningFallback: Bool = false) throws -> String {
        try parseOpenAICompatibleCompletion(data: data, allowReasoningFallback: allowReasoningFallback).text
    }

    public static func parseOpenAICompatibleCompletion(data: Data, allowReasoningFallback: Bool = false) throws -> LLMChatResponse {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.emptyResponse
        }

        // OpenRouter and some gateways return error payloads even with HTTP 200
        if let errObj = json["error"] as? [String: Any] {
            let msg = (errObj["message"] as? String) ?? "\(errObj)"
            let code = (errObj["code"] as? Int) ?? 200
            throw LLMError.httpError(code, msg)
        }

        let usage = parseOpenAIUsage(from: json["usage"] as? [String: Any])

        guard let choices = json["choices"] as? [[String: Any]], let first = choices.first else {
            throw LLMError.emptyResponse
        }
        let finishReason = (first["finish_reason"] as? String) ?? ""
        let message = first["message"] as? [String: Any]

        var rawContent = ""
        if let str = message?["content"] as? String {
            rawContent = str
        } else if let parts = message?["content"] as? [[String: Any]] {
            rawContent = parts.compactMap { part -> String? in
                let type = part["type"] as? String
                if type == nil || type == "text" || type == "output_text" {
                    return part["text"] as? String
                }
                return nil
            }.joined()
        }

        let cleaned = stripThinkBlocks(rawContent).trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty {
            return LLMChatResponse(text: cleaned, usage: usage)
        }

        let reasoningText = (message?["reasoning"] as? String)
            ?? (message?["reasoning_content"] as? String)
            ?? ""
        if !reasoningText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if allowReasoningFallback {
                return LLMChatResponse(text: "OK (reasoning)", usage: usage)
            }
            if finishReason == "length" {
                throw LLMError.reasoningTruncated
            }
        }

        throw LLMError.emptyResponse
    }

    private static func parseOpenAIUsage(from dict: [String: Any]?) -> LLMUsageStats? {
        guard let dict else { return nil }
        let promptTokens = (dict["prompt_tokens"] as? Int) ?? (dict["input_tokens"] as? Int) ?? 0
        let completionTokens = (dict["completion_tokens"] as? Int) ?? (dict["output_tokens"] as? Int) ?? 0
        let details = (dict["prompt_tokens_details"] as? [String: Any])
            ?? (dict["input_tokens_details"] as? [String: Any])
        let cached = (details?["cached_tokens"] as? Int)
            ?? (dict["prompt_cache_hit_tokens"] as? Int)
            ?? 0
        let cacheWrite = (details?["cache_write_tokens"] as? Int) ?? 0
        let stats = LLMUsageStats(
            inputTokens: promptTokens,
            outputTokens: completionTokens,
            cachedInputTokens: cached,
            cacheWriteTokens: cacheWrite
        )
        return stats.hasData ? stats : nil
    }

    private static func stripThinkBlocks(_ text: String) -> String {
        guard text.contains("<think>") else { return text }
        let pattern = #"(?s)<think>.*?(?:</think>|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
    }

    private func callAnthropic(
        baseURL: String,
        model: String,
        apiKey: String,
        systemBlocks: [SystemPromptBlock],
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int,
        cacheOptions: PromptCacheOptions = .none,
        visionSnapshot: VisionWindowSnapshot? = nil
    ) async throws -> LLMChatResponse {
        let trimmedBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let endpoint = trimmedBase.hasSuffix("/messages") ? trimmedBase : "\(trimmedBase)/messages"
        guard let url = URL(string: endpoint) else {
            throw LLMError.invalidURL(endpoint)
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let payload = Self.buildAnthropicPayload(
            model: model,
            systemBlocks: systemBlocks,
            turns: turns,
            temperature: temperature,
            maxTokens: maxTokens,
            cacheOptions: cacheOptions,
            visionSnapshot: visionSnapshot
        )
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: req)
        try validateHTTP(response: response, data: data)

        return try Self.parseAnthropicCompletion(data: data)
    }

    public static func buildAnthropicPayload(
        model: String,
        systemBlocks: [SystemPromptBlock],
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int,
        cacheOptions: PromptCacheOptions = .none,
        visionSnapshot: VisionWindowSnapshot? = nil,
        stream: Bool = false
    ) -> [String: Any] {
        let nonEmptySystem = systemBlocks.filter { !$0.text.isEmpty }
        let hasCacheableSystem = nonEmptySystem.contains(where: \.cacheable)

        var messages: [[String: Any]] = []
        for (idx, t) in turns.enumerated() {
            let role = t.role == "assistant" ? "assistant" : "user"
            let isLast = idx == turns.count - 1
            if isLast, role == "user", let visionSnapshot {
                messages.append(
                    buildVisionUserMessagePayload(
                        text: t.content,
                        snapshot: visionSnapshot,
                        provider: .anthropic,
                        isLocal: false
                    )
                )
            } else if cacheOptions.cacheConversationTail && isLast && !t.content.isEmpty {
                let block: [String: Any] = [
                    "type": "text",
                    "text": t.content,
                    "cache_control": ["type": "ephemeral"]
                ]
                messages.append(["role": role, "content": [block]])
            } else {
                messages.append(["role": role, "content": t.content])
            }
        }

        var payload: [String: Any] = [
            "model": model.trimmingCharacters(in: .whitespacesAndNewlines),
            "max_tokens": maxTokens,
            "temperature": temperature,
            "messages": messages
        ]

        if stream {
            payload["stream"] = true
        }

        if !nonEmptySystem.isEmpty {
            if hasCacheableSystem {
                let blocks: [[String: Any]] = nonEmptySystem.map { block in
                    var item: [String: Any] = [
                        "type": "text",
                        "text": block.text
                    ]
                    if block.cacheable {
                        item["cache_control"] = ["type": "ephemeral"]
                    }
                    return item
                }
                payload["system"] = blocks
            } else {
                payload["system"] = SystemPromptBlock.flatten(nonEmptySystem)
            }
        }

        return payload
    }

    public static func parseAnthropicCompletion(data: Data) throws -> LLMChatResponse {
        struct AnthropicResponse: Decodable {
            struct Block: Decodable { let text: String? }
            struct Usage: Decodable {
                let input_tokens: Int?
                let output_tokens: Int?
                let cache_creation_input_tokens: Int?
                let cache_read_input_tokens: Int?
            }
            let content: [Block]
            let usage: Usage?
        }
        let decoded = try JSONDecoder().decode(AnthropicResponse.self, from: data)
        let text = decoded.content.compactMap(\.text).joined(separator: "\n")
        guard !text.isEmpty else { throw LLMError.emptyResponse }

        var stats: LLMUsageStats? = nil
        if let u = decoded.usage {
            let uncached = u.input_tokens ?? 0
            let cacheWrite = u.cache_creation_input_tokens ?? 0
            let cacheRead = u.cache_read_input_tokens ?? 0
            let totalInput = uncached + cacheWrite + cacheRead
            let candidate = LLMUsageStats(
                inputTokens: totalInput,
                outputTokens: u.output_tokens ?? 0,
                cachedInputTokens: cacheRead,
                cacheWriteTokens: cacheWrite
            )
            if candidate.hasData { stats = candidate }
        }
        return LLMChatResponse(text: text, usage: stats)
    }

    private func callGemini(
        baseURL: String,
        model: String,
        apiKey: String,
        systemBlocks: [SystemPromptBlock],
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int,
        disableThinking: Bool = false,
        visionSnapshot: VisionWindowSnapshot? = nil
    ) async throws -> LLMChatResponse {
        let trimmedBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = "\(trimmedBase)/models/\(cleanModel):generateContent"
        guard let url = URL(string: endpoint) else {
            throw LLMError.invalidURL(endpoint)
        }

        let cacheKey = "gemini|\(cleanModel.lowercased())"
        let useThinkingZero = disableThinking && thinkingPreference(for: cacheKey) != .omit

        func send(disableThinkingFlag: Bool) async throws -> LLMChatResponse {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

            let payload = Self.buildGeminiPayload(
                systemBlocks: systemBlocks,
                turns: turns,
                temperature: temperature,
                maxTokens: maxTokens,
                disableThinking: disableThinkingFlag,
                visionSnapshot: visionSnapshot
            )
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)

            let (data, response) = try await session.data(for: req)
            try validateHTTP(response: response, data: data)

            return try Self.parseGeminiCompletion(data: data)
        }

        do {
            return try await send(disableThinkingFlag: useThinkingZero)
        } catch LLMError.httpError(let code, _) where useThinkingZero && code == 400 {
            recordThinkingFallback(.omit, for: cacheKey)
            return try await send(disableThinkingFlag: false)
        }
    }

    public static func buildGeminiPayload(
        systemBlocks: [SystemPromptBlock],
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int,
        disableThinking: Bool = false,
        visionSnapshot: VisionWindowSnapshot? = nil
    ) -> [String: Any] {
        let contents: [[String: Any]] = turns.enumerated().map { idx, t in
            let isLast = idx == turns.count - 1
            if isLast, t.role != "assistant", let visionSnapshot {
                return buildVisionUserMessagePayload(
                    text: t.content,
                    snapshot: visionSnapshot,
                    provider: .gemini,
                    isLocal: false
                )
            }
            return [
                "role": t.role == "assistant" ? "model" : "user",
                "parts": [["text": t.content]]
            ]
        }

        var genConfig: [String: Any] = [
            "temperature": temperature,
            "maxOutputTokens": maxTokens
        ]
        if disableThinking {
            genConfig["thinkingConfig"] = ["thinkingBudget": 0]
        }

        var payload: [String: Any] = [
            "contents": contents,
            "generationConfig": genConfig
        ]

        let nonEmptySystem = systemBlocks.filter { !$0.text.isEmpty }
        if !nonEmptySystem.isEmpty {
            payload["system_instruction"] = [
                "parts": nonEmptySystem.map { ["text": $0.text] }
            ]
        }

        return payload
    }

    public static func parseGeminiCompletion(data: Data) throws -> LLMChatResponse {
        struct GeminiResponse: Decodable {
            struct Candidate: Decodable {
                struct Content: Decodable {
                    struct Part: Decodable {
                        let text: String?
                        let thought: Bool?
                    }
                    let parts: [Part]?
                }
                let content: Content?
            }
            struct UsageMetadata: Decodable {
                let promptTokenCount: Int?
                let candidatesTokenCount: Int?
                let cachedContentTokenCount: Int?
            }
            let candidates: [Candidate]?
            let usageMetadata: UsageMetadata?
        }
        let decoded = try JSONDecoder().decode(GeminiResponse.self, from: data)
        let parts = decoded.candidates?.first?.content?.parts ?? []
        let nonThought = parts.filter { $0.thought != true }.compactMap(\.text).joined()
        let text = nonThought.isEmpty ? parts.compactMap(\.text).joined() : nonThought
        guard !text.isEmpty else { throw LLMError.emptyResponse }

        var stats: LLMUsageStats? = nil
        if let u = decoded.usageMetadata {
            let candidate = LLMUsageStats(
                inputTokens: u.promptTokenCount ?? 0,
                outputTokens: u.candidatesTokenCount ?? 0,
                cachedInputTokens: u.cachedContentTokenCount ?? 0,
                cacheWriteTokens: 0
            )
            if candidate.hasData { stats = candidate }
        }
        return LLMChatResponse(text: text, usage: stats)
    }

    private func validateHTTP(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw LLMError.httpError(http.statusCode, body)
        }
    }

    public static func formatTimestamp(_ sec: Double) -> String {
        let total = max(0, Int(sec))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}
