import Foundation
import CoreML
import Accelerate

/// Shared text embedding interface used by local semantic routing and hybrid meeting retrieval.
public protocol TextEmbeddingProvider: Sendable {
    func embedQuery(_ text: String) -> [Float]?
    func embedPassage(_ text: String) -> [Float]?
}

public enum SemanticEmbedderError: LocalizedError {
    case modelNotFound(String)
    case tokenizerNotFound(String)
    case predictionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .modelNotFound(let path):
            return L10n.tr(
                "CoreML semantic model not found at: \(path)",
                ru: "CoreML семантическая модель не найдена: \(path)"
            )
        case .tokenizerNotFound(let path):
            return L10n.tr(
                "Semantic tokenizer not found at: \(path)",
                ru: "Токенизатор семантической модели не найден: \(path)"
            )
        case .predictionFailed(let msg):
            return L10n.tr(
                "Semantic embedding prediction failed: \(msg)",
                ru: "Ошибка вычисления семантического эмбеддинга: \(msg)"
            )
        }
    }
}

/// On-device multilingual text embedder running `intfloat/multilingual-e5-small` via CoreML
/// (Apple Neural Engine + CPU -> 384-dim L2-normalized Float32 embeddings) with a bounded LRU cache.
public final class SemanticEmbedder: TextEmbeddingProvider, @unchecked Sendable {
    public static let maxSequenceLength: Int = 128
    public static let embeddingDimension: Int = 384
    public static let defaultCacheCapacity: Int = 512

    private struct CacheEntry {
        var vector: [Float]
        var lastAccessTick: UInt64
    }

    private let model: MLModel
    private let tokenizer: SentencePieceTokenizer
    private let queue = DispatchQueue(label: "com.memeet.semantic.embedder", qos: .userInitiated)

    private let cacheCapacity: Int
    private let cacheLock = NSLock()
    private var cache: [String: CacheEntry] = [:]
    private var accessTick: UInt64 = 0

    public init(
        modelPath: String,
        tokenizerPath: String,
        cacheCapacity: Int = SemanticEmbedder.defaultCacheCapacity
    ) throws {
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw SemanticEmbedderError.modelNotFound(modelPath)
        }
        guard FileManager.default.fileExists(atPath: tokenizerPath) else {
            throw SemanticEmbedderError.tokenizerNotFound(tokenizerPath)
        }

        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine

        self.model = try MLModel(contentsOf: URL(fileURLWithPath: modelPath), configuration: config)
        self.tokenizer = try SentencePieceTokenizer(contentsOfFile: tokenizerPath)
        self.cacheCapacity = max(1, cacheCapacity)
    }

    /// Embeds a search/routing query with the E5 `"query: "` prefix.
    public func embedQuery(_ text: String) -> [Float]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let prefixed = Self.applyPrefix("query: ", to: trimmed)
        return embedPrefixed(prefixed)
    }

    /// Embeds a document/candidate passage with the E5 `"passage: "` prefix.
    public func embedPassage(_ text: String) -> [Float]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let prefixed = Self.applyPrefix("passage: ", to: trimmed)
        return embedPrefixed(prefixed)
    }

    /// Clears the in-memory bounded embedding cache.
    public func clearCache() {
        cacheLock.lock()
        cache.removeAll(keepingCapacity: false)
        cacheLock.unlock()
    }

    // MARK: - CoreML Inference

    private func embedPrefixed(_ prefixed: String) -> [Float]? {
        if let cached = lookupCache(for: prefixed) {
            return cached
        }

        let encoded = tokenizer.encode(prefixed, maxLength: Self.maxSequenceLength)
        guard encoded.inputIds.count == Self.maxSequenceLength,
              encoded.attentionMask.count == Self.maxSequenceLength else {
            return nil
        }

        let vector: [Float]? = queue.sync {
            do {
                let shape: [NSNumber] = [1, NSNumber(value: Self.maxSequenceLength)]
                let inputIdsArray = try MLMultiArray(shape: shape, dataType: .int32)
                let attentionMaskArray = try MLMultiArray(shape: shape, dataType: .int32)

                let idPtr = inputIdsArray.dataPointer.assumingMemoryBound(to: Int32.self)
                let maskPtr = attentionMaskArray.dataPointer.assumingMemoryBound(to: Int32.self)

                encoded.inputIds.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        idPtr.update(from: base, count: Self.maxSequenceLength)
                    }
                }
                encoded.attentionMask.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        maskPtr.update(from: base, count: Self.maxSequenceLength)
                    }
                }

                let provider = try MLDictionaryFeatureProvider(dictionary: [
                    "input_ids": MLFeatureValue(multiArray: inputIdsArray),
                    "attention_mask": MLFeatureValue(multiArray: attentionMaskArray)
                ])

                let output = try model.prediction(from: provider)
                guard let embArray = output.featureValue(for: "embedding")?.multiArrayValue else {
                    return nil
                }

                let count = embArray.count
                guard count > 0 else { return nil }

                var raw = [Float](repeating: 0, count: count)
                if embArray.dataType == .float32 {
                    let ptr = embArray.dataPointer.assumingMemoryBound(to: Float.self)
                    for i in 0..<count {
                        raw[i] = ptr[i]
                    }
                } else {
                    for i in 0..<count {
                        raw[i] = embArray[i].floatValue
                    }
                }

                // Guard against invalid NaN/Inf outputs
                for value in raw where !value.isFinite {
                    return nil
                }

                return Self.l2Normalize(raw)
            } catch {
                return nil
            }
        }

        if let vector {
            storeCache(vector, for: prefixed)
        }
        return vector
    }

    // MARK: - Bounded LRU Cache

    private func lookupCache(for key: String) -> [Float]? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard var entry = cache[key] else { return nil }
        accessTick &+= 1
        entry.lastAccessTick = accessTick
        cache[key] = entry
        return entry.vector
    }

    private func storeCache(_ vector: [Float], for key: String) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        accessTick &+= 1
        if cache[key] == nil && cache.count >= cacheCapacity {
            if let victimKey = cache.min(by: { $0.value.lastAccessTick < $1.value.lastAccessTick })?.key {
                cache.removeValue(forKey: victimKey)
            }
        }
        cache[key] = CacheEntry(vector: vector, lastAccessTick: accessTick)
    }

    // MARK: - Helpers & Vector Math

    private static func applyPrefix(_ prefix: String, to trimmed: String) -> String {
        let lower = trimmed.lowercased()
        let barePrefix = prefix.trimmingCharacters(in: .whitespaces).lowercased()
        if lower.hasPrefix(barePrefix) {
            return trimmed
        }
        return prefix + trimmed
    }

    public static func l2Normalize(_ vector: [Float]) -> [Float] {
        guard !vector.isEmpty else { return [] }
        var sumSq: Float = 0
        vDSP_svesq(vector, 1, &sumSq, vDSP_Length(vector.count))
        let norm = sqrt(sumSq)
        guard norm > 1e-6 else { return vector }
        var divisor = norm
        var out = [Float](repeating: 0, count: vector.count)
        vDSP_vsdiv(vector, 1, &divisor, &out, 1, vDSP_Length(vector.count))
        return out
    }

    /// Computes cosine similarity between two equal-length Float vectors using Accelerate (`vDSP`).
    /// Safely handles both pre-normalized and non-normalized vectors.
    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard !a.isEmpty, a.count == b.count else { return 0 }
        let len = vDSP_Length(a.count)
        var dot: Float = 0
        var normSqA: Float = 0
        var normSqB: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, len)
        vDSP_svesq(a, 1, &normSqA, len)
        vDSP_svesq(b, 1, &normSqB, len)
        let denom = sqrt(normSqA * normSqB)
        guard denom > 1e-6 else { return 0 }
        let sim = dot / denom
        return max(-1.0, min(1.0, sim))
    }
}
