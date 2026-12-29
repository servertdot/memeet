import Foundation
import Testing
@testable import MeMeetCore

// MARK: - Shared Deterministic Test Helpers

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(start: TimeInterval = 100.0) {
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

    func set(_ value: TimeInterval) {
        lock.lock()
        current = value
        lock.unlock()
    }
}

private final class EventRecorder: @unchecked Sendable {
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

private final class AsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var isSignaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let toResume: [CheckedContinuation<Void, Never>] = {
            lock.lock()
            defer { lock.unlock() }
            if isSignaled { return [] }
            isSignaled = true
            let current = waiters
            waiters.removeAll()
            return current
        }()
        for continuation in toResume {
            continuation.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadySignaled: Bool = {
                lock.lock()
                defer { lock.unlock() }
                if isSignaled { return true }
                waiters.append(continuation)
                return false
            }()
            if alreadySignaled {
                continuation.resume()
            }
        }
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value

    init(_ value: Value) {
        self._value = value
    }

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            _value = newValue
            lock.unlock()
        }
    }

    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&_value)
    }
}

private func makePlan(
    tool: String,
    args: [String: Any] = [:],
    summary: String,
    commandText: String = "",
    risk: VoiceActionRisk = .low
) -> VoiceActionPlan {
    let data = (try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])) ?? Data("{}".utf8)
    let previews = args.keys.sorted().compactMap { key -> VoiceActionArgPreview? in
        guard let value = args[key] else { return nil }
        return VoiceActionArgPreview(key: key, value: "\(value)")
    }
    return VoiceActionPlan(
        tool: tool,
        rawArgumentsData: data,
        argumentPreviews: previews,
        summary: summary,
        commandText: commandText,
        risk: risk
    )
}

private func makeUpdate(
    committed: String = "",
    partial: String = "",
    full: String? = nil,
    eou: ASREOUEvent? = nil
) -> TranscriptUpdate {
    let resolvedFull: String
    if let full {
        resolvedFull = full
    } else if committed.isEmpty {
        resolvedFull = partial
    } else if partial.isEmpty {
        resolvedFull = committed
    } else {
        resolvedFull = "\(committed) \(partial)"
    }
    return TranscriptUpdate(
        committedText: committed,
        partialText: partial,
        fullText: resolvedFull,
        committedWords: [],
        eouEvent: eou
    )
}

private func decodePlanArgs(_ plan: VoiceActionPlan) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: plan.rawArgumentsData) as? [String: Any]) ?? [:]
}

// MARK: - Suite 1: Neural EOU Parsing (TinyASRSession)

@Suite("Suite 1: Neural EOU Parsing (TinyASRSession)")
struct NeuralEOUParsingTests {

    @Test("Decodes high-probability EOU event as end of utterance")
    func decodesHighProbabilityEOU() throws {
        let json = #"[{"type":"eou","at":3.1,"p":0.93}]"#
        let events = TinyASRSession.decodeEvents(from: json)
        #expect(events.count == 1)

        let eou = try #require(TinyASRSession.extractLatestEOU(from: events))
        #expect(eou.at == 3.1)
        #expect(eou.probability == 0.93)
        #expect(eou.isEndOfUtterance == true)
    }

    @Test("Decodes low-probability mid-thought EOU event as not end of utterance")
    func decodesMidThoughtEOU() throws {
        let json = #"[{"type":"eou","at":1.45,"p":0.22}]"#
        let events = TinyASRSession.decodeEvents(from: json)
        let eou = try #require(TinyASRSession.extractLatestEOU(from: events))

        #expect(eou.at == 1.45)
        #expect(eou.probability == 0.22)
        #expect(eou.isEndOfUtterance == false)
    }

    @Test("EOU threshold is strictly greater than 0.5")
    func eouThresholdBoundary() {
        #expect(ASREOUEvent(at: 1.0, probability: 0.5).isEndOfUtterance == false)
        #expect(ASREOUEvent(at: 1.0, probability: 0.501).isEndOfUtterance == true)
    }

    @Test("Extracts EOU from combined commit + eou JSON batch")
    func combinedCommitAndEOU() throws {
        let json = """
        [
            {"type":"commit","words":[{"text":"открой","start":0.1,"end":0.5},{"text":"сафари","start":0.5,"end":1.0}]},
            {"type":"eou","at":1.15,"p":0.91}
        ]
        """
        let events = TinyASRSession.decodeEvents(from: json)
        #expect(events.count == 2)
        #expect(events[0].type == "commit")
        #expect(events[0].words?.count == 2)

        let eou = try #require(TinyASRSession.extractLatestEOU(from: events))
        #expect(eou == ASREOUEvent(at: 1.15, probability: 0.91))
        #expect(eou.isEndOfUtterance == true)
    }

    @Test("Extracts EOU from combined partial + eou JSON batch")
    func combinedPartialAndEOU() throws {
        let json = """
        [
            {"type":"partial","open":[{"text":"scroll","start":0.0,"end":0.3}],"tail":[{"text":"down","start":0.3,"end":0.6}]},
            {"type":"eou","at":0.72,"p":0.84}
        ]
        """
        let events = TinyASRSession.decodeEvents(from: json)
        #expect(events.count == 2)
        #expect(events[0].type == "partial")

        let eou = try #require(TinyASRSession.extractLatestEOU(from: events))
        #expect(eou == ASREOUEvent(at: 0.72, probability: 0.84))
        #expect(eou.isEndOfUtterance == true)
    }

    @Test("Returns the latest EOU when multiple EOU events appear in one batch")
    func multipleEOUEventsReturnsLatest() throws {
        let json = """
        [
            {"type":"eou","at":1.2,"p":0.31},
            {"type":"commit","words":[{"text":"вниз","start":1.3,"end":1.7}]},
            {"type":"eou","at":2.05,"p":0.96}
        ]
        """
        let events = TinyASRSession.decodeEvents(from: json)
        let eou = try #require(TinyASRSession.extractLatestEOU(from: events))
        #expect(eou == ASREOUEvent(at: 2.05, probability: 0.96))
        #expect(eou.isEndOfUtterance == true)
    }

    @Test("Handles empty, non-EOU, and malformed JSON gracefully")
    func emptyAndMalformedJSON() {
        #expect(TinyASRSession.decodeEvents(from: "").isEmpty)
        #expect(TinyASRSession.decodeEvents(from: "[]").isEmpty)
        #expect(TinyASRSession.decodeEvents(from: "{invalid json").isEmpty)
        #expect(TinyASRSession.extractLatestEOU(from: []) == nil)

        let commitOnly = TinyASRSession.decodeEvents(from: #"[{"type":"commit","words":[]}]"#)
        #expect(commitOnly.count == 1)
        #expect(TinyASRSession.extractLatestEOU(from: commitOnly) == nil)
    }

    @Test("TranscriptUpdate preserves default nil eouEvent and stores explicit eouEvent")
    func transcriptUpdateEOUCompatibility() {
        let legacy = TranscriptUpdate(
            committedText: "hello",
            partialText: "world",
            fullText: "hello world",
            committedWords: []
        )
        #expect(legacy.eouEvent == nil)

        let event = ASREOUEvent(at: 3.1, probability: 0.93)
        let withEOU = TranscriptUpdate(
            committedText: "hello",
            partialText: "",
            fullText: "hello",
            committedWords: [],
            eouEvent: event
        )
        #expect(withEOU.eouEvent == event)
    }
}

// MARK: - Suite 2: Hotkey & Live Models

@Suite("Suite 2: Hotkey & Live Models")
struct HotkeyAndLiveModelsTests {

    @Test("HotkeyBinding.defaultLiveAction uses Control+Option+Space and roundtrips via Codable")
    func defaultLiveActionAndCodableRoundtrip() throws {
        let binding = HotkeyBinding.defaultLiveAction
        #expect(binding.keyCode == 49)
        #expect(binding.modifierFlagsRaw == ((1 << 18) | (1 << 19)))
        #expect(binding.isModifierOnly == false)
        #expect(binding.displayString == "⌃ ⌥ Space")

        let encoded = try JSONEncoder().encode(binding)
        let decoded = try JSONDecoder().decode(HotkeyBinding.self, from: encoded)
        #expect(decoded == binding)
    }

    @Test("defaultLiveAction.matchesCombo does not collide with defaultToggle or defaultVoiceCommand")
    func liveActionComboMatching() {
        let live = HotkeyBinding.defaultLiveAction
        let toggle = HotkeyBinding.defaultToggle
        let voiceCommand = HotkeyBinding.defaultVoiceCommand

        // Positive match
        #expect(live.matchesCombo(keyCode: 49, modifierFlagsRaw: live.modifierFlagsRaw, deviceFlagsRaw: 0) == true)

        // Negative: defaultToggle (⌥ Space)
        #expect(live.matchesCombo(keyCode: toggle.keyCode, modifierFlagsRaw: toggle.modifierFlagsRaw, deviceFlagsRaw: 0) == false)
        #expect(toggle.matchesCombo(keyCode: live.keyCode, modifierFlagsRaw: live.modifierFlagsRaw, deviceFlagsRaw: 0) == false)

        // Negative: defaultVoiceCommand (⌥ ⇧ Space)
        #expect(live.matchesCombo(keyCode: voiceCommand.keyCode, modifierFlagsRaw: voiceCommand.modifierFlagsRaw, deviceFlagsRaw: 0) == false)
        #expect(voiceCommand.matchesCombo(keyCode: live.keyCode, modifierFlagsRaw: live.modifierFlagsRaw, deviceFlagsRaw: 0) == false)

        // Negative: wrong keyCode
        #expect(live.matchesCombo(keyCode: 36, modifierFlagsRaw: live.modifierFlagsRaw, deviceFlagsRaw: 0) == false)
    }

    @Test("LiveActionPhase.isActive is accurate for all 5 cases")
    func liveActionPhaseIsActive() {
        let samplePlan = makePlan(tool: "press_hotkey", args: ["keys": "return"], summary: "Press Enter", risk: .medium)

        #expect(LiveActionPhase.inactive.isActive == false)
        #expect(LiveActionPhase.listening.isActive == true)
        #expect(LiveActionPhase.processing(command: "open safari").isActive == true)
        #expect(LiveActionPhase.acting(summary: "Scrolling", step: 1, maxSteps: 5).isActive == true)
        #expect(LiveActionPhase.awaitingConfirmation(plan: samplePlan).isActive == true)
    }
}

// MARK: - Suite 3: Fast Zero-LLM Navigation (LocalIntentRouter.matchFastNavigationAction)

@Suite("Suite 3: Fast Zero-LLM Navigation")
struct FastNavigationRouterTests {

    struct ScrollCase: Sendable, CustomTestStringConvertible {
        let command: String
        let expectedDirection: String
        var testDescription: String { "\"\(command)\" -> scroll(\(expectedDirection))" }
    }

    struct HotkeyCase: Sendable, CustomTestStringConvertible {
        let command: String
        let expectedKeys: String
        let expectedRisk: VoiceActionRisk
        var testDescription: String { "\"\(command)\" -> press_hotkey(\(expectedKeys), \(expectedRisk.rawValue))" }
    }

    @Test("Matches RU and EN scroll commands with amount 6 and low risk", arguments: [
        ScrollCase(command: "прокрути вниз", expectedDirection: "down"),
        ScrollCase(command: "вниз", expectedDirection: "down"),
        ScrollCase(command: "scroll down", expectedDirection: "down"),
        ScrollCase(command: "прокрути вверх", expectedDirection: "up"),
        ScrollCase(command: "scroll up", expectedDirection: "up"),
        ScrollCase(command: "прокрути влево", expectedDirection: "left"),
        ScrollCase(command: "scroll left", expectedDirection: "left"),
        ScrollCase(command: "прокрути вправо", expectedDirection: "right"),
        ScrollCase(command: "scroll right", expectedDirection: "right")
    ])
    func fastScrollCommands(testCase: ScrollCase) throws {
        let plan = try #require(LocalIntentRouter.matchFastNavigationAction(command: testCase.command))
        #expect(plan.tool == "scroll")
        #expect(plan.risk == .low)
        let args = decodePlanArgs(plan)
        #expect(args["direction"] as? String == testCase.expectedDirection)
        #expect(args["amount"] as? Int == 6)
    }

    @Test("Matches RU and EN hotkey navigation, editing, escape, and medium-risk Enter", arguments: [
        HotkeyCase(command: "страница вниз", expectedKeys: "pagedown", expectedRisk: .low),
        HotkeyCase(command: "page down", expectedKeys: "pagedown", expectedRisk: .low),
        HotkeyCase(command: "страница вверх", expectedKeys: "pageup", expectedRisk: .low),
        HotkeyCase(command: "page up", expectedKeys: "pageup", expectedRisk: .low),
        HotkeyCase(command: "назад", expectedKeys: "cmd+[", expectedRisk: .low),
        HotkeyCase(command: "go back", expectedKeys: "cmd+[", expectedRisk: .low),
        HotkeyCase(command: "вперёд", expectedKeys: "cmd+]", expectedRisk: .low),
        HotkeyCase(command: "go forward", expectedKeys: "cmd+]", expectedRisk: .low),
        HotkeyCase(command: "новая вкладка", expectedKeys: "cmd+t", expectedRisk: .low),
        HotkeyCase(command: "new tab", expectedKeys: "cmd+t", expectedRisk: .low),
        HotkeyCase(command: "закрой вкладку", expectedKeys: "cmd+w", expectedRisk: .low),
        HotkeyCase(command: "close tab", expectedKeys: "cmd+w", expectedRisk: .low),
        HotkeyCase(command: "нажми энтер", expectedKeys: "return", expectedRisk: .medium),
        HotkeyCase(command: "press enter", expectedKeys: "return", expectedRisk: .medium),
        HotkeyCase(command: "press return", expectedKeys: "return", expectedRisk: .medium),
        HotkeyCase(command: "нажми эскейп", expectedKeys: "escape", expectedRisk: .low),
        HotkeyCase(command: "press escape", expectedKeys: "escape", expectedRisk: .low),
        HotkeyCase(command: "скопируй", expectedKeys: "cmd+c", expectedRisk: .low),
        HotkeyCase(command: "copy", expectedKeys: "cmd+c", expectedRisk: .low),
        HotkeyCase(command: "вставь", expectedKeys: "cmd+v", expectedRisk: .low),
        HotkeyCase(command: "paste", expectedKeys: "cmd+v", expectedRisk: .low),
        HotkeyCase(command: "отмени ввод", expectedKeys: "cmd+z", expectedRisk: .low),
        HotkeyCase(command: "undo", expectedKeys: "cmd+z", expectedRisk: .low)
    ])
    func fastHotkeyCommands(testCase: HotkeyCase) throws {
        let plan = try #require(LocalIntentRouter.matchFastNavigationAction(command: testCase.command))
        #expect(plan.tool == "press_hotkey")
        #expect(plan.risk == testCase.expectedRisk)
        let args = decodePlanArgs(plan)
        #expect(args["keys"] as? String == testCase.expectedKeys)
    }

    @Test("Matches RU and EN mute/unmute commands", arguments: [
        "выключи звук",
        "включи звук",
        "mute",
        "unmute",
        "toggle mute"
    ])
    func fastMuteCommands(command: String) throws {
        let plan = try #require(LocalIntentRouter.matchFastNavigationAction(command: command))
        #expect(plan.tool == "toggle_mute")
        #expect(plan.risk == .low)
    }

    @Test("Rejects live control words, multi-step commands, and text composition", arguments: [
        "отмена",
        "cancel",
        "стоп",
        "stop",
        "открой хром и прокрути вниз",
        "напиши вниз",
        "type down",
        "",
        "   "
    ])
    func rejectsNonNavigationCommands(command: String) {
        #expect(LocalIntentRouter.matchFastNavigationAction(command: command) == nil)
    }
}

// MARK: - Suite 4: Voice Confirmation, Barge-In, Exit & Noise Classifier

@Suite("Suite 4: LiveVoiceClassifier (RU + EN)")
struct LiveVoiceClassifierTests {

    @Test("Classifies RU and EN voice approvals", arguments: [
        "да",
        "выполняй",
        "подтверждаю",
        "ок",
        "да выполняй",
        "yes",
        "confirm",
        "run it",
        "do it",
        "go ahead",
        "yes confirm"
    ])
    func classifiesApprovals(phrase: String) {
        #expect(LiveVoiceClassifier.classifyConfirmation(phrase) == .approve)
    }

    @Test("Classifies RU and EN voice rejections (including negated approvals)", arguments: [
        "нет",
        "отмена",
        "отменяй",
        "не выполняй",
        "не надо",
        "no",
        "cancel",
        "don't",
        "do not run",
        "never mind",
        "нет отмена"
    ])
    func classifiesRejections(phrase: String) {
        #expect(LiveVoiceClassifier.classifyConfirmation(phrase) == .reject)
    }

    @Test("Ignores neutral ambient chatter during confirmation", arguments: [
        "ну смотри",
        "какая сегодня погода",
        "open safari",
        "открой заметки и запиши список покупок"
    ])
    func ignoresNeutralChatterDuringConfirmation(phrase: String) {
        #expect(LiveVoiceClassifier.classifyConfirmation(phrase) == .none)
    }

    @Test("Detects RU and EN barge-in stop phrases", arguments: [
        "стоп",
        "отмена",
        "останови",
        "хватит",
        "stop",
        "cancel",
        "abort",
        "stop agent"
    ])
    func detectsBargeInStop(phrase: String) {
        #expect(LiveVoiceClassifier.isBargeInStop(phrase) == true)
    }

    @Test("Rejects negated or unrelated phrases for barge-in stop", arguments: [
        "don't stop",
        "прокрути вниз",
        "не останавливай",
        "do not stop"
    ])
    func ignoresNonBargeInPhrases(phrase: String) {
        #expect(LiveVoiceClassifier.isBargeInStop(phrase) == false)
    }

    @Test("Detects explicit RU and EN Live exit phrases", arguments: [
        "выключи лайв",
        "выйти из live",
        "стоп лайв",
        "stop live",
        "exit live",
        "turn off live",
        "stop listening"
    ])
    func detectsExplicitLiveExit(phrase: String) {
        #expect(LiveVoiceClassifier.isExplicitLiveExit(phrase) == true)
    }

    @Test("Detects single-word listening exits", arguments: [
        "стоп",
        "выход",
        "stop",
        "exit"
    ])
    func detectsListeningExit(phrase: String) {
        #expect(LiveVoiceClassifier.isListeningExit(phrase) == true)
    }

    @Test("Does not mistake app commands for listening exit", arguments: [
        "quit Safari",
        "открой хром"
    ])
    func rejectsAppCommandsAsListeningExit(phrase: String) {
        #expect(LiveVoiceClassifier.isListeningExit(phrase) == false)
    }

    @Test("Filters empty strings, single chars, and RU/EN fillers as noise", arguments: [
        "",
        "   ",
        "а",
        "эм",
        "эээ",
        "ммм",
        "ну",
        "хм",
        "um",
        "uh",
        "hmm"
    ])
    func detectsNoiseAndFillers(phrase: String) {
        #expect(LiveVoiceClassifier.isNoiseOrFiller(phrase) == true)
    }

    @Test("Keeps meaningful short commands out of noise filter", arguments: [
        "да",
        "назад",
        "вниз",
        "scroll down"
    ])
    func preservesRealCommandsFromNoiseFilter(phrase: String) {
        #expect(LiveVoiceClassifier.isNoiseOrFiller(phrase) == false)
    }
}

// MARK: - Suite 5: LLM Live Session History (LLMService.formatLiveSessionHistory)

@Suite("Suite 5: LLM Live Session History")
struct LLMLiveSessionHistoryTests {

    @Test("Empty history formats to empty string")
    func emptyHistoryReturnsEmptyString() {
        #expect(LLMService.formatLiveSessionHistory([]).isEmpty)
    }

    @Test("Trims 7 entries to last 5 and includes status, command, tool, summary, and outcome")
    func trimsToLastFiveWithFullDetails() {
        let entries: [LiveActionHistoryEntry] = (1...7).map { idx in
            LiveActionHistoryEntry(
                command: "команда \(idx)",
                tool: "tool_\(idx)",
                summary: "Действие \(idx)",
                outcome: idx == 6 ? "Permission denied" : "Done \(idx)",
                succeeded: idx != 6
            )
        }

        let formatted = LLMService.formatLiveSessionHistory(entries)
        #expect(!formatted.isEmpty)
        #expect(formatted.contains("LIVE ACTION SESSION HISTORY"))

        // First two entries must be trimmed out
        #expect(!formatted.contains("команда 1"))
        #expect(!formatted.contains("команда 2"))
        #expect(!formatted.contains("tool_1"))
        #expect(!formatted.contains("tool_2"))

        // Last five entries (3...7) must all be present with status, command, tool, summary, outcome
        for idx in 3...7 {
            #expect(formatted.contains("команда \(idx)"))
            #expect(formatted.contains("tool_\(idx)"))
            #expect(formatted.contains("Действие \(idx)"))
        }
        #expect(formatted.contains("[ok]"))
        #expect(formatted.contains("[error]"))
        #expect(formatted.contains("Permission denied"))
        #expect(formatted.contains("Done 7"))
    }
}

// MARK: - Suite 6: End-to-End Scenario #1 — Continuous RU Workflow

@Suite("Suite 6: E2E Scenario #1 — Continuous RU Live Workflow")
struct LiveActionContinuousRUScenarioTests {

    @Test("Continuous RU session: filler filter, mid-thought EOU, open_app, fast scroll, multi-step voice confirmation, memory & voice exit")
    func fullContinuousRUScenario() async throws {
        let clock = TestClock(start: 100.0)
        let recorder = EventRecorder()
        let activeRunnerBox = LockedBox<MultiStepAgentRunner?>(nil)

        let controller = LiveActionController(
            configuration: LiveActionController.Configuration(
                silenceFallbackSeconds: 1.1,
                inactivityTimeoutSeconds: 240.0,
                postTransitionCooldownSeconds: 0.45,
                maxHistoryEntries: 5,
                eouProbabilityThreshold: 0.5
            ),
            now: { clock.now() },
            onEvent: { event in
                recorder.append(event)
                if case .confirmationResolved(let approved, _) = event {
                    activeRunnerBox.value?.resumeCheckpoint(approved: approved)
                }
            }
        )

        // 1. Start Live Mode -> .listening + .resetASRSession
        controller.start()
        #expect(controller.phase == .listening)
        #expect(controller.isActive == true)
        #expect(recorder.snapshot().contains(.phaseChanged(.listening)))
        #expect(recorder.snapshot().contains(.resetASRSession))

        // 2. Filler "эм" + EOU (p = 0.92) -> ignored, zero commands dispatched, stays .listening
        recorder.clear()
        controller.handleTranscriptUpdate(
            makeUpdate(committed: "эм", eou: ASREOUEvent(at: 0.5, probability: 0.92))
        )
        #expect(controller.phase == .listening)
        let hasFillerDispatch = recorder.snapshot().contains {
            if case .dispatchCommand = $0 { return true }
            return false
        }
        #expect(hasFillerDispatch == false)
        #expect(recorder.snapshot().contains(.resetASRSession))

        // 3. Mid-thought pause "открой" + EOU (p = 0.22) -> NOT dispatched yet
        clock.advance(by: 0.6) // past post-transition cooldown
        recorder.clear()
        controller.handleTranscriptUpdate(
            makeUpdate(committed: "открой", eou: ASREOUEvent(at: 1.2, probability: 0.22))
        )
        #expect(controller.phase == .listening)
        let hasMidThoughtDispatch = recorder.snapshot().contains {
            if case .dispatchCommand = $0 { return true }
            return false
        }
        #expect(hasMidThoughtDispatch == false)

        // 4. Completed "открой телеграм" + EOU (p = 0.94) -> dispatched -> open_app("Telegram")
        clock.advance(by: 0.2)
        controller.handleTranscriptUpdate(
            makeUpdate(committed: "открой телеграм", eou: ASREOUEvent(at: 1.8, probability: 0.94))
        )
        #expect(controller.phase == .processing(command: "открой телеграм"))
        #expect(recorder.snapshot().contains(.dispatchCommand("открой телеграм")))

        controller.beginActing(summary: "Открыть Telegram")
        controller.completeCommand(
            command: "открой телеграм",
            tool: "open_app",
            summary: "Открыть Telegram",
            outcome: "Activated Telegram",
            succeeded: true
        )
        #expect(controller.history.count == 1)
        #expect(controller.phase == .listening)

        // 5. Fast zero-LLM navigation: "прокрути вниз" + EOU (p = 0.95)
        clock.advance(by: 0.6)
        recorder.clear()
        controller.handleTranscriptUpdate(
            makeUpdate(committed: "прокрути вниз", eou: ASREOUEvent(at: 3.0, probability: 0.95))
        )
        #expect(recorder.snapshot().contains(.dispatchCommand("прокрути вниз")))

        let scrollPlan = try #require(LocalIntentRouter.matchFastNavigationAction(command: "прокрути вниз"))
        #expect(scrollPlan.tool == "scroll")
        #expect(scrollPlan.risk == .low)
        #expect(decodePlanArgs(scrollPlan)["direction"] as? String == "down")

        controller.beginActing(summary: scrollPlan.summary)
        controller.completeCommand(
            command: "прокрути вниз",
            tool: scrollPlan.tool,
            summary: scrollPlan.summary,
            outcome: "Scrolled down",
            succeeded: true
        )
        #expect(controller.history.count == 2)
        #expect(controller.phase == .listening)

        // 6. Multi-step agent: "напиши Саше привет" + EOU (p = 0.91)
        clock.advance(by: 0.6)
        recorder.clear()
        controller.handleTranscriptUpdate(
            makeUpdate(committed: "напиши Саше привет", eou: ASREOUEvent(at: 4.5, probability: 0.91))
        )
        #expect(recorder.snapshot().contains(.dispatchCommand("напиши Саше привет")))

        let checkpointArmed = AsyncSignal()
        let executedTools = LockedBox<[String]>([])
        let finishedMessage = LockedBox<String?>(nil)

        let hotkeyPlan = makePlan(
            tool: "press_hotkey",
            args: ["keys": "cmd+k"],
            summary: "Поиск чата (Cmd+K)",
            commandText: "напиши Саше привет",
            risk: .low
        )
        let typePlan = makePlan(
            tool: "type_text",
            args: ["text": "Привет", "submit": true],
            summary: "Отправить «Привет»",
            commandText: "напиши Саше привет",
            risk: .medium
        )

        let runner = MultiStepAgentRunner(
            observeUI: {
                UIInspectionSnapshot(appName: "Telegram", appBundleId: "ru.keepcoder.Telegram", windowTitle: "Telegram")
            },
            planTurn: { _, step, _, _, _, _ in
                switch step {
                case 1: return .actions([hotkeyPlan])
                case 2: return .actions([typePlan])
                default: return .done(message: "Сообщение отправлено Саше")
                }
            },
            executeAction: { plan, _ in
                executedTools.withValue { $0.append(plan.tool) }
                return VoiceActionExecutionOutcome(toastMessage: "Executed \(plan.tool)")
            },
            sleepMs: { _ in }
        )
        activeRunnerBox.value = runner

        let agentTask = Task {
            await runner.run(goal: "напиши Саше привет", maxSteps: 5, confirmActions: true) { event in
                switch event {
                case .executing(let step, let maxSteps, let plan):
                    controller.beginActing(summary: plan.summary, step: step, maxSteps: maxSteps)
                case .checkpointRequired(_, _, let plan):
                    controller.enterConfirmation(plan: plan)
                    checkpointArmed.signal()
                case .finished(let message, _, _):
                    finishedMessage.value = message
                default:
                    break
                }
            }
        }

        await checkpointArmed.wait()
        #expect(controller.phase == .awaitingConfirmation(plan: typePlan))
        #expect(executedTools.value == ["press_hotkey"])

        // 7. Ambient chatter "ну смотри" during confirmation -> ignored
        clock.advance(by: 0.3) // past confirmation entry guard (0.25s)
        recorder.clear()
        controller.handleTranscriptUpdate(makeUpdate(partial: "ну смотри"))
        #expect(controller.phase == .awaitingConfirmation(plan: typePlan))
        #expect(executedTools.value == ["press_hotkey"])
        let hasUnexpectedConfirm = recorder.snapshot().contains {
            if case .confirmationResolved = $0 { return true }
            return false
        }
        #expect(hasUnexpectedConfirm == false)

        // 8. Streaming voice approval "выполняй" (no EOU required!) -> resolves checkpoint & finishes agent
        controller.handleTranscriptUpdate(makeUpdate(partial: "выполняй"))
        #expect(recorder.snapshot().contains(.confirmationResolved(approved: true, viaVoice: true)))

        await agentTask.value
        activeRunnerBox.value = nil

        #expect(executedTools.value == ["press_hotkey", "type_text"])
        #expect(finishedMessage.value == "Сообщение отправлено Саше")

        controller.completeCommand(
            command: "напиши Саше привет",
            tool: "type_text",
            summary: typePlan.summary,
            outcome: "Сообщение отправлено Саше",
            succeeded: true
        )
        #expect(controller.history.count == 3)
        #expect(controller.phase == .listening)

        // 9. Verify session memory contains all 3 prior turns for follow-up "добавь что буду через 10 минут"
        let formattedHistory = LLMService.formatLiveSessionHistory(controller.history)
        #expect(formattedHistory.contains("открой телеграм"))
        #expect(formattedHistory.contains("open_app"))
        #expect(formattedHistory.contains("прокрути вниз"))
        #expect(formattedHistory.contains("scroll"))
        #expect(formattedHistory.contains("напиши Саше привет"))
        #expect(formattedHistory.contains("type_text"))
        #expect(formattedHistory.contains("[ok]"))

        // 10. Explicit voice exit "выключи лайв" -> stops cleanly
        clock.advance(by: 0.6)
        recorder.clear()
        controller.handleTranscriptUpdate(makeUpdate(partial: "выключи лайв"))
        #expect(controller.phase == .inactive)
        #expect(controller.isActive == false)
        #expect(recorder.snapshot().contains(.stopped(reason: .voiceCommand)))
    }
}

// MARK: - Suite 7: End-to-End Scenario #2 — Confirm/Reject, Mouse Fallback, Barge-In, Smart Esc & Timers

@Suite("Suite 7: E2E Scenario #2 — Confirm/Reject, Barge-In, Esc & Timers")
struct LiveActionEdgeCasesAndControlTests {

    @Test("EN voice 'yes' approves multi-step checkpoint and executes medium-risk action")
    func enVoiceYesApprovesCheckpoint() async {
        let clock = TestClock(start: 200.0)
        let recorder = EventRecorder()
        let runnerBox = LockedBox<MultiStepAgentRunner?>(nil)
        let checkpointArmed = AsyncSignal()
        let executedTools = LockedBox<[String]>([])

        let controller = LiveActionController(
            now: { clock.now() },
            onEvent: { event in
                recorder.append(event)
                if case .confirmationResolved(let approved, _) = event {
                    runnerBox.value?.resumeCheckpoint(approved: approved)
                }
            }
        )

        let sendPlan = makePlan(
            tool: "type_text",
            args: ["text": "On my way", "submit": true],
            summary: "Send message",
            commandText: "send message",
            risk: .medium
        )

        let runner = MultiStepAgentRunner(
            observeUI: { UIInspectionSnapshot(appName: "Messages") },
            planTurn: { _, step, _, _, _, _ in
                step == 1 ? .actions([sendPlan]) : .done(message: "Sent")
            },
            executeAction: { plan, _ in
                executedTools.withValue { $0.append(plan.tool) }
                return VoiceActionExecutionOutcome(toastMessage: "Sent")
            },
            sleepMs: { _ in }
        )
        runnerBox.value = runner

        controller.start()
        controller.beginProcessing(command: "send message")

        let task = Task {
            await runner.run(goal: "send message", maxSteps: 3, confirmActions: true) { event in
                if case .checkpointRequired(_, _, let plan) = event {
                    controller.enterConfirmation(plan: plan)
                    checkpointArmed.signal()
                }
            }
        }

        await checkpointArmed.wait()
        clock.advance(by: 0.3)
        controller.handleTranscriptUpdate(makeUpdate(partial: "yes"))

        await task.value
        #expect(recorder.snapshot().contains(.confirmationResolved(approved: true, viaVoice: true)))
        #expect(executedTools.value == ["type_text"])

        controller.completeCommand(
            command: "send message",
            tool: "type_text",
            summary: "Send message",
            outcome: "Sent",
            succeeded: true
        )
        #expect(controller.phase == .listening)
        #expect(controller.isActive == true)
    }

    @Test("EN 'no' and RU 'отмена' reject checkpoint without executing action and keep Live Mode active", arguments: [
        "no",
        "отмена"
    ])
    func voiceRejectCancelsCheckpointKeepsLiveActive(rejectPhrase: String) async {
        let clock = TestClock(start: 300.0)
        let recorder = EventRecorder()
        let runnerBox = LockedBox<MultiStepAgentRunner?>(nil)
        let checkpointArmed = AsyncSignal()
        let executedTools = LockedBox<[String]>([])
        let didCancelAgent = LockedBox<Bool>(false)

        let controller = LiveActionController(
            now: { clock.now() },
            onEvent: { event in
                recorder.append(event)
                if case .confirmationResolved(let approved, _) = event {
                    runnerBox.value?.resumeCheckpoint(approved: approved)
                }
            }
        )

        let riskyPlan = makePlan(
            tool: "type_text",
            args: ["text": "Delete all", "submit": true],
            summary: "Submit text",
            commandText: "submit",
            risk: .medium
        )

        let runner = MultiStepAgentRunner(
            observeUI: { UIInspectionSnapshot(appName: "Slack") },
            planTurn: { _, _, _, _, _, _ in .actions([riskyPlan]) },
            executeAction: { plan, _ in
                executedTools.withValue { $0.append(plan.tool) }
                return VoiceActionExecutionOutcome(toastMessage: "Executed")
            },
            sleepMs: { _ in }
        )
        runnerBox.value = runner

        controller.start()
        controller.beginProcessing(command: "submit")

        let task = Task {
            await runner.run(goal: "submit", maxSteps: 3, confirmActions: true) { event in
                switch event {
                case .checkpointRequired(_, _, let plan):
                    controller.enterConfirmation(plan: plan)
                    checkpointArmed.signal()
                case .cancelled:
                    didCancelAgent.value = true
                default:
                    break
                }
            }
        }

        await checkpointArmed.wait()
        clock.advance(by: 0.3)
        controller.handleTranscriptUpdate(makeUpdate(partial: rejectPhrase))

        await task.value
        #expect(recorder.snapshot().contains(.confirmationResolved(approved: false, viaVoice: true)))
        #expect(executedTools.value.isEmpty)
        #expect(didCancelAgent.value == true)
        #expect(controller.phase == .listening)
        #expect(controller.isActive == true)
    }

    @Test("Mouse UI fallback approves and rejects checkpoints with viaVoice == false")
    func mouseUIFallbackApproveAndReject() async {
        // Case A: Mouse approve
        do {
            let clock = TestClock(start: 400.0)
            let recorder = EventRecorder()
            let runnerBox = LockedBox<MultiStepAgentRunner?>(nil)
            let checkpointArmed = AsyncSignal()
            let executedTools = LockedBox<[String]>([])

            let controller = LiveActionController(
                now: { clock.now() },
                onEvent: { event in
                    recorder.append(event)
                    if case .confirmationResolved(let approved, _) = event {
                        runnerBox.value?.resumeCheckpoint(approved: approved)
                    }
                }
            )

            let plan = makePlan(tool: "create_note", args: ["title": "Demo"], summary: "Create note", risk: .medium)
            let runner = MultiStepAgentRunner(
                observeUI: { UIInspectionSnapshot(appName: "Notes") },
                planTurn: { _, step, _, _, _, _ in step == 1 ? .actions([plan]) : .done(message: "Created") },
                executeAction: { p, _ in
                    executedTools.withValue { $0.append(p.tool) }
                    return VoiceActionExecutionOutcome(toastMessage: "Created")
                },
                sleepMs: { _ in }
            )
            runnerBox.value = runner

            controller.start()
            let task = Task {
                await runner.run(goal: "create note", maxSteps: 3, confirmActions: true) { event in
                    if case .checkpointRequired(_, _, let p) = event {
                        controller.enterConfirmation(plan: p)
                        checkpointArmed.signal()
                    }
                }
            }

            await checkpointArmed.wait()
            controller.resolveConfirmationFromUI(approved: true)
            await task.value

            #expect(recorder.snapshot().contains(.confirmationResolved(approved: true, viaVoice: false)))
            #expect(executedTools.value == ["create_note"])
        }

        // Case B: Mouse reject
        do {
            let clock = TestClock(start: 450.0)
            let recorder = EventRecorder()
            let runnerBox = LockedBox<MultiStepAgentRunner?>(nil)
            let checkpointArmed = AsyncSignal()
            let executedTools = LockedBox<[String]>([])

            let controller = LiveActionController(
                now: { clock.now() },
                onEvent: { event in
                    recorder.append(event)
                    if case .confirmationResolved(let approved, _) = event {
                        runnerBox.value?.resumeCheckpoint(approved: approved)
                    }
                }
            )

            let plan = makePlan(tool: "create_note", args: ["title": "Demo"], summary: "Create note", risk: .medium)
            let runner = MultiStepAgentRunner(
                observeUI: { UIInspectionSnapshot(appName: "Notes") },
                planTurn: { _, _, _, _, _, _ in .actions([plan]) },
                executeAction: { p, _ in
                    executedTools.withValue { $0.append(p.tool) }
                    return VoiceActionExecutionOutcome(toastMessage: "Created")
                },
                sleepMs: { _ in }
            )
            runnerBox.value = runner

            controller.start()
            let task = Task {
                await runner.run(goal: "create note", maxSteps: 3, confirmActions: true) { event in
                    if case .checkpointRequired(_, _, let p) = event {
                        controller.enterConfirmation(plan: p)
                        checkpointArmed.signal()
                    }
                }
            }

            await checkpointArmed.wait()
            controller.resolveConfirmationFromUI(approved: false)
            await task.value

            #expect(recorder.snapshot().contains(.confirmationResolved(approved: false, viaVoice: false)))
            #expect(executedTools.value.isEmpty)
            #expect(controller.phase == .listening)
            #expect(controller.isActive == true)
        }
    }

    @Test("Barge-in mid-agent cancels remaining steps immediately and keeps Live Mode active", arguments: [
        "стоп",
        "cancel"
    ])
    func bargeInMidAgentCancelsWithoutExitingLive(bargeInPhrase: String) async {
        let clock = TestClock(start: 500.0)
        let recorder = EventRecorder()
        let runnerBox = LockedBox<MultiStepAgentRunner?>(nil)
        let actingEntered = AsyncSignal()
        let releaseStepOne = AsyncSignal()
        let executedTools = LockedBox<[String]>([])
        let didCancelAgent = LockedBox<Bool>(false)

        let controller = LiveActionController(
            now: { clock.now() },
            onEvent: { event in
                recorder.append(event)
                if case .bargeInCancelled = event {
                    runnerBox.value?.cancel()
                    releaseStepOne.signal()
                }
            }
        )

        let step1Plan = makePlan(tool: "open_app", args: ["name": "Safari"], summary: "Open Safari", risk: .low)
        let step2Plan = makePlan(tool: "scroll", args: ["direction": "down", "amount": 6], summary: "Scroll down", risk: .low)

        let runner = MultiStepAgentRunner(
            observeUI: { UIInspectionSnapshot(appName: "Safari") },
            planTurn: { _, _, _, _, _, _ in .actions([step1Plan, step2Plan]) },
            executeAction: { plan, _ in
                executedTools.withValue { $0.append(plan.tool) }
                if plan.tool == "open_app" {
                    actingEntered.signal()
                    await releaseStepOne.wait()
                }
                return VoiceActionExecutionOutcome(toastMessage: "Ran \(plan.tool)")
            },
            sleepMs: { _ in }
        )
        runnerBox.value = runner

        controller.start()
        controller.beginProcessing(command: "open safari and scroll")

        let task = Task {
            await runner.run(goal: "open safari and scroll", maxSteps: 4, confirmActions: false) { event in
                switch event {
                case .executing(let step, let maxSteps, let plan):
                    controller.beginActing(summary: plan.summary, step: step, maxSteps: maxSteps)
                case .cancelled:
                    didCancelAgent.value = true
                default:
                    break
                }
            }
        }

        await actingEntered.wait()
        #expect(controller.phase == .acting(summary: "Open Safari", step: 1, maxSteps: 4))

        // Streaming barge-in while agent is executing step 1
        controller.handleTranscriptUpdate(makeUpdate(partial: bargeInPhrase))

        await task.value
        #expect(recorder.snapshot().contains(.bargeInCancelled))
        #expect(didCancelAgent.value == true)
        #expect(executedTools.value == ["open_app"])
        #expect(controller.phase == .listening)
        #expect(controller.isActive == true)
    }

    @Test("Smart Esc cancels acting, rejects confirmation, and stops Live Mode only when listening")
    func smartEscapeKeyBehavior() {
        let clock = TestClock(start: 600.0)
        let recorder = EventRecorder()
        let controller = LiveActionController(
            now: { clock.now() },
            onEvent: { recorder.append($0) }
        )

        // Inactive -> not handled
        #expect(controller.handleEscapeKey() == false)

        controller.start()

        // While .acting -> barge-in cancel & stay .listening
        controller.beginActing(summary: "Working", step: 1, maxSteps: 3)
        recorder.clear()
        #expect(controller.handleEscapeKey() == true)
        #expect(recorder.snapshot().contains(.bargeInCancelled))
        #expect(controller.phase == .listening)
        #expect(controller.isActive == true)

        // While .awaitingConfirmation -> reject & stay .listening
        let plan = makePlan(tool: "press_hotkey", args: ["keys": "return"], summary: "Press Enter", risk: .medium)
        controller.enterConfirmation(plan: plan)
        recorder.clear()
        #expect(controller.handleEscapeKey() == true)
        #expect(recorder.snapshot().contains(.confirmationResolved(approved: false, viaVoice: false)))
        #expect(controller.phase == .listening)
        #expect(controller.isActive == true)

        // While .listening -> stops Live Mode (.userHotkey)
        recorder.clear()
        #expect(controller.handleEscapeKey() == true)
        #expect(recorder.snapshot().contains(.stopped(reason: .userHotkey)))
        #expect(controller.phase == .inactive)
        #expect(controller.isActive == false)
    }

    @Test("Fallback silence timer dispatches utterance after 1.1s when no EOU arrives")
    func fallbackSilenceTimerDispatchesWithoutEOU() {
        let clock = TestClock(start: 700.0)
        let recorder = EventRecorder()
        let controller = LiveActionController(
            configuration: LiveActionController.Configuration(silenceFallbackSeconds: 1.1),
            now: { clock.now() },
            onEvent: { recorder.append($0) }
        )

        controller.start()
        recorder.clear()

        // Streaming text with NO EOU event
        controller.handleTranscriptUpdate(makeUpdate(partial: "назад", eou: nil))
        #expect(controller.phase == .listening)

        // Before 1.1s -> NOT dispatched yet
        clock.advance(by: 0.95)
        controller.tick()
        #expect(controller.phase == .listening)
        let dispatchedEarly = recorder.snapshot().contains {
            if case .dispatchCommand = $0 { return true }
            return false
        }
        #expect(dispatchedEarly == false)

        // At >= 1.1s -> dispatches "назад"
        clock.advance(by: 0.2)
        controller.tick()
        #expect(recorder.snapshot().contains(.dispatchCommand("назад")))
        #expect(controller.phase == .processing(command: "назад"))
    }

    @Test("Post-transition cooldown ignores trailing audio within 0.45s and resumes afterwards")
    func postTransitionCooldownSuppressesTrailingWords() {
        let clock = TestClock(start: 800.0)
        let recorder = EventRecorder()
        let controller = LiveActionController(
            configuration: LiveActionController.Configuration(postTransitionCooldownSeconds: 0.45),
            now: { clock.now() },
            onEvent: { recorder.append($0) }
        )

        controller.start()
        controller.beginProcessing(command: "открой сафари")
        controller.completeCommand(
            command: "открой сафари",
            tool: "open_app",
            summary: "Open Safari",
            outcome: "Done",
            succeeded: true
        )
        recorder.clear()

        // Within 0.45s cooldown -> trailing words ignored
        clock.advance(by: 0.20)
        controller.handleTranscriptUpdate(
            makeUpdate(committed: "прокрути вниз", eou: ASREOUEvent(at: 1.0, probability: 0.96))
        )
        #expect(controller.phase == .listening)
        #expect(recorder.snapshot().isEmpty)

        // Past 0.45s cooldown -> dispatches normally
        clock.advance(by: 0.30) // total 0.50s since completeCommand
        controller.handleTranscriptUpdate(
            makeUpdate(committed: "прокрути вниз", eou: ASREOUEvent(at: 1.6, probability: 0.96))
        )
        #expect(recorder.snapshot().contains(.dispatchCommand("прокрути вниз")))
        #expect(controller.phase == .processing(command: "прокрути вниз"))
    }

    @Test("Inactivity auto-stop fires at 240s and stays disabled when timeout is 0")
    func inactivityAutoStop() {
        // Default 240s timeout
        do {
            let clock = TestClock(start: 900.0)
            let recorder = EventRecorder()
            let controller = LiveActionController(
                configuration: LiveActionController.Configuration(inactivityTimeoutSeconds: 240.0),
                now: { clock.now() },
                onEvent: { recorder.append($0) }
            )

            controller.start()
            recorder.clear()

            clock.advance(by: 239.0)
            controller.tick()
            #expect(controller.phase == .listening)
            #expect(controller.isActive == true)

            clock.advance(by: 1.0) // 240.0s total inactivity
            controller.tick()
            #expect(recorder.snapshot().contains(.stopped(reason: .inactivityTimeout)))
            #expect(controller.phase == .inactive)
            #expect(controller.isActive == false)
        }

        // Timeout disabled (0)
        do {
            let clock = TestClock(start: 1200.0)
            let controller = LiveActionController(
                configuration: LiveActionController.Configuration(inactivityTimeoutSeconds: 0),
                now: { clock.now() }
            )

            controller.start()
            clock.advance(by: 1000.0)
            controller.tick()
            #expect(controller.phase == .listening)
            #expect(controller.isActive == true)
        }
    }
}
