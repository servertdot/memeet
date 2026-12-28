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
}
