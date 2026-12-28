import Foundation
import CoreML
import Accelerate

public enum SpeakerEmbedderError: LocalizedError {
    case modelsMissing
    case predictionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .modelsMissing:
            return L10n.tr(
                "CoreML diarization models (FBank.mlmodelc / Embedding.mlmodelc) not found.",
                ru: "CoreML модели диаризации (FBank.mlmodelc / Embedding.mlmodelc) не найдены."
            )
        case .predictionFailed(let msg):
            return L10n.tr(
                "Failed to extract speaker embedding: \(msg)",
                ru: "Ошибка извлечения голосового эмбеддинга: \(msg)"
            )
        }
    }
}

/// On-device neural speaker embedder running pyannote Community-1 WeSpeaker ResNet34 via CoreML
/// (FBank.mlmodelc + Embedding.mlmodelc -> 256-dim L2-normalized Float32 voiceprint).
///
/// Important: `FBank.mlmodelc` applies global Cepstral Mean Normalization (CMVN) across the entire
/// 10-second (160,000-sample) window. Zero-padding short clips corrupts CMVN statistics and causes
/// embeddings to encode clip duration instead of speaker identity. Therefore we strip silence frames
/// and tile active speech cleanly to fill the full 10-second window before running FBank + Embedding.
public final class SpeakerEmbedder: @unchecked Sendable {
    public static let sampleRate: Double = 16_000
    public static let maxSamples: Int = 160_000 // 10.0 s window
    public static let weightFrames: Int = 589
    public static let minSpeechSamples: Int = 9_600 // 0.6 s of active speech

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

    /// Extracts a duration-invariant 256-dim L2-normalized speaker embedding from mono 16 kHz Float32 audio.
    /// Returns `nil` if the clip has less than 0.6 s of active speech.
    public func extractEmbedding(samples: [Float]) -> [Float]? {
        guard samples.count >= Self.minSpeechSamples else { return nil }

        // 1. Strip silence/pause frames so only active speech enters FBank CMVN & WeSpeaker pooling
        let speechOnly = Self.extractActiveSpeech(samples: samples)
        guard speechOnly.count >= Self.minSpeechSamples else { return nil }

        return queue.sync {
            do {
                // 2. Fill the full 10-second [1, 1, 160000] buffer with zero silence padding:
                //    - If >= 10s: take the center 10s window
                //    - If < 10s: tile the active speech cleanly (with short 16ms crossfade at seam)
                let filled = Self.prepareFull10SecondWindow(from: speechOnly)

                let audioArray = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.maxSamples)], dataType: .float32)
                let audioPtr = audioArray.dataPointer.assumingMemoryBound(to: Float.self)
                filled.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        audioPtr.update(from: base, count: Self.maxSamples)
                    }
                }

                let fbankInput = try MLDictionaryFeatureProvider(dictionary: [
                    "audio": MLFeatureValue(multiArray: audioArray)
                ])
                let fbankOut = try fbankModel.prediction(from: fbankInput)
                guard let fbankFeatures = fbankOut.featureValue(for: "fbank_features")?.multiArrayValue else {
                    return nil
                }

                // 3. All 589 frames contain active speech of this speaker -> uniform weight 1.0
                let weightsArray = try MLMultiArray(shape: [1, NSNumber(value: Self.weightFrames)], dataType: .float32)
                let weightsPtr = weightsArray.dataPointer.assumingMemoryBound(to: Float.self)
                weightsPtr.initialize(repeating: 1.0, count: Self.weightFrames)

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

    /// Energy-based speech frame selector (20 ms frames) that removes leading/trailing/internal pauses.
    private static func extractActiveSpeech(samples: [Float]) -> [Float] {
        let frameSize = 320 // 20 ms at 16 kHz
        let numFrames = samples.count / frameSize
        guard numFrames > 0 else { return [] }

        var frameRMS = [Float](repeating: 0, count: numFrames)
        var maxRMS: Float = 0
        for f in 0..<numFrames {
            var rms: Float = 0
            samples.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    vDSP_rmsqv(base.advanced(by: f * frameSize), 1, &rms, vDSP_Length(frameSize))
                }
            }
            frameRMS[f] = rms
            if rms > maxRMS { maxRMS = rms }
        }

        // Completely silent clip
        guard maxRMS > 0.004 else { return [] }

        // Keep frames above max(absolute floor, 12% of peak speech RMS) with 1-frame hangover padding
        let threshold = max(0.004, maxRMS * 0.12)
        var active = [Bool](repeating: false, count: numFrames)
        for f in 0..<numFrames where frameRMS[f] >= threshold {
            active[f] = true
            if f > 0 { active[f - 1] = true }
            if f + 1 < numFrames { active[f + 1] = true }
        }

        var out: [Float] = []
        out.reserveCapacity(samples.count)
        for f in 0..<numFrames where active[f] {
            let start = f * frameSize
            out.append(contentsOf: samples[start..<(start + frameSize)])
        }

        // Normalize RMS gently so quiet vs loud microphones produce comparable FBank energy
        var outRMS: Float = 0
        if !out.isEmpty {
            vDSP_rmsqv(out, 1, &outRMS, vDSP_Length(out.count))
            if outRMS > 1e-5 {
                var gain = min(10.0, 0.08 / outRMS)
                vDSP_vsmul(out, 1, &gain, &out, 1, vDSP_Length(out.count))
                // Soft clip to [-1, 1]
                var lo: Float = -1.0
                var hi: Float = 1.0
                vDSP_vclip(out, 1, &lo, &hi, &out, 1, vDSP_Length(out.count))
            }
        }
        return out
    }

    private static func prepareFull10SecondWindow(from speech: [Float]) -> [Float] {
        let target = Self.maxSamples
        if speech.count >= target {
            let start = (speech.count - target) / 2
            return Array(speech[start..<(start + target)])
        }

        var out = [Float](repeating: 0, count: target)
        let n = speech.count
        var written = 0
        while written < target {
            let toCopy = min(n, target - written)
            for i in 0..<toCopy {
                out[written + i] = speech[i]
            }
            // Apply a tiny 8 ms linear crossfade at tile seams to avoid click artifacts
            if written > 0 && toCopy >= 128 && n >= 128 {
                let fade = 128
                for i in 0..<fade {
                    let alpha = Float(i) / Float(fade)
                    let prevTail = speech[n - fade + i]
                    out[written + i] = prevTail * (1.0 - alpha) + speech[i] * alpha
                }
            }
            written += toCopy
        }
        return out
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
