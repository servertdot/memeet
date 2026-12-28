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

public final class LLMService: @unchecked Sendable {
    private let session: URLSession

    public init(timeoutSeconds: TimeInterval = 45) {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = timeoutSeconds
        cfg.timeoutIntervalForResource = timeoutSeconds + 15
        self.session = URLSession(configuration: cfg)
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
            maxTokens: 2048
        )
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? text : trimmed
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

        return try await complete(
            mode: config.meetingSummaryMode,
            config: config,
            apiKey: apiKey,
            systemPrompt: system,
            userPrompt: user,
            temperature: 0.25,
            maxTokens: 4096
        )
    }

    /// Multi-turn chat about a meeting's transcript, summary, and notes using the user's configured LLM.
    public func chatAboutMeeting(
        title: String,
        contextHint: String,
        summaryMarkdown: String,
        segments: [MeetingSegment],
        history: [MeetingChatMessage],
        config: LLMConfiguration,
        apiKey: String
    ) async throws -> String {
        let mode: LLMProcessingMode = config.meetingSummaryMode != .off
            ? config.meetingSummaryMode
            : config.dictationMode
        guard mode != .off else {
            throw LLMError.disabled
        }

        let transcript = segments.map { seg in
            "[\(Self.formatTimestamp(seg.startSec))] \(seg.speakerLabel): \(seg.displayText)"
        }.joined(separator: "\n")

        var system = """
        You are a helpful AI assistant inside MeMeet. Answer the user's questions strictly based on the contents of this specific meeting.
        Rules:
        1. Reply in the language of the user's question, concisely and clearly, with clean Markdown formatting.
        2. Ground every answer in facts and quotes from the transcript and notes. If something was not mentioned in the recording, say so honestly instead of guessing.
        3. When referencing a specific moment, briefly cite the speaker or timestamp.

        === MEETING DATA ===
        Title: \(title)
        """
        if !contextHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            system += "\nContext / notes: \(contextHint)"
        }
        if !summaryMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            system += "\n\nSummary:\n\(summaryMarkdown)"
        }
        if !transcript.isEmpty {
            system += "\n\nTranscript:\n\(transcript)"
        } else {
            system += "\n\nTranscript is currently empty."
        }

        let turns = history.suffix(20).map { (role: $0.role.rawValue, content: $0.text) }
        guard !turns.isEmpty else {
            throw LLMError.emptyResponse
        }

        return try await completeTurns(
            mode: mode,
            config: config,
            apiKey: apiKey,
            systemPrompt: system,
            turns: turns,
            temperature: 0.3,
            maxTokens: 2048
        )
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

    // MARK: - Provider Dispatch

    private func complete(
        mode: LLMProcessingMode,
        config: LLMConfiguration,
        apiKey: String,
        systemPrompt: String,
        userPrompt: String,
        temperature: Double,
        maxTokens: Int,
        allowReasoningFallback: Bool = false
    ) async throws -> String {
        try await completeTurns(
            mode: mode,
            config: config,
            apiKey: apiKey,
            systemPrompt: systemPrompt,
            turns: [(role: "user", content: userPrompt)],
            temperature: temperature,
            maxTokens: maxTokens,
            allowReasoningFallback: allowReasoningFallback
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
        allowReasoningFallback: Bool = false
    ) async throws -> String {
        switch mode {
        case .off:
            throw LLMError.disabled
        case .offlineLocal:
            return try await callOpenAICompatible(
                baseURL: config.localBaseURL,
                model: config.localModel,
                apiKey: nil,
                systemPrompt: systemPrompt,
                turns: turns,
                temperature: temperature,
                maxTokens: maxTokens,
                allowReasoningFallback: allowReasoningFallback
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
                    systemPrompt: systemPrompt,
                    turns: turns,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    allowReasoningFallback: allowReasoningFallback
                )
            case .anthropic:
                return try await callAnthropic(
                    baseURL: config.cloudBaseURL,
                    model: config.cloudModel,
                    apiKey: key,
                    systemPrompt: systemPrompt,
                    turns: turns,
                    temperature: temperature,
                    maxTokens: maxTokens
                )
            case .gemini:
                return try await callGemini(
                    baseURL: config.cloudBaseURL,
                    model: config.cloudModel,
                    apiKey: key,
                    systemPrompt: systemPrompt,
                    turns: turns,
                    temperature: temperature,
                    maxTokens: maxTokens
                )
            }
        }
    }

    private func callOpenAICompatible(
        baseURL: String,
        model: String,
        apiKey: String?,
        systemPrompt: String,
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int,
        allowReasoningFallback: Bool = false
    ) async throws -> String {
        let trimmedBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let endpoint = trimmedBase.hasSuffix("/chat/completions") ? trimmedBase : "\(trimmedBase)/chat/completions"
        guard let url = URL(string: endpoint) else {
            throw LLMError.invalidURL(endpoint)
        }
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        if trimmedBase.localizedCaseInsensitiveContains("openrouter.ai") {
            req.setValue("https://github.com/servertdot/memeet", forHTTPHeaderField: "HTTP-Referer")
            req.setValue("MeMeet", forHTTPHeaderField: "X-Title")
        }

        var messages: [[String: String]] = [["role": "system", "content": systemPrompt]]
        for t in turns {
            messages.append(["role": t.role, "content": t.content])
        }

        let payload: [String: Any] = [
            "model": cleanModel,
            "temperature": temperature,
            "max_tokens": maxTokens,
            "messages": messages
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: req)
        try validateHTTP(response: response, data: data)

        return try Self.parseOpenAICompatibleResponse(data: data, allowReasoningFallback: allowReasoningFallback)
    }

    public static func parseOpenAICompatibleResponse(data: Data, allowReasoningFallback: Bool = false) throws -> String {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.emptyResponse
        }

        // OpenRouter and some gateways return error payloads even with HTTP 200
        if let errObj = json["error"] as? [String: Any] {
            let msg = (errObj["message"] as? String) ?? "\(errObj)"
            let code = (errObj["code"] as? Int) ?? 200
            throw LLMError.httpError(code, msg)
        }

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
            return cleaned
        }

        let reasoningText = (message?["reasoning"] as? String)
            ?? (message?["reasoning_content"] as? String)
            ?? ""
        if !reasoningText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if allowReasoningFallback {
                return "OK (reasoning)"
            }
            if finishReason == "length" {
                throw LLMError.reasoningTruncated
            }
        }

        throw LLMError.emptyResponse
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
        systemPrompt: String,
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int
    ) async throws -> String {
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

        let messages = turns.map { ["role": $0.role == "assistant" ? "assistant" : "user", "content": $0.content] }
        let payload: [String: Any] = [
            "model": model.trimmingCharacters(in: .whitespacesAndNewlines),
            "max_tokens": maxTokens,
            "temperature": temperature,
            "system": systemPrompt,
            "messages": messages
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: req)
        try validateHTTP(response: response, data: data)

        struct AnthropicResponse: Decodable {
            struct Block: Decodable { let text: String? }
            let content: [Block]
        }
        let decoded = try JSONDecoder().decode(AnthropicResponse.self, from: data)
        let text = decoded.content.compactMap(\.text).joined(separator: "\n")
        guard !text.isEmpty else { throw LLMError.emptyResponse }
        return text
    }

    private func callGemini(
        baseURL: String,
        model: String,
        apiKey: String,
        systemPrompt: String,
        turns: [(role: String, content: String)],
        temperature: Double,
        maxTokens: Int
    ) async throws -> String {
        let trimmedBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = "\(trimmedBase)/models/\(cleanModel):generateContent"
        guard let url = URL(string: endpoint) else {
            throw LLMError.invalidURL(endpoint)
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        let contents: [[String: Any]] = turns.map { t in
            [
                "role": t.role == "assistant" ? "model" : "user",
                "parts": [["text": t.content]]
            ]
        }

        let payload: [String: Any] = [
            "system_instruction": ["parts": [["text": systemPrompt]]],
            "contents": contents,
            "generationConfig": [
                "temperature": temperature,
                "maxOutputTokens": maxTokens
            ]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: req)
        try validateHTTP(response: response, data: data)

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
            let candidates: [Candidate]?
        }
        let decoded = try JSONDecoder().decode(GeminiResponse.self, from: data)
        let parts = decoded.candidates?.first?.content?.parts ?? []
        let nonThought = parts.filter { $0.thought != true }.compactMap(\.text).joined()
        let text = nonThought.isEmpty ? parts.compactMap(\.text).joined() : nonThought
        guard !text.isEmpty else { throw LLMError.emptyResponse }
        return text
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
