import Testing
import Foundation
@testable import MeMeetCore

// MARK: - Helpers

private func computeRMS(_ samples: [Float]) -> Float {
    guard !samples.isEmpty else { return 0 }
    var sumSq: Double = 0
    for s in samples {
        let d = Double(s)
        sumSq += d * d
    }
    return Float(sqrt(sumSq / Double(samples.count)))
}

private func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
    UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
}

private func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
    UInt32(data[offset])
        | (UInt32(data[offset + 1]) << 8)
        | (UInt32(data[offset + 2]) << 16)
        | (UInt32(data[offset + 3]) << 24)
}

private func generateSineWave(
    frequency: Double,
    sampleRate: Double = 16_000,
    sampleCount: Int,
    amplitude: Float = 0.25
) -> [Float] {
    guard sampleCount > 0 else { return [] }
    let angularStep = 2.0 * Double.pi * frequency / sampleRate
    return (0..<sampleCount).map { idx in
        amplitude * Float(sin(angularStep * Double(idx)))
    }
}

private func writeSyntheticDualChannelM4A(
    to url: URL,
    durationSec: Double = 1.0,
    sampleRate: Double = 16_000
) throws -> URL {
    let totalSamples = Int((durationSec * sampleRate).rounded())
    let meSamples = generateSineWave(frequency: 440.0, sampleRate: sampleRate, sampleCount: totalSamples, amplitude: 0.25)
    let remoteSamples = generateSineWave(frequency: 880.0, sampleRate: sampleRate, sampleCount: totalSamples, amplitude: 0.25)

    let writer = try MeetingAudioWriter(outputURL: url, sampleRate: sampleRate)
    let chunkSize = 1_600 // 100 ms chunks @ 16 kHz
    var offset = 0
    while offset < totalSamples {
        let end = min(offset + chunkSize, totalSamples)
        writer.append(channel: .me, samples: Array(meSamples[offset..<end]))
        writer.append(channel: .remote, samples: Array(remoteSamples[offset..<end]))
        offset = end
    }

    let finalizedURL = try #require(writer.finish(), "MeetingAudioWriter.finish() should return the finalized .m4a URL")
    // Verify repeated finish() is safely idempotent
    #expect(writer.finish() == finalizedURL)
    return finalizedURL
}

// MARK: - 1. EarconEngine Suite

@Suite("EarconEngine")
struct EarconEngineTests {

    @Test func allCuesSynthesizeCrispBoundedNonZeroSmoothPCM() {
        #expect(EarconEngine.sampleRate == 44_100)
        #expect(EarconEngine.defaultVolume == 0.35)
        #expect(!EarconCue.allCases.isEmpty)

        for cue in EarconCue.allCases {
            let pcm = EarconEngine.synthesizePCM(for: cue)
            #expect(!pcm.isEmpty, "Cue \(cue.rawValue) produced empty PCM")

            let durationSec = Double(pcm.count) / EarconEngine.sampleRate
            #expect(durationSec > 0.010, "Cue \(cue.rawValue) is unexpectedly short (\(durationSec)s)")
            #expect(durationSec < 0.120, "Cue \(cue.rawValue) exceeds crisp 120 ms ceiling (\(durationSec)s)")

            var maxAbs: Float = 0
            for sample in pcm {
                #expect(sample.isFinite, "Cue \(cue.rawValue) contains non-finite sample")
                let magnitude = abs(sample)
                if magnitude > maxAbs { maxAbs = magnitude }
            }
            #expect(maxAbs <= 0.96, "Cue \(cue.rawValue) peak \(maxAbs) exceeded 0.96 bound")

            let rms = computeRMS(pcm)
            #expect(rms > 0.001, "Cue \(cue.rawValue) has near-zero RMS (\(rms))")

            // Smooth zero endpoints prevent click/pop artifacts at buffer boundaries
            #expect(pcm.first == 0.0, "Cue \(cue.rawValue) start sample should be 0.0")
            #expect(pcm.last == 0.0, "Cue \(cue.rawValue) end sample should be 0.0")
            if pcm.count >= 4 {
                #expect(abs(pcm[1]) < 0.15, "Cue \(cue.rawValue) should fade in smoothly")
                #expect(abs(pcm[pcm.count - 2]) < 0.15, "Cue \(cue.rawValue) should fade out smoothly")
            }
        }
    }

    @Test func allCuesSynthesizeValidRIFFWaveHeaders() {
        for cue in EarconCue.allCases {
            let pcm = EarconEngine.synthesizePCM(for: cue)
            let wav = EarconEngine.synthesizeWAV(for: cue)

            let expectedDataBytes = pcm.count * 2
            let expectedTotalBytes = 44 + expectedDataBytes
            #expect(wav.count == expectedTotalBytes, "Cue \(cue.rawValue) WAV size mismatch")

            let riffTag = String(decoding: wav[0..<4], as: UTF8.self)
            let waveTag = String(decoding: wav[8..<12], as: UTF8.self)
            let fmtTag = String(decoding: wav[12..<16], as: UTF8.self)
            let dataTag = String(decoding: wav[36..<40], as: UTF8.self)

            #expect(riffTag == "RIFF")
            #expect(waveTag == "WAVE")
            #expect(fmtTag == "fmt ")
            #expect(dataTag == "data")

            #expect(readUInt32LE(wav, offset: 4) == UInt32(36 + expectedDataBytes))
            #expect(readUInt32LE(wav, offset: 16) == 16)     // PCM fmt chunk size
            #expect(readUInt16LE(wav, offset: 20) == 1)      // AudioFormat = 1 (PCM)
            #expect(readUInt16LE(wav, offset: 22) == 1)      // NumChannels = 1 (mono)
            #expect(readUInt32LE(wav, offset: 24) == 44_100) // SampleRate = 44.1 kHz
            #expect(readUInt32LE(wav, offset: 28) == 88_200) // ByteRate = 44100 * 1 * 2
            #expect(readUInt16LE(wav, offset: 32) == 2)      // BlockAlign = 1 * 2
            #expect(readUInt16LE(wav, offset: 34) == 16)     // BitsPerSample = 16
            #expect(readUInt32LE(wav, offset: 40) == UInt32(expectedDataBytes))
        }
    }

    @Test func disabledOrZeroVolumePlaybackAreSafeNoOpsAndCuesAreDistinct() throws {
        for cue in EarconCue.allCases {
            EarconEngine.shared.play(cue, enabled: false, volume: EarconEngine.defaultVolume)
            EarconEngine.shared.play(cue, enabled: true, volume: 0.0)
            EarconEngine.shared.play(cue, enabled: true, volume: -0.5)
            EarconEngine.shared.play(cue, enabled: true, volume: .nan)
        }

        let startPCM = EarconEngine.synthesizePCM(for: .dictationStart)
        let insertPCM = EarconEngine.synthesizePCM(for: .dictationInsert)
        let errorPCM = EarconEngine.synthesizePCM(for: .liveErrorOrCancel)

        #expect(startPCM != insertPCM)
        #expect(startPCM != errorPCM)
        #expect(insertPCM != errorPCM)

        let startWAV = EarconEngine.synthesizeWAV(for: .dictationStart)
        let insertWAV = EarconEngine.synthesizeWAV(for: .dictationInsert)
        let errorWAV = EarconEngine.synthesizeWAV(for: .liveErrorOrCancel)

        #expect(startWAV != insertWAV)
        #expect(startWAV != errorWAV)
        #expect(insertWAV != errorWAV)

        // Every EarconCue should map to a unique synthesized waveform and Codable round-trip cleanly
        let uniqueWAVs = Set(EarconCue.allCases.map { EarconEngine.synthesizeWAV(for: $0) })
        #expect(uniqueWAVs.count == EarconCue.allCases.count)

        let encoded = try JSONEncoder().encode(EarconCue.allCases)
        let decoded = try JSONDecoder().decode([EarconCue].self, from: encoded)
        #expect(decoded == EarconCue.allCases)
        for cue in EarconCue.allCases {
            #expect(cue.id == cue.rawValue)
        }
    }
}

// MARK: - 2. AudioDeviceManager & Capture Config Suite

@Suite("AudioDeviceManager & Capture Config")
struct AudioDeviceManagerAndCaptureConfigTests {

    @Test func listInputDevicesExecutesCleanlyAndExcludesMeMeetAggregates() {
        let devices = AudioDeviceManager.listInputDevices()

        var defaultCount = 0
        for device in devices {
            #expect(!device.uid.isEmpty)
            #expect(!device.name.isEmpty)

            let lowerUID = device.uid.lowercased()
            let lowerName = device.name.lowercased()
            #expect(!lowerUID.hasPrefix("com.servertdot.memeet.tap."))
            #expect(!lowerUID.contains("memeet.tap"))
            #expect(lowerName != "memeet tap aggregate")

            if device.isDefault {
                defaultCount += 1
            }
        }

        #expect(defaultCount <= 1)
        if let first = devices.first, defaultCount == 1 {
            #expect(first.isDefault)
        }

        #expect(AudioDeviceManager.deviceID(forUID: "") == nil)
        #expect(AudioDeviceManager.deviceID(forUID: "nonexistent-uid-\(UUID().uuidString)") == nil)

        if let first = devices.first {
            #expect(AudioDeviceManager.deviceID(forUID: first.uid) == first.id)
        }
    }

    @Test func listRunningAppsDeduplicatesByBundleIdAndPrioritizesMeetingApps() {
        let apps = AudioDeviceManager.listRunningAppsForAudioFilter()

        var seenBundleIds = Set<String>()
        var seenGenericApp = false
        let ownPID = getpid()

        for app in apps {
            #expect(app.id == app.bundleId)
            #expect(!app.bundleId.isEmpty)
            #expect(!app.name.isEmpty)
            #expect(app.pid != ownPID)
            #expect(!app.bundleId.lowercased().hasPrefix("com.servertdot.memeet"))
            #expect(seenBundleIds.insert(app.bundleId).inserted, "Duplicate bundleId found: \(app.bundleId)")

            if app.isLikelyMeetingApp {
                #expect(!seenGenericApp, "Likely meeting app \(app.bundleId) appeared after a generic app")
            } else {
                seenGenericApp = true
            }
        }
    }

    @Test func micCapturePreferredDeviceUIDIsThreadSafe() {
        let capture = MicCapture()
        #expect(capture.preferredDeviceUID == nil)

        capture.preferredDeviceUID = "BuiltInMicrophoneDevice"
        #expect(capture.preferredDeviceUID == "BuiltInMicrophoneDevice")
        capture.preferredDeviceUID = nil
        #expect(capture.preferredDeviceUID == nil)

        let candidates: [String?] = [
            nil,
            "BuiltInMicrophoneDevice",
            "USB-Mic-UID-01",
            "AirPods-Pro-UID-02",
            "Studio-Interface-UID-03"
        ]

        DispatchQueue.concurrentPerform(iterations: 400) { idx in
            let next = candidates[idx % candidates.count]
            capture.preferredDeviceUID = next
            let observed = capture.preferredDeviceUID
            #expect(observed == nil || candidates.contains(observed))
        }

        capture.preferredDeviceUID = nil
        #expect(capture.preferredDeviceUID == nil)
    }

    @Test func systemAudioTapTargetAppBundleIdsIsThreadSafe() {
        let tap = SystemAudioTap()
        #expect(tap.targetAppBundleIds.isEmpty)

        let initialSet: Set<String> = ["us.zoom.xos", "com.google.Chrome"]
        tap.targetAppBundleIds = initialSet
        #expect(tap.targetAppBundleIds == initialSet)

        let candidateSets: [Set<String>] = [
            [],
            ["us.zoom.xos"],
            ["com.google.Chrome", "com.tinyspeck.slackmacgap"],
            ["com.microsoft.teams2", "com.apple.FaceTime", "ru.keepcoder.Telegram"]
        ]

        DispatchQueue.concurrentPerform(iterations: 400) { idx in
            let next = candidateSets[idx % candidateSets.count]
            tap.targetAppBundleIds = next
            let observed = tap.targetAppBundleIds
            #expect(candidateSets.contains(observed))
        }

        tap.targetAppBundleIds = []
        #expect(tap.targetAppBundleIds.isEmpty)
    }
}

// MARK: - 3. MeetingAudioStore, Writer, Player & Auto-LID Suite

@Suite("MeetingAudioStore, Writer, Player & Auto-LID", .serialized)
struct MeetingAudioAndAutoLIDTests {

    @Test func audioURLCreatesDirectoryAndUsesExpectedFilename() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("memeet-audio-dir-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let url = MeetingAudioStore.audioURL(forMeetingId: 42, directory: tempDir)
        #expect(url.lastPathComponent == "meeting_42.m4a")
        #expect(url.deletingLastPathComponent().standardizedFileURL == tempDir.standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: tempDir.path))
    }

    @Test func dualChannelM4AWriterAndDecodePreserveDurationAndEnergy() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("memeet-audio-roundtrip-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let audioURL = MeetingAudioStore.audioURL(forMeetingId: 101, directory: tempDir)
        let finalizedURL = try writeSyntheticDualChannelM4A(to: audioURL, durationSec: 1.0, sampleRate: 16_000)
        #expect(finalizedURL == audioURL)
        #expect(FileManager.default.fileExists(atPath: audioURL.path))

        let attrs = try FileManager.default.attributesOfItem(atPath: audioURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        #expect(fileSize > 0, "Encoded .m4a file should be non-empty")

        let decoded = try MeetingAudioStore.decodeAudioFileTo16kMono(url: audioURL)
        // 1.0 s @ 16 kHz = 16,000 samples (allow AAC codec priming/padding tolerance, well below 32,000 double-speed bug)
        #expect(decoded.count >= 14_000 && decoded.count <= 20_000,
                "Expected ~16,000 decoded samples for 1.0s dual-channel mix, got \(decoded.count)")

        for sample in decoded {
            #expect(sample.isFinite)
        }

        let rms = computeRMS(decoded)
        #expect(rms > 0.05, "Decoded dual-channel 440Hz+880Hz mix should have strong non-zero RMS energy (got \(rms))")
    }

    @Test func meetingAudioPlayerLoadsSeeksChangesRateAndStopsCleanly() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("memeet-audio-player-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let audioURL = MeetingAudioStore.audioURL(forMeetingId: 202, directory: tempDir)
        _ = try writeSyntheticDualChannelM4A(to: audioURL, durationSec: 1.0, sampleRate: 16_000)

        let player = MeetingAudioPlayer()
        defer { player.stop() }

        let stateLock = NSLock()
        var lastCallbackState: (isPlaying: Bool, currentTime: Double, duration: Double)?
        player.onStateChanged = { isPlaying, currentTime, duration in
            stateLock.lock()
            lastCallbackState = (isPlaying, currentTime, duration)
            stateLock.unlock()
        }

        try player.load(url: audioURL)
        #expect(player.loadedURL == audioURL)
        #expect(!player.isPlaying)
        #expect(player.duration > 0.7, "Expected loaded 1.0s .m4a duration > 0.7s, got \(player.duration)")
        #expect(player.currentTime == 0)

        // Seek within bounds
        player.seek(to: 0.4)
        #expect(abs(player.currentTime - 0.4) < 0.05, "Expected currentTime near 0.4s after seek, got \(player.currentTime)")
        stateLock.lock()
        let seekCallback = lastCallbackState
        stateLock.unlock()
        #expect(seekCallback != nil)
        if let seekCallback {
            #expect(abs(seekCallback.currentTime - 0.4) < 0.05)
            #expect(seekCallback.duration > 0.7)
        }

        // Seek clamps out-of-range values
        player.seek(to: -2.0)
        #expect(player.currentTime == 0)
        player.seek(to: 999.0)
        #expect(player.currentTime <= player.duration + 0.001)

        // Playback rate update and clamping
        player.setRate(1.5)
        #expect(player.playbackRate == 1.5)
        player.setRate(5.0)
        #expect(player.playbackRate == 2.0)
        player.setRate(0.1)
        #expect(player.playbackRate == 0.5)
        player.setRate(1.5)
        #expect(player.playbackRate == 1.5)

        // Stop resets playback cleanly
        player.seek(to: 0.4)
        player.stop()
        #expect(!player.isPlaying)
        #expect(player.currentTime == 0)
    }

    @Test func resolveAutoLanguageReturnsDetectedOrFallsBackCleanly() {
        let supported = ["en", "ru", "uk"]
        let speechSamples = generateSineWave(frequency: 300.0, sampleRate: 16_000, sampleCount: 4_000, amplitude: 0.2)

        // 1. Returns detected supported language
        let detectedRu = MeetingRecorder.resolveAutoLanguage(
            samples: speechSamples,
            detector: { _ in "ru" },
            supportedLanguages: supported,
            fallback: "en"
        )
        #expect(detectedRu == "ru")

        // 2. Normalizes case & whitespace for supported languages
        let detectedUkTrimmed = MeetingRecorder.resolveAutoLanguage(
            samples: speechSamples,
            detector: { _ in "  UK \n" },
            supportedLanguages: supported,
            fallback: "en"
        )
        #expect(detectedUkTrimmed == "uk")

        // 3. Falls back cleanly when detector returns nil
        let nilDetected = MeetingRecorder.resolveAutoLanguage(
            samples: speechSamples,
            detector: { _ in nil },
            supportedLanguages: supported,
            fallback: "ru"
        )
        #expect(nilDetected == "ru")

        // 4. Falls back cleanly when detector returns an unsupported language
        let unsupportedDetected = MeetingRecorder.resolveAutoLanguage(
            samples: speechSamples,
            detector: { _ in "ja" },
            supportedLanguages: supported,
            fallback: "en"
        )
        #expect(unsupportedDetected == "en")

        // 5. Falls back cleanly when samples are empty without invoking detector
        var detectorCalled = false
        let emptySamples = MeetingRecorder.resolveAutoLanguage(
            samples: [],
            detector: { _ in
                detectorCalled = true
                return "uk"
            },
            supportedLanguages: supported,
            fallback: "en"
        )
        #expect(!detectorCalled)
        #expect(emptySamples == "en")

        // 6. Falls back to first supported language when fallback itself is unsupported
        let unsupportedFallback = MeetingRecorder.resolveAutoLanguage(
            samples: speechSamples,
            detector: { _ in "de" },
            supportedLanguages: supported,
            fallback: "fr"
        )
        #expect(unsupportedFallback == "en")
    }
}
