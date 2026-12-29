import Foundation
import Testing
@testable import MeMeetCore

@Suite("Acoustic Echo Canceller (PBFDAF + RES)")
struct AcousticEchoCancellerTests {

    private func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for s in samples { sum += Double(s) * Double(s) }
        return Float(sqrt(sum / Double(samples.count)))
    }

    private func makePseudoRandomBroadband(count: Int, seed: UInt64 = 0x1234_5678_9ABC_DEF0) -> [Float] {
        var state = seed
        var out = [Float](repeating: 0, count: count)
        var prev: Float = 0
        for i in 0..<count {
            // xorshift64*
            state ^= state >> 12
            state ^= state << 25
            state ^= state >> 27
            let u = Double((state &* 2685821657736338717) >> 11) / Double(1 << 53)
            let white = Float(u * 2.0 - 1.0)
            // Mild speech-like spectral tilt
            prev = 0.55 * prev + 0.45 * white
            out[i] = prev * 0.45
        }
        return out
    }

    private func simulateRoomEcho(far: [Float], delaySamples: Int) -> [Float] {
        var near = [Float](repeating: 0, count: far.count)
        let taps: [(Int, Float)] = [
            (delaySamples, 0.42),
            (delaySamples + 17, -0.18),
            (delaySamples + 53, 0.11),
            (delaySamples + 112, -0.06)
        ]
        for i in 0..<far.count {
            var acc: Float = 0
            for (d, g) in taps {
                if i >= d {
                    acc += g * far[i - d]
                }
            }
            near[i] = acc
        }
        return near
    }

    private func makeSpeechLikeSignal(count: Int, amplitude: Float = 0.28) -> [Float] {
        var out = [Float](repeating: 0, count: count)
        let sr: Float = 16_000
        for i in 0..<count {
            let t = Float(i) / sr
            let env = 0.55 + 0.45 * sinf(2 * .pi * 3.5 * t)
            let s = 0.50 * sinf(2 * .pi * 240 * t)
                + 0.32 * sinf(2 * .pi * 720 * t)
                + 0.18 * sinf(2 * .pi * 1550 * t)
            out[i] = amplitude * env * s
        }
        return out
    }

    @Test("Passes near-end speech through untouched when speakers are silent")
    func testSilentFarEndBypass() {
        let aec = AcousticEchoCanceller()
        let count = 128 * 20
        let near = makeSpeechLikeSignal(count: count)
        let far = [Float](repeating: 0, count: count)

        let out = aec.processSynchronized(near: near, far: far)
        #expect(out.count == count)

        var maxDiff: Float = 0
        for i in 0..<count {
            maxDiff = max(maxDiff, abs(out[i] - near[i]))
        }
        #expect(maxDiff < 1e-6)
    }

    @Test("Cancels delayed multi-path speaker echo by > 18 dB ERLE across 45 ms CoreAudio/room delay")
    func testDelayedMultipathEchoCancellation() {
        let aec = AcousticEchoCanceller()
        // 2.5 seconds at 16 kHz = 40,000 samples (exact multiple of 128 -> 312 * 128 = 39,936)
        let totalSamples = 312 * 128
        let far = makePseudoRandomBroadband(count: totalSamples)
        let nearEchoOnly = simulateRoomEcho(far: far, delaySamples: 720) // 45 ms bulk delay + reflections

        let cleaned = aec.processSynchronized(near: nearEchoOnly, far: far)
        #expect(cleaned.count == totalSamples)
        #expect(cleaned.allSatisfy { $0.isFinite && abs($0) <= 1.0 })

        // Measure ERLE on the converged final second (last 16,000 samples)
        let tailLen = 16_000
        let inputTail = Array(nearEchoOnly.suffix(tailLen))
        let outputTail = Array(cleaned.suffix(tailLen))
        let inRMS = rms(inputTail)
        let outRMS = rms(outputTail)
        let erleDb = 20.0 * log10f(max(inRMS, 1e-7) / max(outRMS, 1e-7))

        #expect(erleDb >= 18.0, "Expected ERLE >= 18 dB, got \(erleDb) dB (inRMS=\(inRMS), outRMS=\(outRMS))")
    }

    @Test("Preserves user voice during double-talk while suppressing ongoing loud speaker echo")
    func testDoubleTalkPreservesNearEndVoice() {
        let aec = AcousticEchoCanceller()
        let convergeSamples = 160 * 128 // 1.28 s echo-only convergence
        let talkSamples = 128 * 128     // 1.024 s user speaking over speakers
        let totalSamples = convergeSamples + talkSamples

        let far = makePseudoRandomBroadband(count: totalSamples, seed: 0xCAFE_BABE_1122_3344)
        let echo = simulateRoomEcho(far: far, delaySamples: 480) // 30 ms delay
        let userVoice = makeSpeechLikeSignal(count: talkSamples, amplitude: 0.30)

        var near = echo
        for i in 0..<talkSamples {
            near[convergeSamples + i] += userVoice[i]
        }

        let cleaned = aec.processSynchronized(near: near, far: far)
        #expect(cleaned.count == totalSamples)

        // Compare output during double-talk window against clean userVoice (skipping first 256 samples of OLA transition)
        let evalStart = convergeSamples + 256
        let evalEnd = totalSamples - 256
        let voiceSlice = Array(userVoice[256..<(talkSamples - 256)])
        let outSlice = Array(cleaned[evalStart..<evalEnd])
        let rawSlice = Array(near[evalStart..<evalEnd])

        let voiceRMS = rms(voiceSlice)
        let outRMS = rms(outSlice)

        // User voice energy must remain clearly audible (not wiped out by echo gate)
        #expect(outRMS >= voiceRMS * 0.45, "Near-end voice overly attenuated: outRMS=\(outRMS), voiceRMS=\(voiceRMS)")

        // Correlation between cleaned output and clean near-end voice should improve significantly over raw echo+voice mix
        func correlation(_ a: [Float], _ b: [Float]) -> Float {
            var dot: Double = 0
            var na: Double = 0
            var nb: Double = 0
            for i in 0..<min(a.count, b.count) {
                dot += Double(a[i]) * Double(b[i])
                na += Double(a[i]) * Double(a[i])
                nb += Double(b[i]) * Double(b[i])
            }
            return Float(dot / max(sqrt(na * nb), 1e-9))
        }

        // Check max correlation over small +/- 128-sample OLA latency offset
        let rawCorr = correlation(rawSlice, voiceSlice)
        var bestOutCorr: Float = -1
        for shift in [0, 64, 128] {
            if evalStart + shift + voiceSlice.count <= cleaned.count {
                let shifted = Array(cleaned[(evalStart + shift)..<(evalStart + shift + voiceSlice.count)])
                bestOutCorr = max(bestOutCorr, correlation(shifted, voiceSlice))
            }
        }
        #expect(bestOutCorr > rawCorr + 0.10, "Expected AEC output correlation (\(bestOutCorr)) to clearly exceed raw mix (\(rawCorr))")
        #expect(bestOutCorr >= 0.72, "Expected clean double-talk voice preservation >= 0.72, got \(bestOutCorr)")
    }

    @Test("Handles asynchronous chunk sizes (341-sample mic vs 512-sample system tap) without drift or NaN")
    func testAsyncChunkSizesAndReset() {
        let aec = AcousticEchoCanceller()
        let total = 32_000
        let far = makePseudoRandomBroadband(count: total, seed: 0xBEEF_0001)
        let near = simulateRoomEcho(far: far, delaySamples: 320)

        var farPos = 0
        var nearPos = 0
        var out: [Float] = []

        while nearPos < total {
            while farPos < min(total, nearPos + 512) {
                let end = min(total, farPos + 512)
                aec.feedFarEnd(Array(far[farPos..<end]))
                farPos = end
            }
            let end = min(total, nearPos + 341)
            out.append(contentsOf: aec.processNearEnd(Array(near[nearPos..<end])))
            nearPos = end
        }

        #expect(out.count > total - 256)
        #expect(out.allSatisfy { $0.isFinite && abs($0) <= 1.0 })

        let tailIn = rms(Array(near.suffix(8_000)))
        let tailOut = rms(Array(out.suffix(8_000)))
        let erleDb = 20.0 * log10f(max(tailIn, 1e-7) / max(tailOut, 1e-7))
        #expect(erleDb >= 15.0, "Expected async ERLE >= 15 dB, got \(erleDb) dB")

        // Reset cleanly restores silent bypass behavior
        aec.reset()
        let silentOut = aec.processSynchronized(
            near: makeSpeechLikeSignal(count: 512),
            far: [Float](repeating: 0, count: 512)
        )
        #expect(silentOut.count == 512)
    }

    @Test("Handles bursty 42.6ms system tap (682 samples) vs 21.3ms mic (341 samples) without phase-slip zero-holes")
    func testBurstyAsyncCadencePhaseLock() {
        let aec = AcousticEchoCanceller()
        let total = 36_000
        let far = makePseudoRandomBroadband(count: total, seed: 0xFEED_FACE_1234)
        let near = simulateRoomEcho(far: far, delaySamples: 640) // 40 ms delay

        var farPos = 0
        var nearPos = 0
        var out: [Float] = []

        // Simulate mic firing BEFORE the first tap burst and alternating 2x faster than system tap
        while nearPos < total {
            let nearEnd = min(total, nearPos + 341)
            out.append(contentsOf: aec.processNearEnd(Array(near[nearPos..<nearEnd])))
            nearPos = nearEnd

            if farPos < nearPos && farPos < total {
                let farEnd = min(total, farPos + 682)
                aec.feedFarEnd(Array(far[farPos..<farEnd]))
                farPos = farEnd
            }
        }

        #expect(out.count > total - 1024)
        #expect(out.allSatisfy { $0.isFinite && abs($0) <= 1.0 })

        let tailIn = rms(Array(near.suffix(8_000)))
        let tailOut = rms(Array(out.suffix(8_000)))
        let erleDb = 20.0 * log10f(max(tailIn, 1e-7) / max(tailOut, 1e-7))
        #expect(erleDb >= 18.0, "Expected bursty async ERLE >= 18 dB, got \(erleDb) dB")
    }

    @Test("LiveEchoCancellationMode Codable round-trip and non-empty labels")
    func testEchoCancellationModeEnum() throws {
        for mode in LiveEchoCancellationMode.allCases {
            let encoded = try JSONEncoder().encode(mode)
            let decoded = try JSONDecoder().decode(LiveEchoCancellationMode.self, from: encoded)
            #expect(decoded == mode)
            #expect(!mode.displayName.isEmpty)
        }
    }
}
