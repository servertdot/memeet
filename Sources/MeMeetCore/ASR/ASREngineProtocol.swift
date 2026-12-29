import Foundation

public enum ASRBackendKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case tinyASR = "tinyasr"
    case whisperHTTP = "whisper_http"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .tinyASR:
            return L10n.tr(
                "TinyASR (On-Device)",
                ru: "TinyASR (Локально на устройстве)"
            )
        case .whisperHTTP:
            return L10n.tr(
                "Whisper HTTP API (MLX / whisper.cpp / OpenAI)",
                ru: "Whisper HTTP API (MLX / whisper.cpp / OpenAI)"
            )
        }
    }

    public var subtitle: String {
        switch self {
        case .tinyASR:
            return L10n.tr(
                "Ultra-fast local INT4 streaming recognition (~35 MB, offline, live partials & neural EOU)",
                ru: "Сверхбыстрое локальное потоковое INT4-распознавание (~35 МБ, офлайн, живой поток и нейронный EOU)"
            )
        case .whisperHTTP:
            return L10n.tr(
                "OpenAI-compatible /v1/audio/transcriptions endpoint (local MLX-Audio, whisper.cpp, Groq, OpenAI)",
                ru: "Совместимый с OpenAI сервер /v1/audio/transcriptions (локальный MLX-Audio, whisper.cpp, Groq, OpenAI)"
            )
        }
    }
}

public struct WhisperHTTPASRConfig: Codable, Equatable, Sendable {
    public var baseURL: String
    public var model: String
    public var apiKey: String

    public init(
        baseURL: String = "http://127.0.0.1:8000/v1/audio/transcriptions",
        model: String = "mlx-community/whisper-large-v3-turbo",
        apiKey: String = ""
    ) {
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
    }
}

public protocol ASRSessionProtocol: AnyObject, Sendable {
    func setContextPhrases(_ phrases: [String], score: Float)
    func push(samples: [Float]) -> TranscriptUpdate
    func finish() -> TranscriptUpdate
}

public extension ASRSessionProtocol {
    func setContextPhrases(_ phrases: [String]) {
        setContextPhrases(phrases, score: 1.45)
    }
}

public protocol ASREngineProtocol: AnyObject, Sendable {
    var backendKind: ASRBackendKind { get }
    var displayName: String { get }
    var languages: [String] { get }
    func makeASRSession(language: String, beam: UInt32, lowCPU: Bool) throws -> any ASRSessionProtocol
    func detectLanguage(samples: [Float]) -> String?
    func transcribeBatch(samples: [Float], language: String, contextPhrases: [String]) async throws -> String
}

public extension ASREngineProtocol {
    func makeASRSession(language: String, beam: UInt32 = 4, lowCPU: Bool = false) throws -> any ASRSessionProtocol {
        try makeASRSession(language: language, beam: beam, lowCPU: lowCPU)
    }
}
