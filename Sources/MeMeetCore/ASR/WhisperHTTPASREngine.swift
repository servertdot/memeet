import Foundation

public enum WhisperHTTPASRError: LocalizedError, Equatable, Sendable {
    case invalidURL(String)
    case httpError(Int, String)
    case invalidResponse(String)
    case emptyAudio
    case timeout

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return L10n.tr(
                "Invalid Whisper HTTP endpoint URL: \(raw)",
                ru: "Некорректный URL эндпоинта Whisper HTTP: \(raw)"
            )
        case .httpError(let code, let detail):
            return L10n.tr(
                "Whisper HTTP server returned HTTP \(code): \(detail)",
                ru: "Сервер Whisper HTTP вернул ошибку HTTP \(code): \(detail)"
            )
        case .invalidResponse(let detail):
            return L10n.tr(
                "Invalid Whisper HTTP response: \(detail)",
                ru: "Некорректный ответ Whisper HTTP: \(detail)"
            )
        case .emptyAudio:
            return L10n.tr("No audio samples provided for transcription.", ru: "Нет аудиоданных для расшифровки.")
        case .timeout:
            return L10n.tr("Whisper HTTP transcription timed out.", ru: "Превышено время ожидания ответа Whisper HTTP.")
        }
    }
}

public final class WhisperHTTPASREngine: ASREngineProtocol, @unchecked Sendable {
    public let config: WhisperHTTPASRConfig
    private let session: URLSession

    public var backendKind: ASRBackendKind { .whisperHTTP }

    public var displayName: String {
        let modelName = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if modelName.isEmpty {
            return "Whisper HTTP"
        }
        return "Whisper HTTP (\(modelName))"
    }

    public var languages: [String] {
        ["en", "ru", "uk", "de", "fr", "es", "it", "pt", "pl", "tr", "ja", "ko", "zh", "ar", "hi", "nl", "sv", "cs"]
    }

    public init(config: WhisperHTTPASRConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    public func makeASRSession(
        language: String,
        beam: UInt32 = 4,
        lowCPU: Bool = false
    ) throws -> any ASRSessionProtocol {
        _ = try validatedEndpointURL()
        return WhisperHTTPSession(engine: self, language: language)
    }

    public func detectLanguage(samples: [Float]) -> String? {
        // Whisper HTTP endpoints handle "auto" language detection server-side.
        nil
    }

    public func transcribeBatch(
        samples: [Float],
        language: String,
        contextPhrases: [String]
    ) async throws -> String {
        guard !samples.isEmpty else { return "" }
        let url = try validatedEndpointURL()
        let wavData = Self.encodeWAV16kMono(samples: samples)
        let boundary = "MeMeetWhisperBoundary-\(UUID().uuidString)"

        let cleanedLang = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let languageField: String? = (cleanedLang.isEmpty || cleanedLang.lowercased() == "auto") ? nil : cleanedLang

        let promptField = Self.formatPrompt(from: contextPhrases)
        let modelField = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = Self.buildMultipartBody(
            wavData: wavData,
            model: modelField,
            language: languageField,
            prompt: promptField,
            boundary: boundary
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw WhisperHTTPASRError.invalidResponse("Missing HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            let detail = Self.extractErrorDetail(from: data)
            throw WhisperHTTPASRError.httpError(http.statusCode, detail)
        }
        return try Self.parseTranscriptionResponse(data: data)
    }

    /// Validates endpoint reachability via GET `/models` (derived from `baseURL`),
    /// falling back to a tiny 0.4s silent WAV POST if `/models` is not implemented.
    public func testConnection() async throws -> String {
        let endpointURL = try validatedEndpointURL()
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        if let modelsURL = Self.modelsEndpointURL(from: endpointURL) {
            var modelsRequest = URLRequest(url: modelsURL)
            modelsRequest.httpMethod = "GET"
            modelsRequest.timeoutInterval = 8
            modelsRequest.setValue("application/json", forHTTPHeaderField: "Accept")
            if !key.isEmpty {
                modelsRequest.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }

            if let (data, response) = try? await session.data(for: modelsRequest),
               let http = response as? HTTPURLResponse {
                if (200...299).contains(http.statusCode) {
                    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let list = json["data"] as? [[String: Any]] {
                        return L10n.tr(
                            "Connected (\(list.count) models available)",
                            ru: "Подключено (доступно моделей: \(list.count))"
                        )
                    }
                    return L10n.tr(
                        "Connected to Whisper HTTP server",
                        ru: "Подключено к серверу Whisper HTTP"
                    )
                }
                if http.statusCode == 401 || http.statusCode == 403 {
                    throw WhisperHTTPASRError.httpError(http.statusCode, Self.extractErrorDetail(from: data))
                }
                // For 404/405/501 fall through to transcription endpoint probe
            }
        }

        // Fallback: probe the transcription endpoint directly with 0.4s of silence.
        let probeSamples = [Float](repeating: 0, count: 6_400)
        _ = try await transcribeBatch(samples: probeSamples, language: "auto", contextPhrases: [])
        return L10n.tr(
            "Connected — transcription endpoint responded OK",
            ru: "Подключено — эндпоинт расшифровки отвечает корректно"
        )
    }

    // MARK: - Static Helpers (Testable)

    /// Encodes 16 kHz mono Float32 PCM samples (`[-1.0, 1.0]`) into a standard 16-bit PCM WAV container.
    public static func encodeWAV16kMono(samples: [Float]) -> Data {
        let sampleRate: UInt32 = 16_000
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(clamping: samples.count * 2)
        let riffChunkSize = UInt32(clamping: 36 + Int(dataSize))

        var data = Data()
        data.reserveCapacity(44 + samples.count * 2)

        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLittleEndian(riffChunkSize, to: &data)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"

        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLittleEndian(UInt32(16), to: &data)         // PCM subchunk size
        appendLittleEndian(UInt16(1), to: &data)          // AudioFormat = 1 (PCM)
        appendLittleEndian(numChannels, to: &data)
        appendLittleEndian(sampleRate, to: &data)
        appendLittleEndian(byteRate, to: &data)
        appendLittleEndian(blockAlign, to: &data)
        appendLittleEndian(bitsPerSample, to: &data)

        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLittleEndian(dataSize, to: &data)

        for sample in samples {
            let clamped: Float
            if !sample.isFinite {
                clamped = 0
            } else if sample > 1.0 {
                clamped = 1.0
            } else if sample < -1.0 {
                clamped = -1.0
            } else {
                clamped = sample
            }
            let pcm: Int16
            if clamped >= 1.0 {
                pcm = Int16.max
            } else if clamped <= -1.0 {
                pcm = Int16.min
            } else {
                pcm = Int16((clamped * 32767.0).rounded())
            }
            appendLittleEndian(pcm, to: &data)
        }
        return data
    }

    /// Parses OpenAI Whisper JSON (`{"text":"..."}`), `verbose_json`, or plain-text responses.
    public static func parseTranscriptionResponse(data: Data) throws -> String {
        guard !data.isEmpty else {
            throw WhisperHTTPASRError.invalidResponse("Empty response body")
        }

        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errorObj = json["error"] as? [String: Any],
               let message = errorObj["message"] as? String {
                throw WhisperHTTPASRError.invalidResponse(message)
            }
            if let errorStr = json["error"] as? String, !errorStr.isEmpty {
                throw WhisperHTTPASRError.invalidResponse(errorStr)
            }
            if let text = json["text"] as? String {
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let segments = json["segments"] as? [[String: Any]] {
                let joined = segments
                    .compactMap { $0["text"] as? String }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                return joined.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            throw WhisperHTTPASRError.invalidResponse("JSON response missing 'text' field")
        }

        guard let rawText = String(data: data, encoding: .utf8) else {
            throw WhisperHTTPASRError.invalidResponse("Response is neither valid JSON nor UTF-8 text")
        }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            throw WhisperHTTPASRError.invalidResponse("Malformed JSON response")
        }
        return trimmed
    }

    /// Builds a `multipart/form-data` payload matching OpenAI's `/v1/audio/transcriptions` contract.
    public static func buildMultipartBody(
        wavData: Data,
        model: String,
        language: String?,
        prompt: String?,
        boundary: String
    ) -> Data {
        var body = Data()
        let crlf = "\r\n"

        func appendString(_ value: String) {
            body.append(Data(value.utf8))
        }

        func appendField(name: String, value: String) {
            appendString("--\(boundary)\(crlf)")
            appendString("Content-Disposition: form-data; name=\"\(name)\"\(crlf)\(crlf)")
            appendString("\(value)\(crlf)")
        }

        // File part
        appendString("--\(boundary)\(crlf)")
        appendString("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\(crlf)")
        appendString("Content-Type: audio/wav\(crlf)\(crlf)")
        body.append(wavData)
        appendString(crlf)

        if !model.isEmpty {
            appendField(name: "model", value: model)
        }
        if let language, !language.isEmpty, language.lowercased() != "auto" {
            appendField(name: "language", value: language)
        }
        if let prompt, !prompt.isEmpty {
            appendField(name: "prompt", value: prompt)
        }

        appendString("--\(boundary)--\(crlf)")
        return body
    }

    /// Derives a `/models` URL from a transcription endpoint URL (e.g. `/v1/audio/transcriptions` -> `/v1/models`).
    public static func modelsEndpointURL(from transcriptionURL: URL) -> URL? {
        guard var components = URLComponents(url: transcriptionURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let path = components.path
        if let range = path.range(of: "/audio/transcriptions", options: [.backwards, .caseInsensitive]) {
            components.path = path.replacingCharacters(in: range, with: "/models")
        } else if path.lowercased().hasSuffix("/v1") {
            components.path = path + "/models"
        } else {
            components.path = "/v1/models"
        }
        components.query = nil
        components.fragment = nil
        return components.url
    }

    // MARK: - Private Helpers

    private func validatedEndpointURL() throws -> URL {
        let trimmed = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host != nil else {
            throw WhisperHTTPASRError.invalidURL(config.baseURL)
        }
        return url
    }

    private static func formatPrompt(from contextPhrases: [String]) -> String? {
        let cleaned = contextPhrases
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }
        let joined = cleaned.joined(separator: ", ")
        if joined.count <= 800 {
            return joined
        }
        return String(joined.prefix(800))
    }

    private static func extractErrorDetail(from data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errorObj = json["error"] as? [String: Any],
               let message = errorObj["message"] as? String {
                return message
            }
            if let message = json["detail"] as? String {
                return message
            }
            if let message = json["message"] as? String {
                return message
            }
        }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "Unknown error" : String(raw.prefix(240))
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { bytes in
            data.append(contentsOf: bytes)
        }
    }
}

/// Batch-buffered session conforming to `ASRSessionProtocol` for `WhisperHTTPASREngine`.
/// Accumulates pushed 16 kHz mono samples and submits them to the HTTP endpoint on `finish()`.
public final class WhisperHTTPSession: ASRSessionProtocol, @unchecked Sendable {
    private let engine: WhisperHTTPASREngine
    public let language: String
    private let requestTimeoutSeconds: TimeInterval

    private let lock = NSLock()
    private var contextPhrases: [String] = []
    private var bufferedSamples: [Float] = []
    private var committedWords: [ASRWord] = []
    private var totalDurationSeconds: Double = 0
    public private(set) var lastError: Error?

    public init(
        engine: WhisperHTTPASREngine,
        language: String,
        requestTimeoutSeconds: TimeInterval = 30.0
    ) {
        self.engine = engine
        self.language = language
        self.requestTimeoutSeconds = requestTimeoutSeconds
    }

    public func setContextPhrases(_ phrases: [String], score: Float = 1.45) {
        let cleaned = phrases
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        lock.lock()
        contextPhrases = cleaned
        lock.unlock()
    }

    public func push(samples: [Float]) -> TranscriptUpdate {
        lock.lock()
        if !samples.isEmpty {
            bufferedSamples.append(contentsOf: samples)
        }
        let snapshot = currentUpdateLocked()
        lock.unlock()
        return snapshot
    }

    public func finish() -> TranscriptUpdate {
        lock.lock()
        let samplesToTranscribe = bufferedSamples
        let phrases = contextPhrases
        let baseOffset = totalDurationSeconds
        bufferedSamples.removeAll(keepingCapacity: false)
        if samplesToTranscribe.isEmpty {
            let snapshot = currentUpdateLocked()
            lock.unlock()
            return snapshot
        }
        lock.unlock()

        let chunkDuration = Double(samplesToTranscribe.count) / 16_000.0
        let resultBox = _WhisperSyncResultBox<Result<String, Error>>()
        let semaphore = DispatchSemaphore(value: 0)
        let targetEngine = engine
        let targetLanguage = language

        let task = Task.detached(priority: .userInitiated) {
            do {
                let text = try await targetEngine.transcribeBatch(
                    samples: samplesToTranscribe,
                    language: targetLanguage,
                    contextPhrases: phrases
                )
                resultBox.set(.success(text))
            } catch {
                resultBox.set(.failure(error))
            }
            semaphore.signal()
        }

        let waitResult = semaphore.wait(timeout: .now() + requestTimeoutSeconds)
        if waitResult == .timedOut {
            task.cancel()
            lock.lock()
            lastError = WhisperHTTPASRError.timeout
            let snapshot = currentUpdateLocked()
            lock.unlock()
            return snapshot
        }

        lock.lock()
        defer { lock.unlock() }
        totalDurationSeconds = baseOffset + chunkDuration

        switch resultBox.get() {
        case .success(let text):
            lastError = nil
            let words = Self.synthesizeWords(
                from: text,
                startTime: baseOffset,
                duration: chunkDuration
            )
            committedWords.append(contentsOf: words)
        case .failure(let error):
            lastError = error
        case .none:
            lastError = WhisperHTTPASRError.timeout
        }

        return currentUpdateLocked()
    }

    private func currentUpdateLocked() -> TranscriptUpdate {
        let committedText = ASRWord.joinWords(committedWords)
        return TranscriptUpdate(
            committedText: committedText,
            partialText: "",
            fullText: committedText,
            committedWords: committedWords,
            eouEvent: nil
        )
    }

    private static func synthesizeWords(
        from text: String,
        startTime: Double,
        duration: Double
    ) -> [ASRWord] {
        let tokens = text
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return [] }
        let safeDuration = max(duration, 0.05)
        let step = safeDuration / Double(tokens.count)
        return tokens.enumerated().map { idx, token in
            let s = startTime + Double(idx) * step
            let e = startTime + Double(idx + 1) * step
            return ASRWord(text: token, start: s, end: e)
        }
    }
}

private final class _WhisperSyncResultBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
