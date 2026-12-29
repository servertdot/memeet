import Foundation
import Testing
@testable import MeMeetCore

// MARK: - Deterministic Helpers

private final class OptionTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(start: TimeInterval = 500.0) {
        self.current = start
    }

    func now() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by delta: TimeInterval) {
        lock.lock()
        current += delta
        lock.unlock()
    }
}

private final class OptionEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [LiveActionControllerEvent] = []

    func append(_ event: LiveActionControllerEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func snapshot() -> [LiveActionControllerEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    func clear() {
        lock.lock()
        events.removeAll()
        lock.unlock()
    }
}

private func makeCandidate(
    id: String,
    tool: String = "open_app",
    title: String,
    summary: String? = nil
) -> VoiceActionCandidate {
    let argsData = (try? JSONSerialization.data(withJSONObject: ["app_name": title])) ?? Data("{}".utf8)
    return VoiceActionCandidate(
        id: id,
        tool: tool,
        rawArgumentsData: argsData,
        argumentPreviews: [VoiceActionArgPreview(key: "app_name", value: title)],
        title: title,
        summary: summary ?? "Open \(title)"
    )
}

private func makeMultiCandidatePlan(
    query: String,
    titles: [String],
    tool: String = "open_app"
) -> VoiceActionPlan {
    let candidates = titles.enumerated().map { idx, title in
        makeCandidate(id: "cand_\(idx)", tool: tool, title: title)
    }
    let primary = candidates[0]
    return VoiceActionPlan(
        tool: primary.tool,
        rawArgumentsData: primary.rawArgumentsData,
        argumentPreviews: primary.argumentPreviews,
        summary: "Open \(primary.title)?",
        commandText: "open \(query)",
        risk: .medium,
        partialMatch: VoiceActionPartialMatchInfo(
            query: query,
            matchedTarget: primary.title,
            alternatives: candidates
        )
    )
}

// MARK: - Voice Option Classification Tests

@Suite("Voice Confirmation Option Classification")
struct VoiceConfirmationOptionTests {

    @Test("Default candidateTitles parameter preserves existing ordinal classification")
    func ordinalBackwardCompatibility() {
        #expect(LiveVoiceClassifier.classifyConfirmationOption("первый", optionCount: 3) == 0)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("второй", optionCount: 3) == 1)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("третий", optionCount: 3) == 2)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("second", optionCount: 3) == 1)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("option 2", optionCount: 3) == 1)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("вариант 3", optionCount: 3) == 2)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("четвертый", optionCount: 2) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("первый", optionCount: 1) == nil)
    }

    @Test("Ordinals take priority even when candidateTitles are supplied")
    func ordinalsWorkWithCandidateTitles() {
        let titles = ["Spotify (old)", "Spotify", "Spotify Beta"]
        #expect(LiveVoiceClassifier.classifyConfirmationOption("первый", optionCount: 3, candidateTitles: titles) == 0)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("второй", optionCount: 3, candidateTitles: titles) == 1)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("third", optionCount: 3, candidateTitles: titles) == 2)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("выбери второй", optionCount: 3, candidateTitles: titles) == 1)
    }

    @Test("English distinguishing word selects the matching candidate")
    func englishCandidateWordSelection() {
        let spotifyTitles = ["Spotify (old)", "Spotify"]
        #expect(LiveVoiceClassifier.classifyConfirmationOption("old", optionCount: 2, candidateTitles: spotifyTitles) == 0)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("spotify", optionCount: 2, candidateTitles: spotifyTitles) == 1)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("spotify old", optionCount: 2, candidateTitles: spotifyTitles) == 0)

        let t3Titles = ["T3 Code (Nightly)", "T3 Code (Beta)", "T3 Code"]
        #expect(LiveVoiceClassifier.classifyConfirmationOption("nightly", optionCount: 3, candidateTitles: t3Titles) == 0)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("beta", optionCount: 3, candidateTitles: t3Titles) == 1)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("pick nightly", optionCount: 3, candidateTitles: t3Titles) == 0)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("open beta please", optionCount: 3, candidateTitles: t3Titles) == 1)
    }

    @Test("Russian UI synonyms and distinguishing words select the matching candidate")
    func russianCandidateWordAndSynonymSelection() {
        let uiTitles = ["Liked Songs", "Discover Weekly", "Your Library"]
        #expect(LiveVoiceClassifier.classifyConfirmationOption("любимые", optionCount: 3, candidateTitles: uiTitles) == 0)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("библиотека", optionCount: 3, candidateTitles: uiTitles) == 2)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("открой любимые", optionCount: 3, candidateTitles: uiTitles) == 0)

        let settingsTitles = ["Settings", "Notifications", "Profile"]
        #expect(LiveVoiceClassifier.classifyConfirmationOption("настройки", optionCount: 3, candidateTitles: settingsTitles) == 0)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("уведомления", optionCount: 3, candidateTitles: settingsTitles) == 1)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("профиль", optionCount: 3, candidateTitles: settingsTitles) == 2)
    }

    @Test("Cyrillic transliteration and bilingual aliases select Latin candidate titles")
    func cyrillicTransliterationSelection() {
        let spotifyTitles = ["Spotify (old)", "Spotify"]
        #expect(LiveVoiceClassifier.classifyConfirmationOption("олд", optionCount: 2, candidateTitles: spotifyTitles) == 0)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("открой олд", optionCount: 2, candidateTitles: spotifyTitles) == 0)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("олд пожалуйста", optionCount: 2, candidateTitles: spotifyTitles) == 0)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("спотифай олд", optionCount: 2, candidateTitles: spotifyTitles) == 0)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("спотифай", optionCount: 2, candidateTitles: spotifyTitles) == 1)

        let browserTitles = ["Brave Browser", "Google Chrome", "Chrome Beta"]
        #expect(LiveVoiceClassifier.classifyConfirmationOption("брейв", optionCount: 3, candidateTitles: browserTitles) == 0)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("бета", optionCount: 3, candidateTitles: browserTitles) == 2)

        let ghTitles = ["GitHub Desktop", "GitHub CLI"]
        #expect(LiveVoiceClassifier.classifyConfirmationOption("десктоп", optionCount: 2, candidateTitles: ghTitles) == 0)
    }

    @Test("Ambiguous candidate matches are rejected")
    func ambiguousCandidateRejected() {
        let spotifyVariants = ["Spotify (old)", "Spotify Beta"]
        #expect(LiveVoiceClassifier.classifyConfirmationOption("spotify", optionCount: 2, candidateTitles: spotifyVariants) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("спотифай", optionCount: 2, candidateTitles: spotifyVariants) == nil)

        let slackWorkspaces = ["Work Slack", "Personal Slack"]
        #expect(LiveVoiceClassifier.classifyConfirmationOption("slack", optionCount: 2, candidateTitles: slackWorkspaces) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("work", optionCount: 2, candidateTitles: slackWorkspaces) == 0)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("personal", optionCount: 2, candidateTitles: slackWorkspaces) == 1)

        let t3Builds = ["T3 Code (Nightly)", "T3 Code (Beta)"]
        #expect(LiveVoiceClassifier.classifyConfirmationOption("t3", optionCount: 2, candidateTitles: t3Builds) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("давай t3", optionCount: 2, candidateTitles: t3Builds) == nil)
    }

    @Test("Negations, long utterances, noise, and unrelated words return nil")
    func negationAndGuardChecks() {
        let titles = ["Spotify (old)", "T3 Code (Nightly)", "Chrome Beta"]

        // Negation guards (RU & EN)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("не олд", optionCount: 3, candidateTitles: titles) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("нет бета", optionCount: 3, candidateTitles: titles) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("not nightly", optionCount: 3, candidateTitles: titles) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("no beta", optionCount: 3, candidateTitles: titles) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("don't open nightly", optionCount: 3, candidateTitles: titles) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("не первый", optionCount: 3, candidateTitles: titles) == nil)

        // > 4 words ambient sentence guard
        #expect(LiveVoiceClassifier.classifyConfirmationOption(
            "я потом сам открою spotify old позже",
            optionCount: 3,
            candidateTitles: titles
        ) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption(
            "maybe we should open chrome beta later",
            optionCount: 3,
            candidateTitles: titles
        ) == nil)

        // Filler / unrelated text
        #expect(LiveVoiceClassifier.classifyConfirmationOption("эээ", optionCount: 3, candidateTitles: titles) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("umm", optionCount: 3, candidateTitles: titles) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("погода", optionCount: 3, candidateTitles: titles) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("calendar", optionCount: 3, candidateTitles: titles) == nil)
    }

    @Test("optionCount bounds candidateTitles cleanly")
    func optionCountCapsCandidateTitles() {
        let titles = ["Alpha", "Beta", "Gamma"]
        // Only first 2 options are active
        #expect(LiveVoiceClassifier.classifyConfirmationOption("gamma", optionCount: 2, candidateTitles: titles) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("beta", optionCount: 2, candidateTitles: titles) == 1)
    }
}

// MARK: - LiveActionController End-to-End Voice Option Selection Tests

@Suite("LiveActionController Voice Candidate Option Selection")
struct LiveActionControllerVoiceOptionTests {

    @Test("Speaking a distinguishing Cyrillic candidate word emits confirmationOptionSelected")
    func endToEndCyrillicCandidateSelection() {
        let clock = OptionTestClock(start: 100.0)
        let recorder = OptionEventRecorder()
        let controller = LiveActionController(
            configuration: .init(postTransitionCooldownSeconds: 0.4),
            now: { clock.now() },
            onEvent: { recorder.append($0) }
        )

        controller.start()
        let plan = makeMultiCandidatePlan(
            query: "спотифай",
            titles: ["Spotify (old)", "Spotify"]
        )
        controller.enterConfirmation(plan: plan)
        recorder.clear()

        // Advance past confirmation cooldown
        clock.advance(by: 0.5)

        controller.handleTranscriptUpdate(TranscriptUpdate(
            committedText: "",
            partialText: "олд",
            fullText: "олд",
            committedWords: []
        ))

        let events = recorder.snapshot()
        #expect(events.contains(.confirmationOptionSelected(index: 0, viaVoice: true)))
        #expect(events.contains(.resetASRSession))
        #expect(controller.phase == .processing(command: "Open Spotify (old)"))
    }

    @Test("Speaking a distinguishing English candidate word selects non-zero index via partial transcript")
    func endToEndEnglishPartialCandidateSelection() {
        let clock = OptionTestClock(start: 200.0)
        let recorder = OptionEventRecorder()
        let controller = LiveActionController(
            configuration: .init(postTransitionCooldownSeconds: 0.4),
            now: { clock.now() },
            onEvent: { recorder.append($0) }
        )

        controller.start()
        let plan = makeMultiCandidatePlan(
            query: "t3",
            titles: ["T3 Code (Nightly)", "T3 Code (Beta)", "T3 Code"]
        )
        controller.enterConfirmation(plan: plan)
        recorder.clear()

        clock.advance(by: 0.5)

        controller.handleTranscriptUpdate(TranscriptUpdate(
            committedText: "",
            partialText: "beta",
            fullText: "",
            committedWords: []
        ))

        let events = recorder.snapshot()
        #expect(events.contains(.confirmationOptionSelected(index: 1, viaVoice: true)))
        #expect(controller.phase == .processing(command: "Open T3 Code (Beta)"))
    }

    @Test("Ambiguous or negated candidate utterance keeps confirmation card open")
    func endToEndAmbiguousAndNegatedDoNotSelect() {
        let clock = OptionTestClock(start: 300.0)
        let recorder = OptionEventRecorder()
        let controller = LiveActionController(
            configuration: .init(postTransitionCooldownSeconds: 0.4),
            now: { clock.now() },
            onEvent: { recorder.append($0) }
        )

        controller.start()
        let plan = makeMultiCandidatePlan(
            query: "t3",
            titles: ["T3 Code (Nightly)", "T3 Code (Beta)"]
        )
        controller.enterConfirmation(plan: plan)
        recorder.clear()

        clock.advance(by: 0.5)

        // Ambiguous utterance matching both candidates equally
        controller.handleTranscriptUpdate(TranscriptUpdate(
            committedText: "",
            partialText: "t3",
            fullText: "t3",
            committedWords: []
        ))
        #expect(recorder.snapshot().isEmpty)
        #expect(controller.phase == .awaitingConfirmation(plan: plan))

        // Negated utterance with partial containing candidate word
        controller.handleTranscriptUpdate(TranscriptUpdate(
            committedText: "не",
            partialText: "beta",
            fullText: "не beta",
            committedWords: []
        ))
        #expect(recorder.snapshot().isEmpty)
        #expect(controller.phase == .awaitingConfirmation(plan: plan))
    }

    @Test("Standard approve and reject still take precedence over candidate title matching")
    func approveAndRejectStillTakePrecedence() {
        let clock = OptionTestClock(start: 400.0)
        let recorder = OptionEventRecorder()
        let controller = LiveActionController(
            configuration: .init(postTransitionCooldownSeconds: 0.4),
            now: { clock.now() },
            onEvent: { recorder.append($0) }
        )

        controller.start()
        let plan = makeMultiCandidatePlan(
            query: "spotify",
            titles: ["Spotify (old)", "Spotify"]
        )
        controller.enterConfirmation(plan: plan)
        recorder.clear()
        clock.advance(by: 0.5)

        controller.handleTranscriptUpdate(TranscriptUpdate(
            committedText: "",
            partialText: "да",
            fullText: "да",
            committedWords: []
        ))
        #expect(recorder.snapshot().contains(.confirmationResolved(approved: true, viaVoice: true)))

        // Re-enter confirmation and verify rejection
        controller.enterConfirmation(plan: plan)
        recorder.clear()
        clock.advance(by: 0.5)

        controller.handleTranscriptUpdate(TranscriptUpdate(
            committedText: "",
            partialText: "отмена",
            fullText: "отмена",
            committedWords: []
        ))
        #expect(recorder.snapshot().contains(.confirmationResolved(approved: false, viaVoice: true)))
        #expect(controller.phase == .listening)
    }
}

// MARK: - Inspector & Alias Model Contract Tests

@Suite("Inspector and Learned Alias Data Models")
struct InspectorDataModelTests {

    @Test("LearnedActionAlias stores fields and conforms to Identifiable & Equatable")
    func learnedActionAliasContract() {
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let alias = LearnedActionAlias(
            id: 42,
            query: "спотифай",
            queryNorm: "спотифай",
            tool: "open_app",
            targetTitle: "Spotify (old)",
            targetPath: "/Applications/Spotify (old).app",
            appBundleId: nil,
            confirmCount: 3,
            createdAt: created,
            updatedAt: created
        )

        #expect(alias.id == 42)
        #expect(alias.query == "спотифай")
        #expect(alias.targetTitle == "Spotify (old)")
        #expect(alias.appBundleId == nil)
        #expect(alias.confirmCount == 3)
    }

    @Test("LiveCommandLogEntry preserves raw/corrected transcripts and UI sample labels")
    func liveCommandLogEntryContract() {
        let entry = LiveCommandLogEntry(
            rawTranscript: "открой спатифай",
            correctedCommand: "открой спотифай",
            appName: "Finder",
            appBundleId: "com.apple.finder",
            routerLayer: "Alias",
            matchedTool: "open_app",
            matchedSummary: "Open Spotify (old)",
            outcome: "Opened Spotify (old)",
            succeeded: true,
            latencyMs: 42,
            uiElementsCount: 18,
            uiSampleLabels: ["Back", "Forward", "Search", "AirDrop"]
        )

        #expect(entry.rawTranscript == "открой спатифай")
        #expect(entry.correctedCommand == "открой спотифай")
        #expect(entry.routerLayer == "Alias")
        #expect(entry.latencyMs == 42)
        #expect(entry.uiElementsCount == 18)
        #expect(entry.uiSampleLabels.count == 4)
        #expect(entry.succeeded)
    }
}
