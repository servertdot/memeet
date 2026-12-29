#if canImport(XCTest)
import XCTest
import Foundation
@testable import MeMeetCore

final class MeMeetCoreTests: XCTestCase {
    func testDiffLearningExtractsCyrillicAndEnglishPairs() {
        let original = "Смотри, я использую приложение Гранула и с пещеркой нишен"
        let edited = "Смотри, я использую приложение Granola и speech recognition"

        let learned = DiffLearningEngine.analyzeEdit(original: original, edited: edited)

        XCTAssertTrue(learned.learnedTerms.contains("Granola"))
        XCTAssertTrue(learned.learnedTerms.contains("speech recognition"))
        XCTAssertTrue(learned.learnedPairs.contains(where: { $0.wrong == "Гранула" && $0.right == "Granola" }))
        XCTAssertTrue(learned.learnedPairs.contains(where: { $0.wrong == "с пещеркой нишен" && $0.right == "speech recognition" }))
    }

    func testDeterministicCorrectionPassRespectsUnicodeBoundaries() {
        let pairs = [
            CorrectionPair(wrongText: "Гранула", rightText: "Granola", confirmCount: 2, autoApply: true),
            CorrectionPair(wrongText: "с пещеркой нишен", rightText: "speech recognition", confirmCount: 1, autoApply: true),
            CorrectionPair(wrongText: "краунд", rightText: "Granola", confirmCount: 1, autoApply: true)
        ]

        let input = "Мне нравится Гранула, потому что с пещеркой нишен работает круто. А краунд учится."
        let out = DiffLearningEngine.applyCorrections(to: input, pairs: pairs)

        XCTAssertEqual(out.appliedCount, 3)
        XCTAssertEqual(out.text, "Мне нравится Granola, потому что speech recognition работает круто. А Granola учится.")
    }

    func testSQLitePersistenceAndAppScopedPriority() throws {
        let tmpPath = NSTemporaryDirectory() + "memeet-test-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: tmpPath) }

        let db = try MeMeetDatabase(path: tmpPath)
        try db.upsertTerm(phrase: "TinyASR", appBundleId: nil, source: .manual)
        try db.upsertTerm(phrase: "SwiftUI", appBundleId: "com.apple.dt.Xcode", source: .autoEdit)
        try db.upsertTerm(phrase: "Granola", appBundleId: "ru.keepcoder.Telegram", source: .autoEdit)

        let xcodeTerms = try db.fetchTerms(forAppBundleId: "com.apple.dt.Xcode")
        XCTAssertEqual(xcodeTerms.first?.phrase, "SwiftUI")
        XCTAssertTrue(xcodeTerms.contains(where: { $0.phrase == "TinyASR" }))
        XCTAssertFalse(xcodeTerms.contains(where: { $0.phrase == "Granola" }))

        let learned = try DiffLearningEngine.learnAndPersist(
            database: db,
            original: "Запусти Тини АСР в проекте",
            edited: "Запусти TinyASR в проекте",
            appBundleId: "com.apple.dt.Xcode",
            source: .transcriptEdit
        )
        XCTAssertFalse(learned.isEmpty)

        let corrections = try db.fetchCorrections(forAppBundleId: "com.apple.dt.Xcode", onlyAutoApply: true)
        XCTAssertTrue(corrections.contains(where: { $0.wrongText == "Тини АСР" && $0.rightText == "TinyASR" }))
    }

    func testTinyASREngineLoadsAndRunsSessionWithContextBiasing() throws {
        // Locate models in repo root
        let repoModels = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("models")
            .path

        let paths = ModelPaths(directory: repoModels)
        try XCTSkipUnless(paths.isReady, "Models not downloaded at \(repoModels)")

        XCTAssertEqual(TinyASREngine.libraryVersion, 10)
        let engine = try TinyASREngine(paths: paths)
        XCTAssertTrue(engine.languages.contains("ru"))
        XCTAssertTrue(engine.languages.contains("en"))
        XCTAssertGreaterThan(engine.gcdThreads, 0)

        let session = try engine.makeSession(language: "ru", beam: 4)
        session.setContextPhrases(["TinyASR", "Granola", "MeMeet", "speech recognition"], score: 1.45)

        // Feed 1 second of silence to verify end-to-end streaming + finish works cleanly with zero crashes
        let silence = [Float](repeating: 0, count: 16_000)
        _ = session.push(samples: silence)
        let finalUpdate = session.finish()
        XCTAssertEqual(finalUpdate.fullText, "")
    }

    func testHotkeyBindingFormattingAndRoundTrip() throws {
        let ptt = HotkeyBinding.defaultPushToTalk
        XCTAssertEqual(ptt.displayString, "Right ⌥")
        XCTAssertTrue(ptt.isModifierOnly)

        let tog = HotkeyBinding.defaultToggle
        XCTAssertEqual(tog.displayString, "⌥ Space")
        XCTAssertFalse(tog.isModifierOnly)
        XCTAssertEqual(tog.carbonModifiers, 2048)

        let encoded = try JSONEncoder().encode(tog)
        let decoded = try JSONDecoder().decode(HotkeyBinding.self, from: encoded)
        XCTAssertEqual(decoded, tog)
    }

    func testMeetingStorageSegmentsAndSpeakerRename() throws {
        let tmpPath = NSTemporaryDirectory() + "memeet-meetings-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: tmpPath) }

        let db = try MeMeetDatabase(path: tmpPath)
        let meeting = try db.insertMeeting(MeetingRecord(title: "Sync 18:00", language: "ru", contextHint: "Саша, TinyASR"))
        XCTAssertGreaterThan(meeting.id, 0)

        let s1 = try db.insertMeetingSegment(MeetingSegment(meetingId: meeting.id, channel: .me, startSec: 1.0, endSec: 4.0, rawText: "Привет!"))
        let s2 = try db.insertMeetingSegment(MeetingSegment(meetingId: meeting.id, channel: .remote, startSec: 4.5, endSec: 9.0, rawText: "Привет, тестируем Гранулу"))
        XCTAssertGreaterThan(s1.id, 0)
        XCTAssertGreaterThan(s2.id, 0)

        try db.updateMeetingSegmentEdit(id: s2.id, editedText: "Привет, тестируем Granola")
        try db.renameMeetingChannelSpeaker(meetingId: meeting.id, channel: .remote, newLabel: "Саша")
        try db.finishMeeting(id: meeting.id, endedAt: Date(), durationMs: 60_000)

        let fetched = try db.fetchMeetingSegments(meetingId: meeting.id)
        XCTAssertEqual(fetched.count, 2)
        XCTAssertEqual(fetched[1].speakerLabel, "Саша")
        XCTAssertEqual(fetched[1].displayText, "Привет, тестируем Granola")

        let meetings = try db.fetchMeetings(search: "Granola")
        XCTAssertEqual(meetings.count, 1)
        XCTAssertEqual(meetings[0].segmentCount, 2)

        try db.deleteMeeting(id: meeting.id)
        XCTAssertTrue(try db.fetchMeetingSegments(meetingId: meeting.id).isEmpty)
    }

    func testEchoDeduplicatorSuppressesSpeakerBleedOnly() {
        let dedup = EchoDeduplicator()
        dedup.recordRemote(text: "Да, отлично слышно, давай обсудим релиз завтра", startSec: 10.0, endSec: 14.0)

        // Bleed of remote speech picked up by mic 0.3s later -> suppressed
        XCTAssertTrue(dedup.isLikelyEchoOfRemote(text: "отлично слышно давай обсудим релиз завтра", startSec: 10.3, endSec: 14.2))
        // Different user reply at the same time -> kept
        XCTAssertFalse(dedup.isLikelyEchoOfRemote(text: "Супер, тогда я закрою задачу сегодня вечером", startSec: 14.5, endSec: 17.0))
        // Same phrase much later (user intentionally quoting) -> kept
        XCTAssertFalse(dedup.isLikelyEchoOfRemote(text: "отлично слышно давай обсудим релиз завтра", startSec: 30.0, endSec: 34.0))
    }

    func testLLMConfigRoundTripAndTimestampFormatting() throws {
        let cfg = LLMConfiguration(
            dictationMode: .cloudHybrid,
            meetingSummaryMode: .offlineLocal,
            localBaseURL: "http://127.0.0.1:11434/v1",
            localModel: "qwen2.5:7b",
            cloudProvider: .gemini,
            cloudBaseURL: CloudLLMProvider.gemini.defaultBaseURL,
            cloudModel: CloudLLMProvider.gemini.defaultModel
        )
        let data = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(LLMConfiguration.self, from: data)
        XCTAssertEqual(decoded, cfg)

        XCTAssertEqual(LLMService.formatTimestamp(5), "00:05")
        XCTAssertEqual(LLMService.formatTimestamp(125), "02:05")
        XCTAssertEqual(LLMService.formatTimestamp(3665), "1:01:05")
    }

    func testSpeakerDiarizerClusteringAndVoiceProfiles() throws {
        let prevLang = L10n.language
        L10n.language = .english
        defer { L10n.language = prevLang }

        // Synthetic orthogonal 256-dim speaker clusters for deterministic clustering + profile matching
        var spkA = [Float](repeating: 0, count: 256)
        spkA[0] = 0.95; spkA[1] = 0.31
        spkA = SpeakerEmbedder.l2Normalize(spkA)

        var spkA2 = [Float](repeating: 0, count: 256)
        spkA2[0] = 0.92; spkA2[1] = 0.39
        spkA2 = SpeakerEmbedder.l2Normalize(spkA2)

        var spkB = [Float](repeating: 0, count: 256)
        spkB[10] = 0.96; spkB[11] = 0.28
        spkB = SpeakerEmbedder.l2Normalize(spkB)

        let diarizer = SpeakerDiarizer()
        let a1 = diarizer.assignOnline(embedding: spkA, durationSec: 3.0, savedProfiles: [])
        let b1 = diarizer.assignOnline(embedding: spkB, durationSec: 3.0, savedProfiles: [])
        let a2 = diarizer.assignOnline(embedding: spkA2, durationSec: 2.5, savedProfiles: [])
        let shortInterjection = diarizer.assignOnline(embedding: nil, durationSec: 0.4, savedProfiles: [])

        XCTAssertEqual(a1.clusterId, a2.clusterId)
        XCTAssertNotEqual(a1.clusterId, b1.clusterId)
        XCTAssertEqual(shortInterjection.clusterId, a2.clusterId)

        // Save Speaker A as "Саша" in SQLite and verify automatic recognition in post-meeting refinement
        let tmpPath = NSTemporaryDirectory() + "memeet-profiles-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: tmpPath) }
        let db = try MeMeetDatabase(path: tmpPath)
        let profile = try db.upsertSpeakerProfile(name: "Саша", newEmbeddings: [spkA])
        XCTAssertEqual(profile.name, "Саша")

        let segs = [
            MeetingSegment(id: 1, meetingId: 1, channel: .remote, startSec: 1.0, endSec: 4.0, rawText: "Привет", embedding: spkA2),
            MeetingSegment(id: 2, meetingId: 1, channel: .remote, startSec: 5.0, endSec: 8.0, rawText: "Добрый день", embedding: spkB)
        ]
        let refined = diarizer.refinePostMeeting(segments: segs, savedProfiles: [profile])
        XCTAssertEqual(refined.count, 2)
        XCTAssertEqual(refined[0].label, "Саша")
        XCTAssertEqual(refined[0].profileId, profile.id)
        XCTAssertEqual(refined[1].label, "Speaker 1")
    }

    func testSpeakerDiarizerSuppressesShortNoiseClustersAndReconcilesUnnamedFragments() throws {
        let prevLang = L10n.language
        L10n.language = .russian
        defer { L10n.language = prevLang }

        func unitVec(_ entries: [(Int, Float)]) -> [Float] {
            var v = [Float](repeating: 0, count: 256)
            for (idx, val) in entries { v[idx] = val }
            return SpeakerEmbedder.l2Normalize(v)
        }

        let spkA = unitVec([(0, 1.0)])
        let spkB = unitVec([(10, 1.0)])
        // Split sub-cluster of A: cosine sim with spkA is ~0.58 (>= profileMatchThreshold 0.52),
        // but orthogonal noise keeps it apart from another sub-cluster at sim ~0.38.
        let spkASplit = unitVec([(0, 0.58), (20, 0.81)])
        // Short noisy utterance of A: cosine sim with spkA is 0.42 (below 0.48 postMergeThreshold, above 0.34 fragment threshold)
        let spkAShortNoisy = unitVec([(0, 0.42), (30, 0.91)])
        // Crosstalk short utterance (< 1.6s) with near-zero similarity to all speakers
        let crosstalk = unitVec([(40, 1.0)])
        // Genuine distinct 4-second third speaker
        let spkC = unitVec([(50, 1.0)])

        let profileA = SpeakerProfile(id: 1, name: "Алексей", centroid: spkA, sampleCount: 20)
        let diarizer = SpeakerDiarizer()

        // 1. refinePostMeeting should NOT spawn ghost speakers for short noisy clips and should merge split sub-clusters matching profileA
        let postSegs = [
            MeetingSegment(id: 1, meetingId: 1, channel: .remote, startSec: 1.0, endSec: 5.0, rawText: "Первая длинная", embedding: spkA),
            MeetingSegment(id: 2, meetingId: 1, channel: .remote, startSec: 6.0, endSec: 10.0, rawText: "Вторая длинная", embedding: spkA),
            MeetingSegment(id: 3, meetingId: 1, channel: .remote, startSec: 11.0, endSec: 11.8, rawText: "Да, ок", embedding: spkAShortNoisy),
            MeetingSegment(id: 4, meetingId: 1, channel: .remote, startSec: 12.0, endSec: 15.0, rawText: "Другой голос", embedding: spkASplit),
            MeetingSegment(id: 5, meetingId: 1, channel: .remote, startSec: 16.0, endSec: 17.2, rawText: "Ага", embedding: crosstalk),
            MeetingSegment(id: 6, meetingId: 1, channel: .remote, startSec: 20.0, endSec: 25.0, rawText: "Второй спикер", embedding: spkB)
        ]
        let refined = diarizer.refinePostMeeting(segments: postSegs, savedProfiles: [profileA])
        let refinedById = Dictionary(uniqueKeysWithValues: refined.map { ($0.segmentId, $0) })
        XCTAssertEqual(refinedById[1]?.profileId, 1)
        XCTAssertEqual(refinedById[3]?.profileId, 1, "Short noisy clip should absorb into Алексей instead of becoming a ghost speaker")
        XCTAssertEqual(refinedById[4]?.profileId, 1, "Second sub-cluster matching saved profile should also merge into profile_1")
        XCTAssertEqual(refinedById[5]?.profileId, 1, "Ultra-short crosstalk clip should inherit nearest speaker")
        XCTAssertEqual(refinedById[6]?.profileId, nil)
        XCTAssertEqual(refinedById[6]?.label, "Собеседник 1")

        // 2. reconcileUnnamedSegments preserves already-named segments, absorbs unnamed fragments, and renumbers remaining genuine speakers
        let existingMeetingSegs = [
            MeetingSegment(id: 10, meetingId: 2, channel: .remote, speakerClusterId: "profile_1", speakerProfileId: 1, speakerLabel: "Алексей", startSec: 1.0, endSec: 5.0, rawText: "Привет", embedding: spkA),
            MeetingSegment(id: 11, meetingId: 2, channel: .remote, speakerClusterId: "spk_1", speakerProfileId: nil, speakerLabel: "Собеседник 1", startSec: 6.0, endSec: 7.1, rawText: "Да, верно", embedding: spkAShortNoisy),
            MeetingSegment(id: 12, meetingId: 2, channel: .remote, speakerClusterId: "spk_2", speakerProfileId: nil, speakerLabel: "Собеседник 2", startSec: 8.0, endSec: 9.2, rawText: "Угу", embedding: crosstalk),
            MeetingSegment(id: 13, meetingId: 2, channel: .remote, speakerClusterId: "spk_6", speakerProfileId: nil, speakerLabel: "Собеседник 6", startSec: 20.0, endSec: 24.5, rawText: "Надо уточнить у Лизы", embedding: spkC)
        ]
        let reconciled = diarizer.reconcileUnnamedSegments(segments: existingMeetingSegs, savedProfiles: [profileA])
        let recById = Dictionary(uniqueKeysWithValues: reconciled.map { ($0.segmentId, $0) })

        XCTAssertNil(recById[10], "Already-named segment must not be overwritten")
        XCTAssertEqual(recById[11]?.clusterId, "profile_1")
        XCTAssertEqual(recById[11]?.label, "Алексей")
        XCTAssertEqual(recById[12]?.clusterId, "profile_1", "Ultra-short crosstalk fragment should inherit nearest named speaker")
        XCTAssertEqual(recById[13]?.clusterId, "spk_1", "Genuine 4.5s distinct unnamed speaker stays distinct and is cleanly renumbered to Собеседник 1")
        XCTAssertEqual(recById[13]?.label, "Собеседник 1")
    }

    func testCoreMLWeSpeakerEmbedderRunsOnTwoDistinctSynthesizedSignals() throws {
        let repoModels = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("models")
            .path

        let paths = ModelPaths(directory: repoModels)
        try XCTSkipUnless(paths.hasDiarizationModels, "CoreML diarization models not downloaded")

        guard let embedder = SpeakerEmbedder(paths: paths) else {
            XCTFail("Failed to initialize SpeakerEmbedder")
            return
        }

        // Generate two distinct harmonic voice-like waveforms (low fundamental ~115Hz vs high ~245Hz)
        func makeVoiceLikeSignal(f0: Float, phaseOffset: Float, durationSec: Double) -> [Float] {
            let n = Int(durationSec * 16_000)
            var out = [Float](repeating: 0, count: n)
            for i in 0..<n {
                let t = Float(i) / 16_000.0
                let env: Float = 0.25 * (0.7 + 0.3 * sin(2 * .pi * 3.0 * t))
                let s = sin(2 * .pi * f0 * t + phaseOffset)
                    + 0.5 * sin(2 * .pi * f0 * 2.0 * t)
                    + 0.25 * sin(2 * .pi * f0 * 3.0 * t)
                out[i] = env * s
            }
            return out
        }

        let clipA1 = makeVoiceLikeSignal(f0: 115, phaseOffset: 0.0, durationSec: 2.0)
        let clipA2 = makeVoiceLikeSignal(f0: 118, phaseOffset: 0.7, durationSec: 2.0)
        let clipB = makeVoiceLikeSignal(f0: 255, phaseOffset: 0.3, durationSec: 2.0)

        guard let embA1 = embedder.extractEmbedding(samples: clipA1),
              let embA2 = embedder.extractEmbedding(samples: clipA2),
              let embB = embedder.extractEmbedding(samples: clipB) else {
            XCTFail("CoreML SpeakerEmbedder returned nil embedding")
            return
        }

        XCTAssertEqual(embA1.count, 256)
        XCTAssertEqual(embB.count, 256)

        let simSame = SpeakerEmbedder.cosineSimilarity(embA1, embA2)
        let simDiff = SpeakerEmbedder.cosineSimilarity(embA1, embB)
        XCTAssertGreaterThan(simSame, simDiff, "Expected same-pitch voice similarity (\(simSame)) > different-pitch (\(simDiff))")
    }

    func testCoreMLWeSpeakerDurationInvarianceOnRealMacOSVoices() throws {
        let repoModels = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("models")
            .path
        let paths = ModelPaths(directory: repoModels)
        try XCTSkipUnless(paths.hasDiarizationModels, "CoreML diarization models not downloaded")
        guard let embedder = SpeakerEmbedder(paths: paths) else {
            XCTFail("Failed to load SpeakerEmbedder")
            return
        }

        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("memeet-voice-cal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        func synth16k(voice: String, text: String, name: String) throws -> [Float] {
            let aiff = tmp.appendingPathComponent("\(name).aiff")
            let wav = tmp.appendingPathComponent("\(name).wav")
            let say = Process()
            say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            say.arguments = ["-v", voice, "-o", aiff.path, text]
            try say.run(); say.waitUntilExit()
            guard say.terminationStatus == 0 else { throw NSError(domain: "say", code: Int(say.terminationStatus)) }

            let conv = Process()
            conv.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
            conv.arguments = ["-f", "WAVE", "-d", "LEF32@16000", "-c", "1", aiff.path, wav.path]
            try conv.run(); conv.waitUntilExit()
            guard conv.terminationStatus == 0 else { throw NSError(domain: "afconvert", code: Int(conv.terminationStatus)) }

            let data = try Data(contentsOf: wav)
            // Parse WAV 'data' chunk offset safely
            var offset = 12
            while offset + 8 <= data.count {
                let id = String(bytes: data[offset..<(offset + 4)], encoding: .ascii) ?? ""
                let size = Int(data.subdata(in: (offset + 4)..<(offset + 8)).withUnsafeBytes { $0.load(as: UInt32.self) })
                if id == "data" {
                    let start = offset + 8
                    let end = min(data.count, start + size)
                    let count = (end - start) / 4
                    return data[start..<end].withUnsafeBytes { Array($0.bindMemory(to: Float.self).prefix(count)) }
                }
                offset += 8 + size + (size % 2)
            }
            return []
        }

        // Voice A short (~1.5s) vs Voice A long (~6.5s) vs Voice B short (~1.5s) vs Voice B long (~6.5s)
        guard let aShort = try? synth16k(voice: "Samantha", text: "Hello there, testing short clip.", name: "a_short"),
              let aLong = try? synth16k(voice: "Samantha", text: "Hello there, today we are testing speaker diarization with a much longer sentence to verify that clip length does not change the voice embedding at all.", name: "a_long"),
              let bShort = try? synth16k(voice: "Daniel", text: "Good evening, testing another voice.", name: "b_short"),
              let bLong = try? synth16k(voice: "Daniel", text: "Good evening everyone, I am speaking a much longer paragraph right now so we can compare my voiceprint across both short and long turns cleanly.", name: "b_long"),
              !aShort.isEmpty, !bShort.isEmpty else {
            throw XCTSkip("macOS voices Samantha/Daniel not installed")
        }

        let eAS = try XCTUnwrap(embedder.extractEmbedding(samples: aShort))
        let eAL = try XCTUnwrap(embedder.extractEmbedding(samples: aLong))
        let eBS = try XCTUnwrap(embedder.extractEmbedding(samples: bShort))
        let eBL = try XCTUnwrap(embedder.extractEmbedding(samples: bLong))

        let simAA = SpeakerEmbedder.cosineSimilarity(eAS, eAL)
        let simBB = SpeakerEmbedder.cosineSimilarity(eBS, eBL)
        let simAB1 = SpeakerEmbedder.cosineSimilarity(eAS, eBS)
        let simAB2 = SpeakerEmbedder.cosineSimilarity(eAL, eBL)
        print(String(format: "CALIBRATION: AA=%.3f BB=%.3f AB_short=%.3f AB_long=%.3f", simAA, simBB, simAB1, simAB2))

        XCTAssertGreaterThan(simAA, 0.50, "Same speaker short vs long should be high (got \(simAA))")
        XCTAssertGreaterThan(simBB, 0.50, "Same speaker short vs long should be high (got \(simBB))")
        XCTAssertLessThan(simAB1, simAA - 0.15, "Different speakers should separate clearly (AB=\(simAB1) vs AA=\(simAA))")
        XCTAssertLessThan(simAB2, simBB - 0.15, "Different speakers should separate clearly (AB=\(simAB2) vs BB=\(simBB))")
    }

    func testOpenRouterReasoningAndErrorResponseParsing() throws {
        // 1. Reasoning model with <think> block inside content
        let thinkJSON = Data("""
        {"choices":[{"finish_reason":"stop","message":{"content":"<think>Let me reply OK.</think>\\nOK"}}]}
        """.utf8)
        XCTAssertEqual(try LLMService.parseOpenAICompatibleResponse(data: thinkJSON), "OK")

        // 2. OpenRouter reasoning-only truncation during connection ping -> succeeds with fallback
        let reasoningPingJSON = Data("""
        {"choices":[{"finish_reason":"length","message":{"content":"","reasoning":"User said Ping, I should say OK..."}}]}
        """.utf8)
        XCTAssertEqual(
            try LLMService.parseOpenAICompatibleResponse(data: reasoningPingJSON, allowReasoningFallback: true),
            "OK (reasoning)"
        )
        XCTAssertThrowsError(try LLMService.parseOpenAICompatibleResponse(data: reasoningPingJSON, allowReasoningFallback: false))

        // 3. OpenRouter HTTP 200 embedded error object
        let embeddedErrJSON = Data("""
        {"error":{"message":"Provider returned error: insufficient credits","code":402}}
        """.utf8)
        XCTAssertThrowsError(try LLMService.parseOpenAICompatibleResponse(data: embeddedErrJSON)) { err in
            XCTAssertTrue(err.localizedDescription.contains("insufficient credits"))
        }
    }

    func testMeetingChatPersistenceInSQLite() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("memeet-chat-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let db = try MeMeetDatabase(path: tmp.path)
        let meeting = try db.insertMeeting(MeetingRecord(title: "Sync", language: "ru"))
        let thread = try db.createChatThread(meetingId: meeting.id, title: "New Chat")
        try db.updateChatThreadTitle(id: thread.id, title: "Какие задачи?")

        _ = try db.insertChatMessage(MeetingChatMessage(meetingId: meeting.id, threadId: thread.id, role: .user, text: "Какие задачи?"))
        _ = try db.insertChatMessage(MeetingChatMessage(meetingId: meeting.id, threadId: thread.id, role: .assistant, text: "- Проверить AirPods"))

        let threads = try db.fetchChatThreads(meetingId: meeting.id)
        XCTAssertEqual(threads.count, 1)
        XCTAssertEqual(threads[0].title, "Какие задачи?")

        let msgs = try db.fetchChatMessages(threadId: thread.id)
        XCTAssertEqual(msgs.count, 2)
        XCTAssertEqual(msgs[0].role, .user)
        XCTAssertEqual(msgs[1].role, .assistant)
    }

    func testRightCommandSpaceMatchesOnlyRightCommandNotLeftCommand() throws {
        let rightCmdSpace = HotkeyBinding(
            keyCode: 49,
            modifierFlagsRaw: 1 << 20,
            isModifierOnly: false,
            requiredDeviceModifierMask: HotkeyBinding.rightCommandMask
        )
        XCTAssertEqual(rightCmdSpace.displayString, "Right ⌘ Space")

        XCTAssertTrue(rightCmdSpace.matchesCombo(
            keyCode: 49,
            modifierFlagsRaw: 1 << 20,
            deviceFlagsRaw: HotkeyBinding.rightCommandMask
        ))
        XCTAssertFalse(rightCmdSpace.matchesCombo(
            keyCode: 49,
            modifierFlagsRaw: 1 << 20,
            deviceFlagsRaw: HotkeyBinding.leftCommandMask
        ))
        XCTAssertFalse(rightCmdSpace.matchesCombo(
            keyCode: 49,
            modifierFlagsRaw: 0,
            deviceFlagsRaw: 0
        ))

        let encoded = try JSONEncoder().encode(rightCmdSpace)
        let decoded = try JSONDecoder().decode(HotkeyBinding.self, from: encoded)
        XCTAssertEqual(decoded, rightCmdSpace)
    }

    func testLocalizationDefaultAndLanguageSwitching() {
        let prevLang = L10n.language
        let hadStored = UserDefaults.standard.object(forKey: L10n.userDefaultsKey)
        defer {
            L10n.language = prevLang
            if hadStored == nil {
                UserDefaults.standard.removeObject(forKey: L10n.userDefaultsKey)
            }
        }

        XCTAssertEqual(AppLanguage.allCases, [.english, .russian])
        XCTAssertEqual(AppLanguage.english.displayName, "English")
        XCTAssertEqual(AppLanguage.russian.displayName, "Русский")
        XCTAssertEqual(AppLanguage.english.locale.identifier, "en_US")
        XCTAssertEqual(AppLanguage.russian.locale.identifier, "ru_RU")

        L10n.language = .english
        XCTAssertEqual(L10n.tr("Hello", ru: "Привет"), "Hello")
        XCTAssertEqual(MeetingChannel.me.defaultSpeakerLabel, "Me")
        XCTAssertEqual(MeetingChannel.remote.defaultSpeakerLabel, "Speaker")
        XCTAssertEqual(LanguageMode.auto.displayName, "Auto (RU/EN)")
        XCTAssertEqual(TermSource.manual.badgeLabel, "Manual")
        XCTAssertEqual(LLMProcessingMode.off.displayName, "Off (tinyasr only)")
        XCTAssertEqual(UserDefaults.standard.string(forKey: L10n.userDefaultsKey), "en")

        let diarizerEN = SpeakerDiarizer()
        let firstEN = diarizerEN.assignOnline(embedding: nil, durationSec: 2.0, savedProfiles: [])
        XCTAssertEqual(firstEN.label, "Speaker 1")

        L10n.language = .russian
        XCTAssertEqual(L10n.tr("Hello", ru: "Привет"), "Привет")
        XCTAssertEqual(MeetingChannel.me.defaultSpeakerLabel, "Я")
        XCTAssertEqual(MeetingChannel.remote.defaultSpeakerLabel, "Собеседник")
        XCTAssertEqual(LanguageMode.auto.displayName, "Авто (RU/EN)")
        XCTAssertEqual(TermSource.manual.badgeLabel, "Вручную")
        XCTAssertEqual(LLMProcessingMode.off.displayName, "Выключено (только tinyasr)")
        XCTAssertEqual(UserDefaults.standard.string(forKey: L10n.userDefaultsKey), "ru")

        let diarizerRU = SpeakerDiarizer()
        let firstRU = diarizerRU.assignOnline(embedding: nil, durationSec: 2.0, savedProfiles: [])
        XCTAssertEqual(firstRU.label, "Собеседник 1")
    }

    func testVoiceCommandHotkeyAndLegacyLLMConfigDecoding() throws {
        let cmd = HotkeyBinding.defaultVoiceCommand
        XCTAssertEqual(cmd.displayString, "⌥ ⇧ Space")
        XCTAssertFalse(cmd.isModifierOnly)

        // Legacy JSON stored before voiceCommandMode existed should decode cleanly and inherit meetingSummaryMode
        let legacyJSON = Data("""
        {
            "dictationMode": "off",
            "meetingSummaryMode": "cloud_hybrid",
            "localBaseURL": "http://127.0.0.1:11434/v1",
            "localModel": "qwen2.5:7b",
            "cloudProvider": "openai",
            "cloudBaseURL": "https://api.openai.com/v1",
            "cloudModel": "gpt-4o-mini"
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(LLMConfiguration.self, from: legacyJSON)
        XCTAssertEqual(decoded.voiceCommandMode, .cloudHybrid)
        XCTAssertTrue(decoded.voiceCommandUseMeetings)
    }

    func testMeetingContextRetrieverIntentTemporalSpeakerAndDirective() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("memeet-retriever-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let db = try MeMeetDatabase(path: tmp.path)
        let now = Date()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        let lastWeek = Calendar.current.date(byAdding: .day, value: -6, to: now)!

        let mToday = try db.insertMeeting(MeetingRecord(
            title: "Design Sync",
            startedAt: now,
            language: "ru",
            summaryMarkdown: "Обсудили новый цвет HUD и анимацию волн."
        ))
        _ = try db.insertMeetingSegment(MeetingSegment(
            meetingId: mToday.id,
            channel: .remote,
            speakerLabel: "Катя",
            startSec: 12,
            endSec: 20,
            rawText: "Давайте сделаем синий акцент для голосовых команд."
        ))

        let mYesterday = try db.insertMeeting(MeetingRecord(
            title: "Backend API Sync",
            startedAt: yesterday,
            language: "ru",
            summaryMarkdown: "Решили перенести релиз API v2 на четверг."
        ))
        _ = try db.insertMeetingSegment(MeetingSegment(
            meetingId: mYesterday.id,
            channel: .remote,
            speakerLabel: "Саша",
            startSec: 30,
            endSec: 45,
            rawText: "Релиз API v2 точно сдвигаем на четверг, чтобы успеть прогнать тесты."
        ))

        let mOld = try db.insertMeeting(MeetingRecord(
            title: "Hiring Kickoff",
            startedAt: lastWeek,
            language: "en",
            summaryMarkdown: "Agreed to open two Swift engineer roles."
        ))
        _ = try db.insertMeetingSegment(MeetingSegment(
            meetingId: mOld.id,
            channel: .remote,
            speakerLabel: "Alex",
            startSec: 5,
            endSec: 15,
            rawText: "We need two Swift engineers for the macOS app."
        ))

        // 1. Intent detection: pure rewrite should NOT preload meetings; speaker / call cues SHOULD
        XCTAssertFalse(MeetingContextRetriever.shouldPreloadMeetings(
            command: "Перепиши вежливо на английском",
            knownSpeakers: ["Саша", "Катя", "Alex"],
            recentMeetingTitles: ["Design Sync", "Backend API Sync"]
        ))
        XCTAssertTrue(MeetingContextRetriever.shouldPreloadMeetings(
            command: "Ответь по вчерашнему созвону с Сашей",
            knownSpeakers: ["Саша", "Катя"],
            recentMeetingTitles: ["Design Sync", "Backend API Sync"]
        ))
        XCTAssertTrue(MeetingContextRetriever.shouldPreloadMeetings(
            command: "Напиши Саше про API",
            knownSpeakers: ["Саша", "Катя"],
            recentMeetingTitles: ["Design Sync"]
        ))

        // 2. Temporal + speaker + topic retrieval ranks yesterday's Backend API Sync #1
        let results = MeetingContextRetriever.retrieve(
            query: "Ответь, что мы вчера решили по релизу API с Сашей",
            database: db,
            referenceDate: now
        )
        XCTAssertEqual(results.first?.meetingId, mYesterday.id)
        XCTAssertTrue(results.first?.excerpts.contains(where: { $0.contains("четверг") }) == true)

        // 3. Catalog + prompt formatting + on-demand FETCH_MEETING directive parsing
        let catalog = MeetingContextRetriever.recentCatalog(database: db, limit: 8, referenceDate: now)
        XCTAssertEqual(catalog.count, 3)

        let promptBlock = MeetingContextRetriever.formatForPrompt(contexts: Array(results.prefix(1)), catalog: catalog, referenceDate: now)
        XCTAssertTrue(promptBlock.contains("Backend API Sync"))
        XCTAssertTrue(promptBlock.contains("Hiring Kickoff"))

        XCTAssertEqual(MeetingContextRetriever.parseFetchMeetingDirective(from: "[[FETCH_MEETING: 42]]"), 42)
        XCTAssertNil(MeetingContextRetriever.parseFetchMeetingDirective(from: "Обычный текст ответа"))

        // 4. Reply command inspecting selected message for meeting/speaker cues
        XCTAssertTrue(MeetingContextRetriever.shouldPreloadMeetings(
            command: "Ответь ему коротко",
            selectedText: "Привет! Что вы вчера решили по API?",
            knownSpeakers: ["Саша", "Катя"],
            recentMeetingTitles: ["Backend API Sync"]
        ))
    }

    func testDisableThinkingPayloadsForFastVoiceCommands() {
        let sys = [SystemPromptBlock(text: "System")]
        let turns = [(role: "user", content: "Rewrite this")]

        // OpenRouter default disable -> reasoning.enabled = false
        let orDisable = LLMService.buildOpenAICompatiblePayload(
            baseURL: "https://openrouter.ai/api/v1",
            model: "deepseek/deepseek-v4.1-flash",
            isLocal: false,
            systemBlocks: sys,
            turns: turns,
            temperature: 0.25,
            maxTokens: 1024,
            disableThinking: true,
            thinkingStrategy: .disable
        )
        let orReasoning = orDisable["reasoning"] as? [String: Any]
        XCTAssertEqual(orReasoning?["enabled"] as? Bool, false)

        // OpenRouter fallback -> reasoning.effort = "minimal"
        let orMinimal = LLMService.buildOpenAICompatiblePayload(
            baseURL: "https://openrouter.ai/api/v1",
            model: "deepseek/deepseek-r1",
            isLocal: false,
            systemBlocks: sys,
            turns: turns,
            temperature: 0.25,
            maxTokens: 1024,
            disableThinking: true,
            thinkingStrategy: .minimal
        )
        let orMinReasoning = orMinimal["reasoning"] as? [String: Any]
        XCTAssertEqual(orMinReasoning?["effort"] as? String, "minimal")

        // Local Ollama -> think = false
        let ollamaPayload = LLMService.buildOpenAICompatiblePayload(
            baseURL: "http://127.0.0.1:11434/v1",
            model: "qwen3:8b",
            isLocal: true,
            systemBlocks: sys,
            turns: turns,
            temperature: 0.25,
            maxTokens: 1024,
            disableThinking: true
        )
        XCTAssertEqual(ollamaPayload["think"] as? Bool, false)

        // Gemini -> generationConfig.thinkingConfig.thinkingBudget = 0
        let geminiPayload = LLMService.buildGeminiPayload(
            systemBlocks: sys,
            turns: turns,
            temperature: 0.25,
            maxTokens: 1024,
            disableThinking: true
        )
        let genCfg = geminiPayload["generationConfig"] as? [String: Any]
        let thinkingCfg = genCfg?["thinkingConfig"] as? [String: Any]
        XCTAssertEqual(thinkingCfg?["thinkingBudget"] as? Int, 0)
    }

    func testVoiceActionDirectiveParsingAndURLValidation() throws {
        // 1. Medium-risk built-in action (create_reminder)
        let remResp = """
        [[ACTION]]
        {"tool": "create_reminder", "args": {"title": "Проверить деплой", "due_iso": "2026-12-29T11:00"}, "summary": "Создать напоминание на завтра 11:00"}
        [[/ACTION]]
        """
        let remPlan = try XCTUnwrap(VoiceActionEngine.parseActionDirective(from: remResp, commandText: "поставь напоминание"))
        XCTAssertEqual(remPlan.tool, "create_reminder")
        XCTAssertEqual(remPlan.risk, .medium)
        XCTAssertEqual(remPlan.summary, "Создать напоминание на завтра 11:00")
        XCTAssertTrue(remPlan.argumentPreviews.contains(where: { $0.key == "title" && $0.value == "Проверить деплой" }))

        // 2. Low-risk built-in action (open_app)
        let openResp = """
        [[ACTION]]
        {"tool": "open_app", "args": {"name": "Safari"}, "summary": "Открыть Safari"}
        [[/ACTION]]
        """
        let openPlan = try XCTUnwrap(VoiceActionEngine.parseActionDirective(from: openResp, commandText: "открой сафари"))
        XCTAssertEqual(openPlan.risk, .low)

        // 3. MCP tool with markdown fence tolerance
        let mcpResp = """
        [[ACTION]]
        ```json
        {"tool": "mcp::kaiten::create_card", "args": {"board_id": 42, "title": "Fix HUD"}, "summary": "Создать карточку Fix HUD"}
        ```
        [[/ACTION]]
        """
        let mcpPlan = try XCTUnwrap(VoiceActionEngine.parseActionDirective(from: mcpResp, commandText: "создай карточку"))
        XCTAssertEqual(mcpPlan.tool, "mcp::kaiten::create_card")
        XCTAssertEqual(mcpPlan.risk, .medium)
        XCTAssertTrue(mcpPlan.displayBadge.contains("kaiten"))

        // 4. Plain text or unknown tool returns nil
        XCTAssertNil(VoiceActionEngine.parseActionDirective(from: "Just a rewritten sentence.", commandText: "rewrite"))
        XCTAssertNil(VoiceActionEngine.parseActionDirective(
            from: "[[ACTION]]{\"tool\":\"rm_rf\",\"args\":{}}[[/ACTION]]",
            commandText: "hack"
        ))

        // 5. URL safety validation
        XCTAssertEqual(VoiceActionEngine.validatedWebURL(from: "https://github.com")?.absoluteString, "https://github.com")
        XCTAssertEqual(VoiceActionEngine.validatedWebURL(from: "github.com")?.absoluteString, "https://github.com")
        XCTAssertNotNil(VoiceActionEngine.validatedWebURL(from: "mailto:test@example.com"))
        XCTAssertNil(VoiceActionEngine.validatedWebURL(from: "file:///etc/passwd"))
        XCTAssertNil(VoiceActionEngine.validatedWebURL(from: "javascript:alert(1)"))

        // 6. ISO date parsing
        let dt = try XCTUnwrap(VoiceActionEngine.parseISOComponents("2026-12-29T11:30"))
        XCTAssertEqual(dt.year, 2026)
        XCTAssertEqual(dt.month, 12)
        XCTAssertEqual(dt.day, 29)
        XCTAssertEqual(dt.hour, 11)
        XCTAssertEqual(dt.minute, 30)
    }

    func testMCPClientEndToEndStdioDiscoveryAndToolCall() async throws {
        let pyScript = """
        import sys, json
        for line in sys.stdin:
            line = line.strip()
            if not line: continue
            msg = json.loads(line)
            mid = msg.get("id")
            method = msg.get("method")
            if method == "initialize":
                res = {"protocolVersion": "2024-11-05", "capabilities": {}, "serverInfo": {"name": "mock", "version": "1.0"}}
                sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": mid, "result": res}) + "\\n")
                sys.stdout.flush()
            elif method == "tools/list":
                res = {"tools": [{"name": "echo_task", "description": "Echoes task title", "inputSchema": {"type": "object", "properties": {"title": {"type": "string"}}, "required": ["title"]}}]}
                sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": mid, "result": res}) + "\\n")
                sys.stdout.flush()
            elif method == "tools/call":
                title = msg["params"]["arguments"].get("title", "")
                res = {"content": [{"type": "text", "text": f"Created: {title}"}]}
                sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": mid, "result": res}) + "\\n")
                sys.stdout.flush()
        """
        let server = MCPServerConfig(
            id: "mock",
            name: "MockMCP",
            command: "/usr/bin/python3",
            arguments: ["-u", "-c", pyScript]
        )

        let tools = try await MCPClient.discoverTools(server: server, timeoutSeconds: 8)
        XCTAssertEqual(tools.count, 1)
        XCTAssertEqual(tools[0].qualifiedName, "mcp::mock::echo_task")
        XCTAssertTrue(tools[0].inputSchemaSummary.contains("title*:string"))

        let output = try await MCPClient.callTool(
            server: server,
            toolName: "echo_task",
            argumentsData: Data(#"{"title":"Ship Step 3"}"#.utf8),
            timeoutSeconds: 8
        )
        XCTAssertEqual(output, "Created: Ship Step 3")
    }

    func testCoreMLSemanticEmbedderRouterAndHybridMeetingSearch() throws {
        let repoModels = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("models")
            .path

        let paths = ModelPaths(directory: repoModels)
        try XCTSkipUnless(paths.hasSemanticModels, "CoreML semantic models not present at \(repoModels)")

        let modelPath = try XCTUnwrap(paths.semanticModelPath)
        let tokenizerPath = try XCTUnwrap(paths.semanticTokenizerPath)
        let embedder = try SemanticEmbedder(modelPath: modelPath, tokenizerPath: tokenizerPath)

        // 1. Cross-lingual RU <-> EN semantic similarity on Apple Neural Engine
        let qFocus = try XCTUnwrap(embedder.embedQuery("включи фокус"))
        let pFocus = try XCTUnwrap(embedder.embedPassage("Focus"))
        let pWeather = try XCTUnwrap(embedder.embedPassage("погода в Москве"))
        XCTAssertEqual(qFocus.count, 384)
        let simFocus = SemanticEmbedder.cosineSimilarity(qFocus, pFocus)
        let simWeather = SemanticEmbedder.cosineSimilarity(qFocus, pWeather)
        XCTAssertGreaterThan(simFocus, simWeather + 0.04, "Expected Focus (\(simFocus)) > Weather (\(simWeather))")

        // 2. Fast offline action router (Shortcuts + Open App + Mute, blocking complex LLM tasks)
        let router = LocalIntentRouter(embedder: embedder)
        router.warmUp()

        let shortcutMatch = router.matchFastLocalAction(command: "включи фокус", shortcuts: ["Focus", "Перерыв", "Open clock"])
        XCTAssertEqual(shortcutMatch?.plan.tool, "run_shortcut")
        XCTAssertTrue(shortcutMatch?.plan.argumentPreviews.contains(where: { $0.key == "name" && $0.value == "Focus" }) == true)

        let appMatch = router.matchFastLocalAction(command: "открой телеграм", shortcuts: ["Focus"])
        XCTAssertEqual(appMatch?.plan.tool, "open_app")
        XCTAssertTrue(appMatch?.plan.argumentPreviews.contains(where: { $0.key == "name" && $0.value == "Telegram" }) == true)

        let muteMatch = router.matchFastLocalAction(command: "выключи звук", shortcuts: ["Focus"])
        XCTAssertEqual(muteMatch?.plan.tool, "toggle_mute")

        // Complex reminder must NOT be hijacked by fast local action router
        XCTAssertNil(router.matchFastLocalAction(command: "поставь напоминание завтра в 11 проверить релиз", shortcuts: ["Focus"]))

        // 3. Smart Single-Hotkey classification across all 3 screen contexts + negative feedback override
        let editableNoSelection = SmartContextSnapshot(appName: "Slack", appBundleId: "com.tinyspeck.slackmacgap", hasEditableInput: true)
        let editableWithSelection = SmartContextSnapshot(appName: "Slack", appBundleId: "com.tinyspeck.slackmacgap", selectedText: "Скинь презентацию завтра", hasEditableInput: true)
        let noEditable = SmartContextSnapshot(appName: "Finder", appBundleId: "com.apple.finder", hasEditableInput: false)

        if case .dictate = router.classifySingleHotkey(text: "Привет, давай созвонимся в пятницу после обеда", context: editableNoSelection, shortcuts: ["Focus"]) {
            // expected
        } else {
            XCTFail("Expected normal message in editable field to classify as .dictate")
        }

        if case .voiceCommand = router.classifySingleHotkey(text: "перепиши вежливее на английском", context: editableWithSelection, shortcuts: ["Focus"]) {
            // expected
        } else {
            XCTFail("Expected rewrite instruction with selection to classify as .voiceCommand")
        }

        if case .fastLocalAction(let plan, _) = router.classifySingleHotkey(text: "включи фокус", context: noEditable, shortcuts: ["Focus", "Перерыв"]) {
            XCTAssertEqual(plan.tool, "run_shortcut")
        } else {
            XCTFail("Expected shortcut command outside text field to classify as .fastLocalAction")
        }

        // Negative feedback override: user clicked "Paste as text" on a phrase previously
        let negVec = try XCTUnwrap(embedder.embedQuery("открой телеграм"))
        if case .dictate = router.classifySingleHotkey(text: "открой телеграм", context: editableNoSelection, shortcuts: ["Focus"], negativeExamples: [negVec]) {
            // expected
        } else {
            XCTFail("Expected negative example override to force .dictate")
        }

        // 4. SQLite vector embeddings + semantic meeting search (zero keyword overlap: "деньги" -> "бюджет и смета")
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("memeet-semantic-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let db = try MeMeetDatabase(path: tmp.path)

        let mFinance = try db.insertMeeting(MeetingRecord(
            title: "Квартальное планирование",
            summaryMarkdown: "Обсудили бюджет, смету, расходы на инфраструктуру и финальную стоимость разработки."
        ))
        let mRecipe = try db.insertMeeting(MeetingRecord(
            title: "Кулинарный клуб",
            summaryMarkdown: "Обменялись рецептом домашнего борща и обсудили лучшие кофейни в центре."
        ))
        _ = try db.insertMeetingSegment(MeetingSegment(meetingId: mFinance.id, channel: .remote, speakerLabel: "Саша", startSec: 10, endSec: 20, rawText: "Бюджет утвердили, смету закрываем до конца месяца."))
        _ = try db.insertMeetingSegment(MeetingSegment(meetingId: mRecipe.id, channel: .remote, speakerLabel: "Катя", startSec: 10, endSec: 20, rawText: "Вкусный кофе на Патриарших."))

        let retrieved = MeetingContextRetriever.retrieve(
            query: "что мы решили по деньгам и затратам",
            database: db,
            embedder: embedder
        )
        XCTAssertEqual(retrieved.first?.meetingId, mFinance.id)

        // Verify embeddings persisted in SQLite cache
        let cached = try db.fetchMeetingEmbeddings()
        XCTAssertEqual(cached.count, 2)
        XCTAssertEqual(cached[mFinance.id]?.embedding.count, 384)
    }

    func testUIInspectorPromptSensitivityActionParsingAndFastCoreMLMatching() throws {
        // 1. Sensitivity classifier & UI command cue detection
        XCTAssertTrue(UIInspectorEngine.isSensitiveLabel("Delete repository"))
        XCTAssertTrue(UIInspectorEngine.isSensitiveLabel("Отправить сообщение"))
        XCTAssertTrue(UIInspectorEngine.isSensitiveLabel("Merge pull request"))
        XCTAssertFalse(UIInspectorEngine.isSensitiveLabel("GitHub — Pull Requests"))
        XCTAssertFalse(UIInspectorEngine.isSensitiveLabel("Reload This Page"))

        XCTAssertTrue(UIInspectorEngine.looksLikeUICommand("нажми кнопку отправить"))
        XCTAssertTrue(UIInspectorEngine.looksLikeUICommand("переключись на вкладку GitHub"))
        XCTAssertFalse(UIInspectorEngine.looksLikeUICommand("перепиши вежливо на английском"))

        // 2. Snapshot prompt formatting + LLM action directive parsing & risk assignment
        let snap = UIInspectionSnapshot(
            appName: "Google Chrome",
            appBundleId: "com.google.Chrome",
            windowTitle: "Pull Requests · GitHub",
            elements: [
                InspectableUIElement(id: 1, kind: .tab, label: "GitHub — Pull Requests", isSensitive: false),
                InspectableUIElement(id: 2, kind: .tab, label: "Linear — Active Sprint", isSensitive: false),
                InspectableUIElement(id: 3, kind: .button, label: "New pull request", isSensitive: false),
                InspectableUIElement(id: 4, kind: .button, label: "Delete branch", isSensitive: true),
                InspectableUIElement(id: 5, kind: .menuItem, label: "File → Export as PDF…", menuPath: ["File", "Export as PDF…"], isSensitive: false)
            ]
        )

        let promptBlock = UIInspectorEngine.formatForPrompt(snap)
        XCTAssertTrue(promptBlock.contains("#1 [tab] GitHub — Pull Requests"))
        XCTAssertTrue(promptBlock.contains("#5 [menu] File → Export as PDF…"))

        let safeClickResp = """
        [[ACTION]]
        {"tool": "click_ui_element", "args": {"id": 3, "label": "New pull request"}, "summary": "Нажать New pull request"}
        [[/ACTION]]
        """
        let safePlan = try XCTUnwrap(VoiceActionEngine.parseActionDirective(from: safeClickResp, commandText: "нажми новый пулл реквест", uiSnapshot: snap))
        XCTAssertEqual(safePlan.tool, "click_ui_element")
        XCTAssertEqual(safePlan.risk, .low)

        let dangerClickResp = """
        [[ACTION]]
        {"tool": "click_ui_element", "args": {"id": 4, "label": "Delete branch"}, "summary": "Удалить ветку"}
        [[/ACTION]]
        """
        let dangerPlan = try XCTUnwrap(VoiceActionEngine.parseActionDirective(from: dangerClickResp, commandText: "удали ветку", uiSnapshot: snap))
        XCTAssertEqual(dangerPlan.tool, "click_ui_element")
        XCTAssertEqual(dangerPlan.risk, .medium)

        // 3. Fast offline CoreML E5 matching against Chrome tabs, buttons, and menu items
        let repoModels = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("models")
            .path
        let paths = ModelPaths(directory: repoModels)
        try XCTSkipUnless(paths.hasSemanticModels, "CoreML semantic models not present")

        let embedder = try SemanticEmbedder(modelPath: try XCTUnwrap(paths.semanticModelPath), tokenizerPath: try XCTUnwrap(paths.semanticTokenizerPath))
        let router = LocalIntentRouter(embedder: embedder)

        let tabMatch = router.matchFastUIElement(command: "переключись на вкладку GitHub", uiSnapshot: snap)
        XCTAssertEqual(tabMatch?.plan.tool, "click_ui_element")
        XCTAssertEqual(tabMatch?.plan.risk, .low)
        XCTAssertTrue(tabMatch?.plan.argumentPreviews.first?.value.contains("GitHub") == true)

        let pdfMenuMatch = router.matchFastUIElement(command: "экспортируй в PDF", uiSnapshot: snap)
        XCTAssertEqual(pdfMenuMatch?.plan.tool, "trigger_menu_item")
        XCTAssertTrue(pdfMenuMatch?.plan.argumentPreviews.first?.value.contains("PDF") == true)

        let deleteMatch = router.matchFastUIElement(command: "нажми Delete branch", uiSnapshot: snap)
        XCTAssertEqual(deleteMatch?.plan.tool, "click_ui_element")
        XCTAssertEqual(deleteMatch?.plan.risk, .medium)
    }

    func testMultiStepUIPrimitivesDirectivesAndHotkeys() throws {
        // 1. Multi-step command detection (positive vs negative)
        XCTAssertTrue(UIInspectorEngine.looksLikeMultiStepCommand("открой телеграм и напиши Саше привет"))
        XCTAssertTrue(UIInspectorEngine.looksLikeMultiStepCommand("напиши в телеграм Саше что релиз в четверг"))
        XCTAssertTrue(UIInspectorEngine.looksLikeMultiStepCommand("open chrome and search for swift concurrency"))
        XCTAssertFalse(UIInspectorEngine.looksLikeMultiStepCommand("перепиши вежливо на английском"))
        XCTAssertFalse(UIInspectorEngine.looksLikeMultiStepCommand("открой телеграм"))
        XCTAssertFalse(UIInspectorEngine.looksLikeMultiStepCommand("нажми Отправить"))

        // 2. Snapshot fingerprint stability & change detection + focused input formatting
        let snap1 = UIInspectionSnapshot(
            appName: "Telegram",
            appBundleId: "ru.keepcoder.Telegram",
            windowTitle: "Telegram",
            elements: [
                InspectableUIElement(id: 1, kind: .textField, label: "Search", isFocused: true),
                InspectableUIElement(id: 2, kind: .row, label: "Саша Иванов")
            ]
        )
        let snap2 = UIInspectionSnapshot(
            appName: "Telegram",
            appBundleId: "ru.keepcoder.Telegram",
            windowTitle: "Саша Иванов",
            elements: [
                InspectableUIElement(id: 1, kind: .textField, label: "Message", isFocused: true)
            ]
        )
        XCTAssertEqual(UIInspectorEngine.snapshotFingerprint(snap1), UIInspectorEngine.snapshotFingerprint(snap1))
        XCTAssertNotEqual(UIInspectorEngine.snapshotFingerprint(snap1), UIInspectorEngine.snapshotFingerprint(snap2))
        XCTAssertTrue(UIInspectorEngine.formatForPrompt(snap1).contains("#1 [input, focused] Search"))
        XCTAssertTrue(UIInspectorEngine.formatForPrompt(snap1).contains("#2 [row] Саша Иванов"))

        // 3. InputPrimitivesEngine hotkey parsing & sensitivity classification
        XCTAssertNotNil(InputPrimitivesEngine.parseHotkeySpec("cmd+k"))
        XCTAssertNotNil(InputPrimitivesEngine.parseHotkeySpec("cmd+shift+t"))
        XCTAssertNotNil(InputPrimitivesEngine.parseHotkeySpec("return"))
        XCTAssertNotNil(InputPrimitivesEngine.parseHotkeySpec("down"))
        XCTAssertNotNil(InputPrimitivesEngine.parseHotkeySpec("escape"))
        XCTAssertNil(InputPrimitivesEngine.parseHotkeySpec("not_a_real_key_xyz"))

        XCTAssertFalse(InputPrimitivesEngine.isSensitiveHotkey("cmd+k"))
        XCTAssertFalse(InputPrimitivesEngine.isSensitiveHotkey("cmd+l"))
        XCTAssertFalse(InputPrimitivesEngine.isSensitiveHotkey("shift+return"))
        XCTAssertTrue(InputPrimitivesEngine.isSensitiveHotkey("return"))
        XCTAssertTrue(InputPrimitivesEngine.isSensitiveHotkey("cmd+return"))
        XCTAssertTrue(InputPrimitivesEngine.isSensitiveHotkey("cmd+q"))

        // 4. Multi-step [[ACTIONS]], [[DONE]], [[FETCH_MEETING]] parsing & risk assignment
        let batchResponse = """
        [[ACTIONS]]
        [
            {"tool": "open_app", "args": {"name": "Telegram"}, "summary": "Открыть Telegram"},
            {"tool": "press_hotkey", "args": {"keys": "cmd+k"}, "summary": "Открыть поиск"},
            {"tool": "type_text", "args": {"text": "Саша", "submit": false}, "summary": "Ввести Саша"}
        ]
        [[/ACTIONS]]
        """
        guard case .actions(let batch) = VoiceActionEngine.parseAgentDirective(from: batchResponse, commandText: "открой телеграм и найди Сашу", uiSnapshot: snap1) else {
            XCTFail("Expected .actions batch")
            return
        }
        XCTAssertEqual(batch.count, 3)
        XCTAssertEqual(batch.map(\.tool), ["open_app", "press_hotkey", "type_text"])
        XCTAssertTrue(batch.allSatisfy { $0.risk == .low })

        let submitResponse = """
        [[ACTIONS]]
        [{"tool": "type_text", "args": {"text": "Привет!", "submit": true}, "summary": "Отправить сообщение"}]
        [[/ACTIONS]]
        """
        guard case .actions(let submitBatch) = VoiceActionEngine.parseAgentDirective(from: submitResponse, commandText: "отправь привет", uiSnapshot: snap2) else {
            XCTFail("Expected .actions for submit")
            return
        }
        XCTAssertEqual(submitBatch.first?.risk, .medium)

        guard case .done(let doneMsg) = VoiceActionEngine.parseAgentDirective(from: "[[DONE]] Сообщение отправлено Саше [[/DONE]]", commandText: "test") else {
            XCTFail("Expected .done")
            return
        }
        XCTAssertEqual(doneMsg, "Сообщение отправлено Саше")

        guard case .needMeeting(let mId) = VoiceActionEngine.parseAgentDirective(from: "[[FETCH_MEETING: 19]]", commandText: "test") else {
            XCTFail("Expected .needMeeting")
            return
        }
        XCTAssertEqual(mId, 19)
    }

    func testMultiStepAgentRunnerBatchCheckpointApproveAndCancel() async throws {
        final class TestBox: @unchecked Sendable {
            let lock = NSLock()
            var executedTools: [String] = []
            var sawCheckpoint = false
            var finishedMessage: String?
            var didCancel = false
            var runner: MultiStepAgentRunner?
        }

        // Test A: Turn 1 (2 low-risk batched actions) -> Turn 2 (medium-risk checkpoint -> approved) -> Turn 3 (done)
        let boxA = TestBox()

        let step1PlanA = VoiceActionPlan(tool: "open_app", rawArgumentsData: Data(#"{"name":"Telegram"}"#.utf8), argumentPreviews: [], summary: "Open Telegram", commandText: "goal", risk: .low)
        let step1PlanB = VoiceActionPlan(tool: "press_hotkey", rawArgumentsData: Data(#"{"keys":"cmd+k"}"#.utf8), argumentPreviews: [], summary: "Cmd+K", commandText: "goal", risk: .low)
        let step2Submit = VoiceActionPlan(tool: "type_text", rawArgumentsData: Data(#"{"text":"Привет","submit":true}"#.utf8), argumentPreviews: [], summary: "Send message", commandText: "goal", risk: .medium)

        let runner = MultiStepAgentRunner(
            observeUI: {
                boxA.lock.lock()
                let n = boxA.executedTools.count
                boxA.lock.unlock()
                return UIInspectionSnapshot(appName: "Telegram", windowTitle: "State-\(n)")
            },
            planTurn: { _, stepIndex, _, _, _, _ in
                switch stepIndex {
                case 1: return .actions([step1PlanA, step1PlanB])
                case 2: return .actions([step2Submit])
                default: return .done(message: "Отправлено")
                }
            },
            executeAction: { plan, _ in
                boxA.lock.lock()
                boxA.executedTools.append(plan.tool)
                boxA.lock.unlock()
                return VoiceActionExecutionOutcome(toastMessage: "OK \(plan.tool)")
            },
            sleepMs: { _ in }
        )
        boxA.runner = runner

        await runner.run(goal: "открой телеграм и напиши Саше", maxSteps: 5, confirmActions: true) { event in
            switch event {
            case .checkpointRequired(_, _, let plan):
                boxA.lock.lock()
                boxA.sawCheckpoint = (plan.tool == "type_text")
                boxA.lock.unlock()
                boxA.runner?.resumeCheckpoint(approved: true)
            case .finished(let msg, _, _):
                boxA.lock.lock()
                boxA.finishedMessage = msg
                boxA.lock.unlock()
            default:
                break
            }
        }

        XCTAssertTrue(boxA.sawCheckpoint)
        XCTAssertEqual(boxA.executedTools, ["open_app", "press_hotkey", "type_text"])
        XCTAssertEqual(boxA.finishedMessage, "Отправлено")

        // Test B: Cancelling at checkpoint must prevent the medium-risk action from executing
        let boxB = TestBox()
        let runnerB = MultiStepAgentRunner(
            observeUI: { UIInspectionSnapshot(appName: "Telegram", windowTitle: "Chat") },
            planTurn: { _, _, _, _, _, _ in .actions([step2Submit]) },
            executeAction: { plan, _ in
                boxB.lock.lock()
                boxB.executedTools.append(plan.tool)
                boxB.lock.unlock()
                return VoiceActionExecutionOutcome(toastMessage: "Should not run")
            },
            sleepMs: { _ in }
        )
        boxB.runner = runnerB

        await runnerB.run(goal: "отправь сообщение", maxSteps: 4, confirmActions: true) { event in
            switch event {
            case .checkpointRequired:
                boxB.runner?.resumeCheckpoint(approved: false)
            case .cancelled:
                boxB.lock.lock()
                boxB.didCancel = true
                boxB.lock.unlock()
            default:
                break
            }
        }

        XCTAssertTrue(boxB.didCancel)
        XCTAssertTrue(boxB.executedTools.isEmpty)
    }

    func testMeetingRecorderPerChannelMuteGatesAndClearsCallbacks() {
        let recorder = MeetingRecorder()
        let lock = NSLock()
        var clearedPartials: [MeetingChannel] = []
        var zeroedLevels: [MeetingChannel] = []

        recorder.onPartialText = { channel, text in
            guard text.isEmpty else { return }
            lock.lock()
            clearedPartials.append(channel)
            lock.unlock()
        }
        recorder.onAudioLevel = { channel, level in
            guard level == 0 else { return }
            lock.lock()
            zeroedLevels.append(channel)
            lock.unlock()
        }

        XCTAssertFalse(recorder.isMicMuted)
        XCTAssertFalse(recorder.isSystemAudioMuted)
        XCTAssertTrue(recorder.shouldCapture(channel: .me))
        XCTAssertTrue(recorder.shouldCapture(channel: .remote))

        // Mute mic only
        recorder.setMicMuted(true)
        XCTAssertTrue(recorder.isMicMuted)
        XCTAssertFalse(recorder.isSystemAudioMuted)
        XCTAssertFalse(recorder.shouldCapture(channel: .me))
        XCTAssertTrue(recorder.shouldCapture(channel: .remote))

        // Mute system audio too
        recorder.setSystemAudioMuted(true)
        XCTAssertTrue(recorder.isMicMuted)
        XCTAssertTrue(recorder.isSystemAudioMuted)
        XCTAssertFalse(recorder.shouldCapture(channel: .me))
        XCTAssertFalse(recorder.shouldCapture(channel: .remote))

        // Unmute mic independently
        recorder.setMicMuted(false)
        XCTAssertFalse(recorder.isMicMuted)
        XCTAssertTrue(recorder.isSystemAudioMuted)
        XCTAssertTrue(recorder.shouldCapture(channel: .me))
        XCTAssertFalse(recorder.shouldCapture(channel: .remote))

        lock.lock()
        let partialsSnapshot = clearedPartials
        let levelsSnapshot = zeroedLevels
        lock.unlock()
        XCTAssertTrue(partialsSnapshot.contains(.me))
        XCTAssertTrue(partialsSnapshot.contains(.remote))
        XCTAssertTrue(levelsSnapshot.contains(.me))
        XCTAssertTrue(levelsSnapshot.contains(.remote))

        // Stop resets mute state cleanly
        recorder.stop(discardPending: true)
        XCTAssertFalse(recorder.isMicMuted)
        XCTAssertFalse(recorder.isSystemAudioMuted)
        XCTAssertTrue(recorder.shouldCapture(channel: .me))
        XCTAssertTrue(recorder.shouldCapture(channel: .remote))
    }
}
#endif
