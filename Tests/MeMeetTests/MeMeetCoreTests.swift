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
}
