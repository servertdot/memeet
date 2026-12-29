import Foundation
import AVFoundation

/// Subtle, non-verbal tactile micro-click cues for dictation and Live Mode feedback.
/// Strictly synthesized physical micro-clicks and damped mechanical ticks (no TTS / no tonal beeps).
public enum EarconCue: String, CaseIterable, Codable, Identifiable, Sendable {
    case dictationStart
    case dictationInsert
    case dictationCancel
    case liveStart
    case liveStop
    case liveCommandAccepted
    case liveActionSuccess
    case liveConfirmationPrompt
    case liveErrorOrCancel

    public var id: String { rawValue }
}

/// Pure-Swift tactile click synthesizer and non-blocking playback engine.
///
/// Synthesizes crisp, dry, Apple/Granola-style mechanical micro-clicks using deterministic
/// band-passed impulse bursts layered with ultra-short damped tactile body thocks
/// (zero tonal pitch-glides or hollow bloops). Pre-caches 16-bit PCM WAV buffers per cue
/// and plays them via isolated `AVAudioPlayer` instances without disturbing `AVAudioEngine`.
public final class EarconEngine: @unchecked Sendable {
    public static let shared = EarconEngine()
    public static let defaultVolume: Float = 0.35
    public static let sampleRate: Double = 44_100

    private static let maxSampleAmplitude: Float = 0.95
    private static let targetPeakCeiling: Double = 0.88
    private static let maxActivePlayers = 8

    private let wavCache: [EarconCue: Data]
    private let playbackQueue = DispatchQueue(label: "com.memeet.earcon.playback", qos: .userInteractive)
    private let playersLock = NSLock()
    private var activePlayers: [AVAudioPlayer] = []

    public init() {
        var cache: [EarconCue: Data] = [:]
        cache.reserveCapacity(EarconCue.allCases.count)
        for cue in EarconCue.allCases {
            cache[cue] = Self.synthesizeWAV(for: cue)
        }
        self.wavCache = cache
    }

    // MARK: - Public Synthesis API

    /// Synthesizes normalized mono floating-point PCM samples at `EarconEngine.sampleRate` (44.1 kHz).
    /// All samples are smoothly faded at boundaries and clamped within `[-0.95, 0.95]`.
    public static func synthesizePCM(for cue: EarconCue) -> [Float] {
        let buffer: [Double]

        switch cue {
        case .dictationStart:
            // Crisp tactile single click (precision trackpad / switch press, ~16 ms)
            var mix = makeBuffer(duration: 0.016)
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.0005,
                    seed: 0x1A2B_3C4D,
                    snapFreq: 3_150.0,
                    snapQ: 1.9,
                    snapGain: 0.85,
                    snapDecayTau: 0.0013,
                    highTickFreq: 5_400.0,
                    highTickGain: 0.32,
                    highTickDecayTau: 0.0006,
                    thockFreq: 310.0,
                    thockGain: 0.42,
                    thockDecayTau: 0.0020
                )
            )
            buffer = mix

        case .dictationInsert:
            // Signature Granola-style crisp clean confirmation click (~19 ms)
            // Slightly brighter, tighter mechanical snap with subtle crisp release
            var mix = makeBuffer(duration: 0.019)
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.0005,
                    seed: 0x2B3C_4D5E,
                    snapFreq: 3_850.0,
                    snapQ: 2.1,
                    snapGain: 0.92,
                    snapDecayTau: 0.0012,
                    highTickFreq: 6_200.0,
                    highTickGain: 0.38,
                    highTickDecayTau: 0.00055,
                    thockFreq: 260.0,
                    thockGain: 0.36,
                    thockDecayTau: 0.0019
                )
            )
            // Subtle micro-latch settle 4.5 ms later (makes it feel like a crisp physical click-in)
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.0050,
                    seed: 0x9988_7766,
                    snapFreq: 4_500.0,
                    snapQ: 2.4,
                    snapGain: 0.28,
                    snapDecayTau: 0.0009,
                    highTickFreq: 6_800.0,
                    highTickGain: 0.14,
                    highTickDecayTau: 0.00045,
                    thockFreq: 0.0,
                    thockGain: 0.0,
                    thockDecayTau: 0.001
                )
            )
            buffer = mix

        case .dictationCancel:
            // Soft muted low mechanical thock (~18 ms, dry & understated)
            var mix = makeBuffer(duration: 0.018)
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.0006,
                    seed: 0x3C4D_5E6F,
                    snapFreq: 1_250.0,
                    snapQ: 1.5,
                    snapGain: 0.56,
                    snapDecayTau: 0.0018,
                    highTickFreq: 2_200.0,
                    highTickGain: 0.10,
                    highTickDecayTau: 0.0007,
                    thockFreq: 185.0,
                    thockGain: 0.62,
                    thockDecayTau: 0.0028
                )
            )
            buffer = mix

        case .liveStart:
            // Crisp ascending mechanical double-click (toggle switch ON, ~52 ms)
            var mix = makeBuffer(duration: 0.052)
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.0005,
                    seed: 0x4D5E_6F70,
                    snapFreq: 2_450.0,
                    snapQ: 1.9,
                    snapGain: 0.64,
                    snapDecayTau: 0.0012,
                    highTickFreq: 4_400.0,
                    highTickGain: 0.22,
                    highTickDecayTau: 0.00055,
                    thockFreq: 270.0,
                    thockGain: 0.34,
                    thockDecayTau: 0.0019
                )
            )
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.032,
                    seed: 0x5E6F_7081,
                    snapFreq: 3_900.0,
                    snapQ: 2.1,
                    snapGain: 0.90,
                    snapDecayTau: 0.0013,
                    highTickFreq: 6_300.0,
                    highTickGain: 0.36,
                    highTickDecayTau: 0.00055,
                    thockFreq: 320.0,
                    thockGain: 0.38,
                    thockDecayTau: 0.0018
                )
            )
            buffer = mix

        case .liveStop:
            // Crisp descending mechanical double-click (toggle switch OFF, ~50 ms)
            var mix = makeBuffer(duration: 0.050)
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.0005,
                    seed: 0x6F70_8192,
                    snapFreq: 3_100.0,
                    snapQ: 1.8,
                    snapGain: 0.68,
                    snapDecayTau: 0.0012,
                    highTickFreq: 5_000.0,
                    highTickGain: 0.20,
                    highTickDecayTau: 0.00055,
                    thockFreq: 260.0,
                    thockGain: 0.34,
                    thockDecayTau: 0.0019
                )
            )
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.030,
                    seed: 0x7081_92A3,
                    snapFreq: 1_550.0,
                    snapQ: 1.6,
                    snapGain: 0.64,
                    snapDecayTau: 0.0017,
                    highTickFreq: 2_600.0,
                    highTickGain: 0.12,
                    highTickDecayTau: 0.00065,
                    thockFreq: 190.0,
                    thockGain: 0.56,
                    thockDecayTau: 0.0026
                )
            )
            buffer = mix

        case .liveCommandAccepted:
            // Ultra-minimal precision watch-crown single micro-tick (~14 ms)
            var mix = makeBuffer(duration: 0.014)
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.0005,
                    seed: 0x8192_A3B4,
                    snapFreq: 4_100.0,
                    snapQ: 2.3,
                    snapGain: 0.78,
                    snapDecayTau: 0.00095,
                    highTickFreq: 6_600.0,
                    highTickGain: 0.34,
                    highTickDecayTau: 0.00045,
                    thockFreq: 340.0,
                    thockGain: 0.22,
                    thockDecayTau: 0.0014
                )
            )
            buffer = mix

        case .liveActionSuccess:
            // Crisp light double-tick ("тик-так", ~44 ms, dry & snappy)
            var mix = makeBuffer(duration: 0.044)
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.0005,
                    seed: 0x92A3_B4C5,
                    snapFreq: 2_850.0,
                    snapQ: 2.0,
                    snapGain: 0.68,
                    snapDecayTau: 0.0011,
                    highTickFreq: 5_100.0,
                    highTickGain: 0.24,
                    highTickDecayTau: 0.0005,
                    thockFreq: 280.0,
                    thockGain: 0.30,
                    thockDecayTau: 0.0016
                )
            )
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.025,
                    seed: 0xA3B4_C5D6,
                    snapFreq: 4_250.0,
                    snapQ: 2.2,
                    snapGain: 0.88,
                    snapDecayTau: 0.00115,
                    highTickFreq: 6_900.0,
                    highTickGain: 0.36,
                    highTickDecayTau: 0.0005,
                    thockFreq: 330.0,
                    thockGain: 0.28,
                    thockDecayTau: 0.0015
                )
            )
            buffer = mix

        case .liveConfirmationPrompt:
            // Distinct spaced double-tap click (~56 ms) to subtly cue confirmation checkpoint
            var mix = makeBuffer(duration: 0.056)
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.0005,
                    seed: 0xB4C5_D6E7,
                    snapFreq: 2_150.0,
                    snapQ: 2.2,
                    snapGain: 0.72,
                    snapDecayTau: 0.0014,
                    highTickFreq: 3_800.0,
                    highTickGain: 0.20,
                    highTickDecayTau: 0.0006,
                    thockFreq: 245.0,
                    thockGain: 0.36,
                    thockDecayTau: 0.0020
                )
            )
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.036,
                    seed: 0xC5D6_E7F8,
                    snapFreq: 3_050.0,
                    snapQ: 2.3,
                    snapGain: 0.78,
                    snapDecayTau: 0.0014,
                    highTickFreq: 4_900.0,
                    highTickGain: 0.24,
                    highTickDecayTau: 0.0006,
                    thockFreq: 275.0,
                    thockGain: 0.34,
                    thockDecayTau: 0.0019
                )
            )
            buffer = mix

        case .liveErrorOrCancel:
            // Muted tight low double-thock (~40 ms, unmistakable tactile stop)
            var mix = makeBuffer(duration: 0.040)
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.0006,
                    seed: 0xD6E7_F809,
                    snapFreq: 1_150.0,
                    snapQ: 1.5,
                    snapGain: 0.62,
                    snapDecayTau: 0.0017,
                    highTickFreq: 2_100.0,
                    highTickGain: 0.10,
                    highTickDecayTau: 0.00065,
                    thockFreq: 175.0,
                    thockGain: 0.65,
                    thockDecayTau: 0.0026
                )
            )
            addTactileClick(
                into: &mix,
                spec: ClickSpec(
                    startTime: 0.021,
                    seed: 0xE7F8_091A,
                    snapFreq: 900.0,
                    snapQ: 1.4,
                    snapGain: 0.54,
                    snapDecayTau: 0.0018,
                    highTickFreq: 1_700.0,
                    highTickGain: 0.08,
                    highTickDecayTau: 0.00065,
                    thockFreq: 145.0,
                    thockGain: 0.60,
                    thockDecayTau: 0.0028
                )
            )
            buffer = mix
        }

        return finalizePCM(buffer)
    }

    /// Encodes the synthesized cue into a valid 16-bit mono PCM WAV payload (`RIFF`/`WAVE`/`fmt `/`data`).
    public static func synthesizeWAV(for cue: EarconCue) -> Data {
        let samples = synthesizePCM(for: cue)
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let sampleRateInt = UInt32(sampleRate)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let byteRate = sampleRateInt * UInt32(blockAlign)
        let dataSize = UInt32(samples.count * Int(blockAlign))
        let riffChunkSize = UInt32(36) + dataSize

        var data = Data()
        data.reserveCapacity(44 + Int(dataSize))

        // RIFF header
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLittleEndian(riffChunkSize, to: &data)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"

        // fmt subchunk
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLittleEndian(UInt32(16), to: &data)          // PCM subchunk size
        appendLittleEndian(UInt16(1), to: &data)           // AudioFormat = 1 (PCM)
        appendLittleEndian(numChannels, to: &data)
        appendLittleEndian(sampleRateInt, to: &data)
        appendLittleEndian(byteRate, to: &data)
        appendLittleEndian(blockAlign, to: &data)
        appendLittleEndian(bitsPerSample, to: &data)

        // data subchunk
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLittleEndian(dataSize, to: &data)

        for sample in samples {
            let clamped = max(-maxSampleAmplitude, min(maxSampleAmplitude, sample))
            let scaled = Int((Double(clamped) * 32_767.0).rounded())
            let pcm16 = Int16(clamping: scaled)
            appendLittleEndian(pcm16, to: &data)
        }

        return data
    }

    // MARK: - Playback

    /// Plays a pre-cached earcon asynchronously without blocking the caller or disturbing audio capture.
    public func play(_ cue: EarconCue, enabled: Bool, volume: Float = EarconEngine.defaultVolume) {
        guard enabled, volume.isFinite, volume > 0.001 else { return }
        guard let wavData = wavCache[cue] else { return }
        let clampedVolume = min(max(volume, 0.0), 1.0)

        playbackQueue.async { [weak self] in
            guard let self else { return }
            guard let player = try? AVAudioPlayer(data: wavData) else { return }
            player.volume = clampedVolume
            player.prepareToPlay()

            self.playersLock.lock()
            self.activePlayers.removeAll { !$0.isPlaying }
            if self.activePlayers.count >= Self.maxActivePlayers {
                self.activePlayers.removeFirst()
            }
            self.activePlayers.append(player)
            self.playersLock.unlock()

            _ = player.play()
        }
    }

    // MARK: - Physical Tactile Click Synthesis

    private struct ClickSpec {
        let startTime: Double
        let seed: UInt64
        /// Center frequency (Hz) of the main mechanical snap resonator (band-passed noise + impulse).
        let snapFreq: Double
        /// Q factor of the snap filter (1.4–2.5 keeps it dry & crisp, never ringing like a bell).
        let snapQ: Double
        let snapGain: Double
        let snapDecayTau: Double
        /// Ultra-short high-frequency edge tick (4–7 kHz, < 1 ms) for crisp switch definition.
        let highTickFreq: Double
        let highTickGain: Double
        let highTickDecayTau: Double
        /// Heavily damped low-mid tactile body thock (140–340 Hz, ~1.5–2.8 ms) for physical solidity.
        let thockFreq: Double
        let thockGain: Double
        let thockDecayTau: Double
    }

    /// Deterministic xorshift64* PRNG so synthesized clicks are 100% reproducible across runs and tests.
    private struct DeterministicNoise {
        var state: UInt64

        init(seed: UInt64) {
            self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
        }

        mutating func nextSample() -> Double {
            var x = state
            x ^= x >> 12
            x ^= x << 25
            x ^= x >> 27
            state = x
            let y = x &* 0x2545_F491_4F6C_DD1D
            // Map to [-1.0, 1.0]
            let unit = Double(y >> 11) * (1.0 / Double(1 << 53))
            return unit * 2.0 - 1.0
        }
    }

    /// Constant-peak-gain 2-pole biquad band-pass filter (RBJ Audio EQ Cookbook).
    private struct BiquadBandPass {
        private let b0: Double
        private let b1: Double
        private let b2: Double
        private let a1: Double
        private let a2: Double
        private var x1 = 0.0
        private var x2 = 0.0
        private var y1 = 0.0
        private var y2 = 0.0

        init(frequency: Double, q: Double, sampleRate: Double) {
            let clampedFreq = min(max(frequency, 40.0), sampleRate * 0.45)
            let clampedQ = max(q, 0.3)
            let w0 = 2.0 * Double.pi * clampedFreq / sampleRate
            let cosW0 = cos(w0)
            let sinW0 = sin(w0)
            let alpha = sinW0 / (2.0 * clampedQ)

            let a0 = 1.0 + alpha
            self.b0 = alpha / a0
            self.b1 = 0.0
            self.b2 = -alpha / a0
            self.a1 = (-2.0 * cosW0) / a0
            self.a2 = (1.0 - alpha) / a0
        }

        mutating func process(_ x0: Double) -> Double {
            let y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1
            x1 = x0
            y2 = y1
            y1 = y0
            return y0
        }
    }

    private static func makeBuffer(duration: Double) -> [Double] {
        let count = max(16, Int((duration * sampleRate).rounded()))
        return Array(repeating: 0.0, count: count)
    }

    private static func addTactileClick(into buffer: inout [Double], spec: ClickSpec) {
        let sr = sampleRate
        let startIndex = max(0, Int((spec.startTime * sr).rounded()))
        // Each click completely decays within ~14 ms
        let clickLength = Int((0.015 * sr).rounded())
        let endIndex = min(buffer.count, startIndex + clickLength)
        guard startIndex < endIndex else { return }

        var noise = DeterministicNoise(seed: spec.seed)
        var snapFilter = BiquadBandPass(frequency: spec.snapFreq, q: spec.snapQ, sampleRate: sr)
        var tickFilter = BiquadBandPass(frequency: spec.highTickFreq, q: 1.6, sampleRate: sr)

        let twoPi = 2.0 * Double.pi
        var thockPhase = 0.0
        // Ultra-fast 0.18 ms physical switch contact attack
        let attackSec = 0.00018

        for idx in startIndex..<endIndex {
            let localSample = idx - startIndex
            let t = Double(localSample) / sr

            // Fast tactile onset envelope
            let attackEnv: Double = t < attackSec
                ? 0.5 * (1.0 - cos(Double.pi * t / attackSec))
                : 1.0

            // Sharp initial mechanical contact impulse + deterministic micro-texture noise
            let impulse: Double
            if localSample == 0 {
                impulse = 1.0
            } else if localSample == 1 {
                impulse = -0.75
            } else if localSample == 2 {
                impulse = 0.35
            } else {
                impulse = 0.0
            }

            let rawExcitation = impulse * 1.6 + noise.nextSample() * 0.55

            // 1. Primary dry mechanical snap (band-passed noise + contact impulse, ~1–1.8 ms decay)
            let snapEnv = attackEnv * exp(-t / max(spec.snapDecayTau, 1e-5))
            let snapOut = snapFilter.process(rawExcitation * snapEnv) * spec.snapGain * 2.2

            // 2. Crisp high-frequency edge tick (< 0.7 ms) for switch articulation
            var tickOut = 0.0
            if spec.highTickGain > 0 {
                let tickEnv = attackEnv * exp(-t / max(spec.highTickDecayTau, 1e-5))
                tickOut = tickFilter.process(rawExcitation * tickEnv) * spec.highTickGain * 2.4
            }

            // 3. Heavily damped tactile body thock (single damped impulse, ~1.5–2.8 ms, zero ringing pitch)
            var thockOut = 0.0
            if spec.thockGain > 0, spec.thockFreq > 0 {
                thockPhase += twoPi * spec.thockFreq / sr
                let thockEnv = attackEnv * exp(-t / max(spec.thockDecayTau, 1e-5))
                thockOut = sin(thockPhase) * thockEnv * spec.thockGain
            }

            buffer[idx] += snapOut + tickOut + thockOut
        }
    }

    private static func finalizePCM(_ raw: [Double]) -> [Float] {
        guard !raw.isEmpty else { return [] }
        var buffer = raw

        // Ultra-short boundary micro-fades to preserve crisp click attack while preventing DC jumps
        let fadeInSamples = min(buffer.count / 8, max(4, Int((0.00025 * sampleRate).rounded())))
        let fadeOutSamples = min(buffer.count / 4, max(12, Int((0.0020 * sampleRate).rounded())))

        if fadeInSamples > 1 {
            for i in 0..<fadeInSamples {
                let w = 0.5 * (1.0 - cos(Double.pi * Double(i) / Double(fadeInSamples - 1)))
                buffer[i] *= w
            }
        }
        if fadeOutSamples > 1 {
            let start = buffer.count - fadeOutSamples
            for i in 0..<fadeOutSamples {
                let w = 0.5 * (1.0 + cos(Double.pi * Double(i) / Double(fadeOutSamples - 1)))
                buffer[start + i] *= w
            }
        }

        // Exact zero endpoints
        buffer[0] = 0.0
        buffer[buffer.count - 1] = 0.0

        // Normalize peak cleanly to targetPeakCeiling so every tactile click has consistent presence
        var peak = 0.0
        for s in buffer {
            let a = abs(s)
            if a > peak { peak = a }
        }
        let scale = peak > 1e-6 ? (targetPeakCeiling / peak) : 1.0

        let maxAmp = maxSampleAmplitude
        return buffer.map { val in
            let scaled = Float(val * scale)
            if !scaled.isFinite { return 0 }
            return max(-maxAmp, min(maxAmp, scaled))
        }
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { bytes in
            data.append(contentsOf: bytes)
        }
    }
}
