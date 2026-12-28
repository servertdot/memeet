import Foundation
import CoreML
import Accelerate

public enum SpeakerEmbedderError: LocalizedError {
    case modelsMissing
    case predictionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .modelsMissing:
            return "CoreML модели диаризации (FBank.mlmodelc / Embedding.mlmodelc) не найдены."
        case .predictionFailed(let msg):
            return "Ошибка извлечения голосового эмбеддинга: \(msg)"
        }
    }
}

/// On-device neural speaker embedder running pyannote Community-1 WeSpeaker ResNet34 via CoreML
/// (FBank.mlmodelc + Embedding.mlmodelc -> 256-dim L2-normalized Float32 voiceprint).
public final class SpeakerEmbedder: @unchecked Sendable {
    public static let sampleRate: Double = 16_000
    public static let maxSamples: Int = 160_000 // 10.0 s window
    public static let weightFrames: Int = 589
    public static let minSamples: Int = 9_600   // 0.6 s minimum speech

    private let fbankModel: MLModel
    private let embeddingModel: MLModel
    private let queue = DispatchQueue(label: "com.memeet.speaker.embedder", qos: .userInitiated)

    public init(fbankModelPath: String, embeddingModelPath: String) throws {
        let fbankConfig = MLModelConfiguration()
        fbankConfig.computeUnits = .cpuOnly // Recommended by pyannote FBank metadata

        let embConfig = MLModelConfiguration()
        embConfig.computeUnits = .cpuAndNeuralEngine

        self.fbankModel = try MLModel(contentsOf: URL(fileURLWithPath: fbankModelPath), configuration: fbankConfig)
        self.embeddingModel = try MLModel(contentsOf: URL(fileURLWithPath: embeddingModelPath), configuration: embConfig)
    }

    public convenience init?(paths: ModelPaths) {
        guard let fbank = paths.fbankModelPath, let emb = paths.embeddingModelPath else {
            return nil
        }
        try? self.init(fbankModelPath: fbank, embeddingModelPath: emb)
    }

    /// Extracts a 256-dim L2-normalized speaker embedding from mono 16 kHz Float32 audio.
    /// Returns `nil` if the clip is shorter than 0.6 s or silent.
    public func extractEmbedding(samples: [Float]) -> [Float]? {
        guard samples.count >= Self.minSamples else { return nil }

        // Skip near-silent segments so noise doesn't pollute speaker clusters
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        guard rms > 0.003 else { return nil }

        return queue.sync {
            do {
                let usedCount: Int
                let slice: ArraySlice<Float>
                if samples.count > Self.maxSamples {
                    // Use the middle 10 seconds for long turns (usually cleanest speech)
                    let start = (samples.count - Self.maxSamples) / 2
                    slice = samples[start..<(start + Self.maxSamples)]
                    usedCount = Self.maxSamples
                } else {
                    slice = samples[...]
                    usedCount = samples.count
                }

                // 1. Build [1, 1, 160000] audio tensor
                let audioArray = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.maxSamples)], dataType: .float32)
                let audioPtr = audioArray.dataPointer.assumingMemoryBound(to: Float.self)
                audioPtr.initialize(repeating: 0, count: Self.maxSamples)
                slice.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        audioPtr.update(from: base, count: usedCount)
                    }
                }

                let fbankInput = try MLDictionaryFeatureProvider(dictionary: [
                    "audio": MLFeatureValue(multiArray: audioArray)
                ])
                let fbankOut = try fbankModel.prediction(from: fbankInput)
                guard let fbankFeatures = fbankOut.featureValue(for: "fbank_features")?.multiArrayValue else {
                    return nil
                }

                // 2. Build [1, 589] active speech frame mask (1.0 on real audio frames, 0.0 on zero padding)
                let weightsArray = try MLMultiArray(shape: [1, NSNumber(value: Self.weightFrames)], dataType: .float32)
                let weightsPtr = weightsArray.dataPointer.assumingMemoryBound(to: Float.self)
                let activeFrames = max(1, min(Self.weightFrames, Int(ceil(Double(Self.weightFrames) * Double(usedCount) / Double(Self.maxSamples)))))
                for i in 0..<Self.weightFrames {
                    weightsPtr[i] = i < activeFrames ? 1.0 : 0.0
                }

                let embInput = try MLDictionaryFeatureProvider(dictionary: [
                    "fbank_features": MLFeatureValue(multiArray: fbankFeatures),
                    "weights": MLFeatureValue(multiArray: weightsArray)
                ])
                let embOut = try embeddingModel.prediction(from: embInput)
                guard let embArray = embOut.featureValue(for: "embedding")?.multiArrayValue else {
                    return nil
                }

                let count = embArray.count
                guard count > 0 else { return nil }
                var vector = [Float](repeating: 0, count: count)
                if embArray.dataType == .float32 {
                    let ptr = embArray.dataPointer.assumingMemoryBound(to: Float.self)
                    for i in 0..<count { vector[i] = ptr[i] }
                } else {
                    for i in 0..<count { vector[i] = embArray[i].floatValue }
                }

                return Self.l2Normalize(vector)
            } catch {
                return nil
            }
        }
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

    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard !a.isEmpty, a.count == b.count else { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return dot
    }
}
