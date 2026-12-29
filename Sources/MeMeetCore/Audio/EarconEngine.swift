import Foundation
import AVFoundation

/// Subtle, non-verbal tactile micro-sound cues for dictation and Live Mode feedback.
/// Strictly synthesized acoustic micro-clicks and harmonic taps (no TTS / speech).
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

/// Pure-Swift tactile earcon synthesizer and non-blocking playback engine.
///
/// Generates ultra-light, Granola-style micro-clicks and harmonic taps in memory,
/// pre-caches 16-bit PCM WAV buffers per cue, and plays them via isolated `AVAudioPlayer`
/// instances so ongoing `AVAudioEngine` microphone or CoreAudio system capture is never disturbed.
public final class EarconEngine: @unchecked Sendable {
    public static let shared = EarconEngine()
    public static let defaultVolume: Float = 0.35
    public static let sampleRate: Double = 44_100

    private static let maxSampleAmplitude: Float = 0.95
    private static let targetPeakCeiling: Double = 0.85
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
            // Soft crisp rising wood/glass click (~28 ms, soft transient + ~920 Hz -> 1180 Hz)
            var mix = makeBuffer(duration: 0.028)
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.0,
                    duration: 0.028,
                    startFreq: 920.0,
                    endFreq: 1180.0,
                    gain: 0.68,
                    decayTau: 0.0085,
                    attack: 0.0014,
                    release: 0.005,
                    harmonic2Gain: 0.22,
                    harmonic3Gain: 0.08,
                    transientGain: 0.24,
                    transientFreq: 2550.0,
                    transientDuration: 0.0024
                )
            )
            buffer = mix

        case .dictationInsert:
            // Signature Granola-style subtle crisp confirmation click/pop (~32 ms, damped click + ~1320 Hz micro-harmonic)
            var mix = makeBuffer(duration: 0.032)
            // Organic damped pop transient (brief downward pitch snap into 1320 Hz)
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.0,
                    duration: 0.007,
                    startFreq: 2050.0,
                    endFreq: 1320.0,
                    gain: 0.34,
                    decayTau: 0.0022,
                    attack: 0.0008,
                    release: 0.002,
                    harmonic2Gain: 0.14,
                    harmonic3Gain: 0.0,
                    transientGain: 0.22,
                    transientFreq: 3200.0,
                    transientDuration: 0.0018
                )
            )
            // Silky bright ~1320 Hz micro-harmonic body
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.001,
                    duration: 0.031,
                    startFreq: 1320.0,
                    endFreq: 1345.0,
                    gain: 0.62,
                    decayTau: 0.0095,
                    attack: 0.0015,
                    release: 0.006,
                    harmonic2Gain: 0.16,
                    harmonic3Gain: 0.07,
                    transientGain: 0.0,
                    transientFreq: 0.0,
                    transientDuration: 0.0
                )
            )
            // Subtle musical fifth shimmer (1980 Hz) for pleasant clarity
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.0015,
                    duration: 0.022,
                    startFreq: 1980.0,
                    endFreq: 1980.0,
                    gain: 0.18,
                    decayTau: 0.0060,
                    attack: 0.0012,
                    release: 0.005,
                    harmonic2Gain: 0.0,
                    harmonic3Gain: 0.0,
                    transientGain: 0.0,
                    transientFreq: 0.0,
                    transientDuration: 0.0
                )
            )
            buffer = mix

        case .dictationCancel:
            // Muted soft downward tap (~30 ms, ~420 Hz -> 290 Hz)
            var mix = makeBuffer(duration: 0.030)
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.0,
                    duration: 0.030,
                    startFreq: 420.0,
                    endFreq: 290.0,
                    gain: 0.66,
                    decayTau: 0.0105,
                    attack: 0.0020,
                    release: 0.006,
                    harmonic2Gain: 0.12,
                    harmonic3Gain: 0.0,
                    transientGain: 0.14,
                    transientFreq: 980.0,
                    transientDuration: 0.0025
                )
            )
            buffer = mix

        case .liveStart:
            // Light pleasant airy double-tap ascending (~72 ms, ~880 Hz then ~1320 Hz)
            var mix = makeBuffer(duration: 0.072)
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.0,
                    duration: 0.034,
                    startFreq: 880.0,
                    endFreq: 892.0,
                    gain: 0.56,
                    decayTau: 0.0110,
                    attack: 0.0018,
                    release: 0.006,
                    harmonic2Gain: 0.18,
                    harmonic3Gain: 0.05,
                    transientGain: 0.16,
                    transientFreq: 2400.0,
                    transientDuration: 0.0020
                )
            )
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.030,
                    duration: 0.042,
                    startFreq: 1320.0,
                    endFreq: 1335.0,
                    gain: 0.64,
                    decayTau: 0.0135,
                    attack: 0.0018,
                    release: 0.008,
                    harmonic2Gain: 0.16,
                    harmonic3Gain: 0.06,
                    transientGain: 0.18,
                    transientFreq: 2950.0,
                    transientDuration: 0.0020
                )
            )
            buffer = mix

        case .liveStop:
            // Warm descending double-tap (~68 ms, ~990 Hz then ~660 Hz)
            var mix = makeBuffer(duration: 0.068)
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.0,
                    duration: 0.030,
                    startFreq: 990.0,
                    endFreq: 978.0,
                    gain: 0.54,
                    decayTau: 0.0100,
                    attack: 0.0020,
                    release: 0.006,
                    harmonic2Gain: 0.12,
                    harmonic3Gain: 0.0,
                    transientGain: 0.14,
                    transientFreq: 2100.0,
                    transientDuration: 0.0020
                )
            )
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.028,
                    duration: 0.040,
                    startFreq: 660.0,
                    endFreq: 648.0,
                    gain: 0.60,
                    decayTau: 0.0135,
                    attack: 0.0022,
                    release: 0.008,
                    harmonic2Gain: 0.10,
                    harmonic3Gain: 0.0,
                    transientGain: 0.12,
                    transientFreq: 1650.0,
                    transientDuration: 0.0022
                )
            )
            buffer = mix

        case .liveCommandAccepted:
            // Subtle crisp micro-tick (~22 ms, ~1480 Hz)
            var mix = makeBuffer(duration: 0.022)
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.0,
                    duration: 0.022,
                    startFreq: 1480.0,
                    endFreq: 1510.0,
                    gain: 0.60,
                    decayTau: 0.0062,
                    attack: 0.0010,
                    release: 0.0045,
                    harmonic2Gain: 0.18,
                    harmonic3Gain: 0.06,
                    transientGain: 0.24,
                    transientFreq: 3400.0,
                    transientDuration: 0.0016
                )
            )
            buffer = mix

        case .liveActionSuccess:
            // Pleasant light two-note harmonic marimba tap (~65 ms, ~1046 Hz + ~1568 Hz)
            var mix = makeBuffer(duration: 0.065)
            // C6 marimba note
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.0,
                    duration: 0.048,
                    startFreq: 1046.5,
                    endFreq: 1046.5,
                    gain: 0.56,
                    decayTau: 0.0150,
                    attack: 0.0015,
                    release: 0.008,
                    harmonic2Gain: 0.10,
                    harmonic3Gain: 0.16,
                    transientGain: 0.18,
                    transientFreq: 2800.0,
                    transientDuration: 0.0022
                )
            )
            // G6 harmonic marimba note overlapping closely
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.016,
                    duration: 0.049,
                    startFreq: 1568.0,
                    endFreq: 1568.0,
                    gain: 0.54,
                    decayTau: 0.0165,
                    attack: 0.0015,
                    release: 0.009,
                    harmonic2Gain: 0.12,
                    harmonic3Gain: 0.12,
                    transientGain: 0.16,
                    transientFreq: 3600.0,
                    transientDuration: 0.0020
                )
            )
            buffer = mix

        case .liveConfirmationPrompt:
            // Gentle questioning soft two-tone pulse (~75 ms, ~784 Hz -> ~1046 Hz)
            var mix = makeBuffer(duration: 0.075)
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.0,
                    duration: 0.035,
                    startFreq: 784.0,
                    endFreq: 792.0,
                    gain: 0.52,
                    decayTau: 0.0125,
                    attack: 0.0028,
                    release: 0.007,
                    harmonic2Gain: 0.12,
                    harmonic3Gain: 0.0,
                    transientGain: 0.08,
                    transientFreq: 1850.0,
                    transientDuration: 0.0022
                )
            )
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.032,
                    duration: 0.043,
                    startFreq: 1046.5,
                    endFreq: 1072.0,
                    gain: 0.56,
                    decayTau: 0.0155,
                    attack: 0.0028,
                    release: 0.009,
                    harmonic2Gain: 0.14,
                    harmonic3Gain: 0.0,
                    transientGain: 0.08,
                    transientFreq: 2350.0,
                    transientDuration: 0.0022
                )
            )
            buffer = mix

        case .liveErrorOrCancel:
            // Soft muted low pulse (~48 ms, ~330 Hz)
            var mix = makeBuffer(duration: 0.048)
            addVoice(
                into: &mix,
                voice: VoiceSpec(
                    startTime: 0.0,
                    duration: 0.048,
                    startFreq: 338.0,
                    endFreq: 320.0,
                    gain: 0.64,
                    decayTau: 0.0165,
                    attack: 0.0030,
                    release: 0.010,
                    harmonic2Gain: 0.10,
                    harmonic3Gain: 0.0,
                    transientGain: 0.10,
                    transientFreq: 820.0,
                    transientDuration: 0.0028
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

    // MARK: - Internal Synthesis Helpers

    private struct VoiceSpec {
        let startTime: Double
        let duration: Double
        let startFreq: Double
        let endFreq: Double
        let gain: Double
        let decayTau: Double
        let attack: Double
        let release: Double
        let harmonic2Gain: Double
        let harmonic3Gain: Double
        let transientGain: Double
        let transientFreq: Double
        let transientDuration: Double
    }

    private static func makeBuffer(duration: Double) -> [Double] {
        let count = max(16, Int((duration * sampleRate).rounded()))
        return Array(repeating: 0.0, count: count)
    }

    private static func addVoice(into buffer: inout [Double], voice: VoiceSpec) {
        let sr = sampleRate
        let startIndex = max(0, Int((voice.startTime * sr).rounded()))
        let voiceSamples = max(1, Int((voice.duration * sr).rounded()))
        let endIndex = min(buffer.count, startIndex + voiceSamples)
        guard startIndex < endIndex else { return }

        let twoPi = 2.0 * Double.pi
        var phase1 = 0.0
        var phase2 = 0.0
        var phase3 = 0.0
        var transientPhase = 0.0

        let invDuration = 1.0 / max(voice.duration, 1e-6)
        let freqRatio = voice.endFreq / max(voice.startFreq, 1.0)
        let releaseStart = max(0.0, voice.duration - voice.release)

        for idx in startIndex..<endIndex {
            let localSample = idx - startIndex
            let localT = Double(localSample) / sr
            let progress = min(1.0, max(0.0, localT * invDuration))

            // Smooth exponential pitch glide with continuous phase integration
            let instFreq = voice.startFreq * pow(freqRatio, progress)
            phase1 += twoPi * instFreq / sr
            phase2 += twoPi * (instFreq * 2.0) / sr
            // Slight woody 3.98x overtone character for marimba/wood warmth
            phase3 += twoPi * (instFreq * 3.98) / sr

            // Smooth raised-cosine attack
            let attackEnv: Double
            if voice.attack > 0, localT < voice.attack {
                attackEnv = 0.5 * (1.0 - cos(Double.pi * localT / voice.attack))
            } else {
                attackEnv = 1.0
            }

            // Smooth raised-cosine release
            let releaseEnv: Double
            if voice.release > 0, localT > releaseStart {
                let relProgress = min(1.0, (localT - releaseStart) / voice.release)
                releaseEnv = 0.5 * (1.0 + cos(Double.pi * relProgress))
            } else {
                releaseEnv = 1.0
            }

            let decay1 = exp(-localT / max(voice.decayTau, 1e-5))
            let decay2 = exp(-localT / max(voice.decayTau * 0.52, 1e-5))
            let decay3 = exp(-localT / max(voice.decayTau * 0.28, 1e-5))

            var sample = sin(phase1) * decay1
            if voice.harmonic2Gain > 0 {
                sample += voice.harmonic2Gain * sin(phase2) * decay2
            }
            if voice.harmonic3Gain > 0 {
                sample += voice.harmonic3Gain * sin(phase3) * decay3
            }

            sample *= voice.gain * attackEnv * releaseEnv

            // Deterministic resonant micro-transient for tactile wood/glass click articulation
            if voice.transientGain > 0, voice.transientDuration > 0, localT < voice.transientDuration {
                let tNorm = localT / voice.transientDuration
                // Downward-swept micro-impulse with raised-cosine window
                let tFreq = voice.transientFreq * (1.0 - 0.28 * tNorm)
                transientPhase += twoPi * tFreq / sr
                let window = 0.5 * (1.0 - cos(twoPi * tNorm))
                let tDecay = exp(-tNorm * 2.4)
                sample += voice.transientGain * sin(transientPhase) * window * tDecay
            }

            buffer[idx] += sample
        }
    }

    private static func finalizePCM(_ raw: [Double]) -> [Float] {
        guard !raw.isEmpty else { return [] }
        var buffer = raw

        // Guarantee click-free boundaries with short cosine fade-in / fade-out
        let fadeInSamples = min(buffer.count / 4, max(8, Int((0.0012 * sampleRate).rounded())))
        let fadeOutSamples = min(buffer.count / 3, max(16, Int((0.0035 * sampleRate).rounded())))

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

        // Gentle peak ceiling normalization (never boosts quiet sounds, only prevents clipping)
        var peak = 0.0
        for s in buffer {
            let a = abs(s)
            if a > peak { peak = a }
        }
        let scale = (peak > targetPeakCeiling && peak > 0) ? (targetPeakCeiling / peak) : 1.0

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
