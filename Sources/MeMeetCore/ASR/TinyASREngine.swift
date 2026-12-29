import Foundation
import CTinyASR

public enum TinyASRError: LocalizedError {
    case modelNotFound(String)
    case loadFailed(String)
    case sessionFailed(String)
    case invalidState(String)

    public var errorDescription: String? {
        switch self {
        case .modelNotFound(let path): return "Model file not found: \(path)"
        case .loadFailed(let msg): return "Failed to load tinyasr model: \(msg)"
        case .sessionFailed(let msg): return "Failed to create tinyasr session: \(msg)"
        case .invalidState(let msg): return msg
        }
    }
}

public struct ASRWord: Codable, Equatable, Sendable {
    public let text: String
    public let start: Double
    public let end: Double
    public let join: Bool?

    public init(text: String, start: Double, end: Double, join: Bool? = nil) {
        self.text = text
        self.start = start
        self.end = end
        self.join = join
    }

    public static func joinWords(_ words: [ASRWord]) -> String {
        var result = ""
        for word in words {
            let t = word.text
            if t.isEmpty { continue }
            if t == "\n" || t == "\n\n" || word.join == true {
                result += t
            } else if result.isEmpty || result.hasSuffix("\n") || result.hasSuffix(" ") {
                result += t
            } else {
                result += " " + t
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct ASREvent: Decodable, Sendable {
    public let type: String
    public let words: [ASRWord]?
    public let open: [ASRWord]?
    public let tail: [ASRWord]?
    public let at: Double?
    public let p: Double?
}

public struct ASREOUEvent: Equatable, Sendable {
    public let at: Double
    public let probability: Double

    public init(at: Double, probability: Double) {
        self.at = at
        self.probability = probability
    }

    public var isEndOfUtterance: Bool {
        probability > 0.5
    }
}

public struct TranscriptUpdate: Sendable {
    public let committedText: String
    public let partialText: String
    public let fullText: String
    public let committedWords: [ASRWord]
    public let eouEvent: ASREOUEvent?

    public init(
        committedText: String,
        partialText: String,
        fullText: String,
        committedWords: [ASRWord],
        eouEvent: ASREOUEvent? = nil
    ) {
        self.committedText = committedText
        self.partialText = partialText
        self.fullText = fullText
        self.committedWords = committedWords
        self.eouEvent = eouEvent
    }
}

public final class TinyASREngine: ASREngineProtocol, @unchecked Sendable {
    public let modelPaths: ModelPaths
    public let languages: [String]
    public let chunkMs: UInt32
    public let gcdThreads: UInt32

    public var backendKind: ASRBackendKind { .tinyASR }

    public var displayName: String {
        let filename = URL(fileURLWithPath: modelPaths.asrPath).lastPathComponent
        return "TinyASR (\(filename))"
    }

    private var models: OpaquePointer?
    private var lidModel: OpaquePointer?
    private let lock = NSLock()

    public init(paths: ModelPaths, threads: UInt32 = 0) throws {
        self.modelPaths = paths
        let fm = FileManager.default
        guard fm.fileExists(atPath: paths.asrPath) else {
            throw TinyASRError.modelNotFound(paths.asrPath)
        }
        guard fm.fileExists(atPath: paths.vadPath) else {
            throw TinyASRError.modelNotFound(paths.vadPath)
        }

        var errBuf = [CChar](repeating: 0, count: 512)
        guard let loaded = tinyasr_load_file(paths.asrPath, paths.vadPath, &errBuf, errBuf.count) else {
            let msg = String(cString: errBuf)
            throw TinyASRError.loadFailed(msg.isEmpty ? "unknown error" : msg)
        }
        self.models = loaded

        if let paraPath = paths.paraPath, fm.fileExists(atPath: paraPath) {
            var paraErr = [CChar](repeating: 0, count: 256)
            _ = tinyasr_set_para_file(loaded, paraPath, &paraErr, paraErr.count)
        }

        self.gcdThreads = memeet_tinyasr_enable_gcd(loaded, threads)
        self.chunkMs = tinyasr_chunk_ms(loaded)

        let count = tinyasr_lang_count(loaded)
        var langs: [String] = []
        langs.reserveCapacity(Int(count))
        for i in 0..<count {
            if let cstr = tinyasr_lang(loaded, i) {
                langs.append(String(cString: cstr))
            }
        }
        self.languages = langs

        if let lidPath = paths.lidPath,
           let lidData = try? Data(contentsOf: URL(fileURLWithPath: lidPath)) {
            self.lidModel = lidData.withUnsafeBytes { rawBuf -> OpaquePointer? in
                guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
                return tinylid_load(ptr, lidData.count)
            }
            if let lid = self.lidModel,
               let vadData = try? Data(contentsOf: URL(fileURLWithPath: paths.vadPath)) {
                _ = vadData.withUnsafeBytes { rawBuf -> Int32 in
                    guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                    return tinylid_set_vad(lid, ptr, vadData.count)
                }
                tinylid_set_threads(lid, max(1, min(self.gcdThreads, 4)))
            }
        }
    }

    deinit {
        if let lid = lidModel {
            tinylid_free(lid)
        }
        if let m = models {
            tinyasr_free(m)
        }
    }

    public static var libraryVersion: UInt32 {
        tinyasr_version()
    }

    /// Detects the spoken language among this model's supported languages (or a subset).
    public func detectLanguage(samples: [Float], candidates: [String]? = nil) -> (language: String, probability: Float)? {
        guard let lid = lidModel, !samples.isEmpty else { return nil }
        let candStr = (candidates ?? languages).joined(separator: ",")
        var outLang = [CChar](repeating: 0, count: 32)
        var prob: Float = 0
        let status = samples.withUnsafeBufferPointer { buf -> Int32 in
            guard let ptr = buf.baseAddress else { return -1 }
            return tinylid_detect(lid, ptr, buf.count, candStr, &outLang, outLang.count, &prob)
        }
        guard status == 1 else { return nil }
        let detected = String(cString: outLang)
        return detected.isEmpty ? nil : (detected, prob)
    }

    /// Detects the spoken language among this model's supported languages (`ASREngineProtocol`).
    public func detectLanguage(samples: [Float]) -> String? {
        let result: (language: String, probability: Float)? = detectLanguage(samples: samples, candidates: nil)
        return result?.language
    }

    /// Creates a new live streaming session (`ASREngineProtocol`).
    public func makeASRSession(
        language: String,
        beam: UInt32 = 4,
        lowCPU: Bool = false
    ) throws -> any ASRSessionProtocol {
        try makeSession(language: language, beam: beam, lowCPU: lowCPU)
    }

    /// Transcribes a complete mono 16 kHz Float32 buffer asynchronously (`ASREngineProtocol`).
    public func transcribeBatch(
        samples: [Float],
        language: String,
        contextPhrases: [String]
    ) async throws -> String {
        guard !samples.isEmpty else { return "" }
        let resolvedLanguage: String
        let cleaned = language.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned.lowercased() == "auto" {
            let detected: String? = detectLanguage(samples: samples)
            resolvedLanguage = detected ?? languages.first ?? "en"
        } else if languages.isEmpty || languages.contains(cleaned) {
            resolvedLanguage = cleaned
        } else {
            resolvedLanguage = languages.first ?? cleaned
        }

        let cleanedPhrases = contextPhrases
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let contextCaption: String? = cleanedPhrases.isEmpty ? nil : cleanedPhrases.joined(separator: ", ")

        let words = try transcribeBuffer(
            samples: samples,
            language: resolvedLanguage,
            beam: 4,
            contextTitle: nil,
            contextDescription: nil,
            contextCaption: contextCaption,
            contextScore: 1.4
        )
        return ASRWord.joinWords(words)
    }

    /// Creates a new live streaming session.
    public func makeSession(
        language: String,
        beam: UInt32 = 4,
        lowCPU: Bool = false
    ) throws -> TinyASRSession {
        lock.lock()
        defer { lock.unlock() }
        guard let m = models else {
            throw TinyASRError.invalidState("Model has been unloaded")
        }
        var errBuf = [CChar](repeating: 0, count: 512)
        guard let raw = tinyasr_session_new(m, language, nil, beam, lowCPU ? 1 : 0, &errBuf, errBuf.count) else {
            let msg = String(cString: errBuf)
            throw TinyASRError.sessionFailed(msg.isEmpty ? "unknown session error" : msg)
        }
        return TinyASRSession(engine: self, raw: raw, language: language)
    }

    /// Transcribes a complete mono 16 kHz Float32 buffer using full-context file mode.
    public func transcribeBuffer(
        samples: [Float],
        language: String,
        beam: UInt32 = 4,
        contextTitle: String? = nil,
        contextDescription: String? = nil,
        contextCaption: String? = nil,
        contextScore: Float = 1.4
    ) throws -> [ASRWord] {
        guard let m = models else {
            throw TinyASRError.invalidState("Model has been unloaded")
        }
        var errBuf = [CChar](repeating: 0, count: 512)
        guard let file = tinyasr_file_new(m, language, beam, &errBuf, errBuf.count) else {
            throw TinyASRError.sessionFailed(String(cString: errBuf))
        }
        defer { tinyasr_file_free(file) }

        if contextTitle != nil || contextDescription != nil || contextCaption != nil {
            tinyasr_file_set_context(file, contextTitle, contextDescription, contextCaption, contextScore)
        }

        let decoder = JSONDecoder()
        var words: [ASRWord] = []

        func drain() {
            while let cjson = tinyasr_file_next(file) {
                let data = Data(String(cString: cjson).utf8)
                if let piece = try? decoder.decode([ASRWord].self, from: data) {
                    words.append(contentsOf: piece)
                }
            }
        }

        let chunkSize = 16_000 * 5
        var offset = 0
        while offset < samples.count {
            let end = min(offset + chunkSize, samples.count)
            samples[offset..<end].withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    tinyasr_file_push(file, base, buf.count)
                }
            }
            drain()
            offset = end
        }
        tinyasr_file_finish(file)
        drain()
        return words
    }
}

public final class TinyASRSession: ASRSessionProtocol, @unchecked Sendable {
    // Keep engine alive while session exists (C API requires models to outlive sessions).
    private let engine: TinyASREngine
    private var raw: OpaquePointer?
    public let language: String

    private let decoder = JSONDecoder()
    private var committedWords: [ASRWord] = []
    private var partialWords: [ASRWord] = []
    private var lastPushEOU: ASREOUEvent? = nil

    fileprivate init(engine: TinyASREngine, raw: OpaquePointer, language: String) {
        self.engine = engine
        self.raw = raw
        self.language = language
    }

    deinit {
        if let raw {
            tinyasr_session_free(raw)
        }
    }

    /// Applies explicit hotword phrases (from user dictionary + smart context).
    public func setContextPhrases(_ phrases: [String], score: Float = 1.45) {
        guard let raw else { return }
        let cleaned = phrases
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if cleaned.isEmpty {
            tinyasr_session_set_context_phrases(raw, nil, score)
        } else {
            let joined = cleaned.joined(separator: "\n")
            tinyasr_session_set_context_phrases(raw, joined, score)
        }
    }

    /// Applies raw context sources (title, description, caption) using tinyasr's built-in BPE rarity extractor.
    public func setRawContext(title: String?, description: String?, caption: String?, score: Float = 1.4) {
        guard let raw else { return }
        tinyasr_session_set_context(raw, title, description, caption, score)
    }

    public static func decodeEvents(from json: String) -> [ASREvent] {
        guard let data = json.data(using: .utf8),
              let events = try? JSONDecoder().decode([ASREvent].self, from: data) else {
            return []
        }
        return events
    }

    public static func extractLatestEOU(from events: [ASREvent]) -> ASREOUEvent? {
        guard let event = events.last(where: { $0.type == "eou" }) else {
            return nil
        }
        return ASREOUEvent(at: event.at ?? 0, probability: event.p ?? 0)
    }

    public func push(samples: [Float]) -> TranscriptUpdate {
        lastPushEOU = nil
        guard let raw, !samples.isEmpty else {
            return currentUpdate()
        }
        let jsonStr: String? = samples.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress,
                  let cstr = tinyasr_session_push(raw, ptr, buf.count) else {
                return nil
            }
            return String(cString: cstr)
        }
        if let jsonStr {
            applyEventsJSON(jsonStr)
        }
        return currentUpdate()
    }

    public func finish() -> TranscriptUpdate {
        lastPushEOU = nil
        guard let raw else {
            return currentUpdate()
        }
        if let cstr = tinyasr_session_finish(raw) {
            applyEventsJSON(String(cString: cstr))
        }
        partialWords = []
        return currentUpdate()
    }

    private func applyEventsJSON(_ json: String) {
        guard let data = json.data(using: .utf8),
              let events = try? decoder.decode([ASREvent].self, from: data) else {
            return
        }
        for event in events {
            switch event.type {
            case "commit":
                if let words = event.words {
                    committedWords.append(contentsOf: words)
                }
            case "replace":
                if let words = event.words {
                    committedWords = words
                }
            case "partial":
                var combined: [ASRWord] = []
                if let open = event.open { combined.append(contentsOf: open) }
                if let tail = event.tail { combined.append(contentsOf: tail) }
                partialWords = combined
            case "eou":
                lastPushEOU = ASREOUEvent(at: event.at ?? 0, probability: event.p ?? 0)
            default:
                break
            }
        }
    }

    private func currentUpdate() -> TranscriptUpdate {
        let committedText = ASRWord.joinWords(committedWords)
        let partialText = ASRWord.joinWords(partialWords)
        let fullText: String
        if committedText.isEmpty {
            fullText = partialText
        } else if partialText.isEmpty {
            fullText = committedText
        } else {
            fullText = committedText + " " + partialText
        }
        return TranscriptUpdate(
            committedText: committedText,
            partialText: partialText,
            fullText: fullText,
            committedWords: committedWords,
            eouEvent: lastPushEOU
        )
    }
}
