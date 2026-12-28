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
        XCTAssertEqual(refined[1].label, "Собеседник 1")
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
}
