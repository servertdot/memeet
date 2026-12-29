import Foundation
import Testing
@testable import MeMeetCore

private final class HoldTestClock: @unchecked Sendable {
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

private final class HoldEventRecorder: @unchecked Sendable {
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

@Suite("Hold UI Element & Live Mode Release")
struct HoldUIElementTests {

    @Test("LiveVoiceClassifier recognizes RU & EN release phrases and rejects negations")
    func testReleaseHoldClassifier() {
        #expect(LiveVoiceClassifier.isReleaseHold("отпусти") == true)
        #expect(LiveVoiceClassifier.isReleaseHold("Отпускай!") == true)
        #expect(LiveVoiceClassifier.isReleaseHold("отпусти кнопку пожалуйста") == true)
        #expect(LiveVoiceClassifier.isReleaseHold("хватит держать") == true)
        #expect(LiveVoiceClassifier.isReleaseHold("не держи") == true)
        #expect(LiveVoiceClassifier.isReleaseHold("release") == true)
        #expect(LiveVoiceClassifier.isReleaseHold("let go please") == true)
        #expect(LiveVoiceClassifier.isReleaseHold("stop holding") == true)

        // Negations & unrelated ambient speech must NOT release
        #expect(LiveVoiceClassifier.isReleaseHold("не отпускай") == false)
        #expect(LiveVoiceClassifier.isReleaseHold("don't release") == false)
        #expect(LiveVoiceClassifier.isReleaseHold("do not let go") == false)
        #expect(LiveVoiceClassifier.isReleaseHold("привет как дела сегодня") == false)
        #expect(LiveVoiceClassifier.isReleaseHold("давай обсудим этот вопрос завтра утром") == false)
    }

    @Test("LiveActionController enters .holding, ignores unrelated speech, and releases immediately on partial 'отпусти'")
    func testLiveHoldAndVoiceRelease() {
        let clock = HoldTestClock()
        let recorder = HoldEventRecorder()
        let controller = LiveActionController(
            configuration: LiveActionController.Configuration(
                postTransitionCooldownSeconds: 0.2,
                maxHoldDurationSeconds: 30.0
            ),
            now: { clock.now() },
            onEvent: { recorder.append($0) }
        )

        controller.start()
        controller.beginHolding(label: "Record Voice")
        #expect(controller.phase == .holding(label: "Record Voice"))
        #expect(LiveActionPhase.holding(label: "Record Voice").isActive == true)

        recorder.clear()
        clock.advance(by: 0.3)

        // Unrelated speech while holding must NOT dispatch commands or release the button
        controller.handleTranscriptUpdate(TranscriptUpdate(
            committedText: "Привет я записываю голосовое",
            partialText: "",
            fullText: "Привет я записываю голосовое",
            committedWords: [],
            eouEvent: ASREOUEvent(at: 1.0, probability: 0.92)
        ))
        #expect(controller.phase == .holding(label: "Record Voice"))
        #expect(recorder.snapshot().isEmpty)

        // Immediate partial release ("отпусти") releases without waiting for EOU/silence
        controller.handleTranscriptUpdate(TranscriptUpdate(
            committedText: "",
            partialText: "отпусти",
            fullText: "отпусти",
            committedWords: [],
            eouEvent: nil
        ))

        #expect(controller.phase == .listening)
        let events = recorder.snapshot()
        #expect(events.contains(.releaseHeldUI(label: "Record Voice", viaVoice: true, timedOut: false)))
        #expect(events.contains(.resetASRSession))
        #expect(events.contains(.phaseChanged(.listening)))
    }

    @Test("LiveActionController releases held UI on Esc, safety timeout, and Live Mode exit")
    func testHoldSafetyReleases() {
        let clock = HoldTestClock()
        let recorder = HoldEventRecorder()
        let controller = LiveActionController(
            configuration: LiveActionController.Configuration(
                postTransitionCooldownSeconds: 0.2,
                maxHoldDurationSeconds: 10.0
            ),
            now: { clock.now() },
            onEvent: { recorder.append($0) }
        )

        // 1. Escape key releases hold and stays in .listening
        controller.start()
        controller.beginHolding(label: "Hold to Confirm")
        recorder.clear()
        #expect(controller.handleEscapeKey() == true)
        #expect(controller.phase == .listening)
        #expect(recorder.snapshot().contains(.releaseHeldUI(label: "Hold to Confirm", viaVoice: false, timedOut: false)))

        // 2. Safety timeout auto-releases hold
        controller.beginHolding(label: "Voice Button")
        recorder.clear()
        clock.advance(by: 10.1)
        controller.tick()
        #expect(controller.phase == .listening)
        #expect(recorder.snapshot().contains(.releaseHeldUI(label: "Voice Button", viaVoice: false, timedOut: true)))

        // 3. Explicit exit while holding emits release BEFORE stopped
        controller.beginHolding(label: "Mic")
        recorder.clear()
        clock.advance(by: 0.5)
        controller.handleTranscriptUpdate(TranscriptUpdate(
            committedText: "выключи лайв",
            partialText: "",
            fullText: "выключи лайв",
            committedWords: [],
            eouEvent: nil
        ))
        #expect(controller.phase == .inactive)
        let exitEvents = recorder.snapshot()
        let releaseIdx = exitEvents.firstIndex(of: .releaseHeldUI(label: "Mic", viaVoice: true, timedOut: false))
        let stoppedIdx = exitEvents.firstIndex(of: .stopped(reason: .voiceCommand))
        #expect(releaseIdx != nil)
        #expect(stoppedIdx != nil)
        if let r = releaseIdx, let s = stoppedIdx {
            #expect(r < s)
        }
    }

    @Test("PartialMatchResolver routes hold commands to hold_ui_element for exact, partial, and alias matches")
    func testPartialMatchResolverHoldRouting() {
        let snapshot = UIInspectionSnapshot(
            appName: "Telegram",
            appBundleId: "ru.keepcoder.Telegram",
            windowTitle: "Chat",
            elements: [
                InspectableUIElement(id: 1, kind: .button, label: "Record Voice"),
                InspectableUIElement(id: 2, kind: .button, label: "Hold to Delete", isSensitive: true),
                InspectableUIElement(id: 3, kind: .button, label: "Record Video")
            ]
        )

        #expect(PartialMatchResolver.isHoldUICommand("зажми кнопку Record Voice") == true)
        #expect(PartialMatchResolver.isHoldUICommand("hold Record Voice") == true)
        #expect(PartialMatchResolver.isHoldUICommand("нажми Record Voice") == false)

        // Exact hold match -> executable hold_ui_element plan
        let exact = PartialMatchResolver.matchOrSuggestAction(
            command: "зажми Record Voice",
            installedApps: [],
            uiSnapshot: snapshot
        )
        #expect(exact?.tool == "hold_ui_element")
        #expect(exact?.risk == .low)
        #expect(exact?.partialMatch == nil)

        // Sensitive hold match -> medium risk
        let sensitive = PartialMatchResolver.matchOrSuggestAction(
            command: "hold Hold to Delete",
            installedApps: [],
            uiSnapshot: snapshot
        )
        #expect(sensitive?.tool == "hold_ui_element")
        #expect(sensitive?.risk == .medium)

        // Partial hold match -> proposal where alternatives are hold_ui_element
        let partial = PartialMatchResolver.matchOrSuggestAction(
            command: "зажми Record",
            installedApps: [],
            uiSnapshot: snapshot
        )
        #expect(partial?.tool == "hold_ui_element")
        #expect(partial?.partialMatch != nil)
        #expect(partial?.partialMatch?.alternatives.allSatisfy { $0.tool == "hold_ui_element" } == true)

        // Learned UI alias invoked with "зажми" produces hold_ui_element
        let alias = LearnedActionAlias(
            id: 1,
            query: "голос",
            queryNorm: "голос",
            tool: "click_ui_element",
            targetTitle: "Record Voice",
            appBundleId: "ru.keepcoder.Telegram"
        )
        let aliasPlan = PartialMatchResolver.resolveLearnedAlias(
            command: "зажми голос",
            aliases: [alias],
            appBundleId: "ru.keepcoder.Telegram",
            installedApps: [],
            uiSnapshot: snapshot
        )
        #expect(aliasPlan?.tool == "hold_ui_element")
    }

    @Test("VoiceActionEngine recognizes hold_ui_element and release_ui_element in prompt and directive parsing")
    func testVoiceActionEngineHoldTools() {
        #expect(VoiceActionEngine.builtInTools.contains("hold_ui_element"))
        #expect(VoiceActionEngine.builtInTools.contains("release_ui_element"))

        let snapshot = UIInspectionSnapshot(
            appName: "Demo",
            elements: [InspectableUIElement(id: 7, kind: .button, label: "Push to Talk")]
        )
        let prompt = VoiceActionEngine.buildToolsPromptSection(
            shortcuts: [],
            mcpTools: [],
            uiSnapshot: snapshot
        )
        #expect(prompt.contains("hold_ui_element"))

        let response = """
        [[ACTION]]
        {"tool": "hold_ui_element", "args": {"id": 7, "label": "Push to Talk"}, "summary": "Зажать Push to Talk"}
        [[/ACTION]]
        """
        let plan = VoiceActionEngine.parseActionDirective(
            from: response,
            commandText: "зажми Push to Talk",
            uiSnapshot: snapshot
        )
        #expect(plan?.tool == "hold_ui_element")
        #expect(plan?.risk == .low)
        #expect(plan?.iconName == "hand.tap.fill")
    }

    @Test("Conversational lead-in stripping, 'таб', 'статистика', current-app scope, and 'пока' exit work offline")
    func testOfflineRoutingSavingsFromRealLog() {
        // 1. Conversational lead-ins + "в текущем приложении" scope flag
        let s1 = PartialMatchResolver.stripConversationalLeadIns("Ага, нажми кнопку «Обновить».")
        #expect(s1.cleaned == "нажми кнопку обновить")
        #expect(s1.preferCurrentAppUI == false)

        let s2 = PartialMatchResolver.stripConversationalLeadIns("В текущем приложении открой настройки.")
        #expect(s2.cleaned == "открой настройки")
        #expect(s2.preferCurrentAppUI == true)

        let s3 = PartialMatchResolver.stripConversationalLeadIns("Я понял, спасибо, закрой настройки.")
        #expect(s3.cleaned == "закрой настройки")

        // Safety: negations and conditional location phrases must NEVER be stripped before local routing
        let neg1 = PartialMatchResolver.stripConversationalLeadIns("Нет, не удаляй")
        #expect(neg1.cleaned == "Нет, не удаляй")
        let neg2 = PartialMatchResolver.stripConversationalLeadIns("Не закрывай")
        #expect(neg2.cleaned == "Не закрывай")
        let neg3 = PartialMatchResolver.stripConversationalLeadIns("No, don't delete")
        #expect(neg3.cleaned == "No, don't delete")
        let loc1 = PartialMatchResolver.stripConversationalLeadIns("В настройках включи тёмную тему")
        #expect(loc1.cleaned == "В настройках включи тёмную тему")
        #expect(loc1.preferCurrentAppUI == false)

        // 2. Real T3 Code UI snapshot -> commands that previously hit LLM now resolve locally
        let t3Snap = UIInspectionSnapshot(
            appName: "T3 Code (Nightly)",
            appBundleId: "com.t3tools.t3code",
            elements: [
                InspectableUIElement(id: 1, kind: .button, label: "Settings"),
                InspectableUIElement(id: 2, kind: .button, label: "Usage"),
                InspectableUIElement(id: 3, kind: .button, label: "Refresh limits"),
                InspectableUIElement(id: 4, kind: .tab, label: "Usage: Cost")
            ]
        )
        let installedApps = [InstalledAppInfo(name: "System Settings", bundlePath: "/System/Applications/System Settings.app")]

        // "В текущем приложении открой настройки." -> clicks in-app Settings instead of launching System Settings
        let settingsPlan = PartialMatchResolver.matchOrSuggestAction(
            command: "В текущем приложении открой настройки.",
            installedApps: installedApps,
            uiSnapshot: t3Snap
        )
        #expect(settingsPlan?.tool == "click_ui_element")
        #expect(settingsPlan?.summary.contains("Settings") == true)

        // Negated destructive command must NEVER accidentally match a "Delete" / "Close" button locally
        let dangerSnap = UIInspectionSnapshot(
            appName: "Demo",
            elements: [
                InspectableUIElement(id: 1, kind: .button, label: "Delete"),
                InspectableUIElement(id: 2, kind: .button, label: "Close")
            ]
        )
        #expect(PartialMatchResolver.matchOrSuggestAction(command: "Нет, не удаляй", installedApps: [], uiSnapshot: dangerSnap) == nil)
        #expect(PartialMatchResolver.matchOrSuggestAction(command: "Не закрывай", installedApps: [], uiSnapshot: dangerSnap) == nil)

        // "Ага, нажми кнопку «Обновить»." -> matches Refresh limits offline
        let refreshPlan = PartialMatchResolver.matchOrSuggestAction(
            command: "Ага, нажми кнопку «Обновить».",
            installedApps: installedApps,
            uiSnapshot: t3Snap
        )
        #expect(refreshPlan?.tool == "click_ui_element")
        #expect(refreshPlan?.partialMatch?.matchedTarget == "Refresh limits" || refreshPlan?.summary.contains("Refresh limits") == true)

        // "Перейди на таб-кост." -> matches Usage: Cost offline
        let costPlan = PartialMatchResolver.matchOrSuggestAction(
            command: "Перейди на таб-кост.",
            installedApps: installedApps,
            uiSnapshot: t3Snap
        )
        #expect(costPlan?.tool == "click_ui_element")
        #expect(costPlan?.partialMatch?.matchedTarget == "Usage: Cost" || costPlan?.summary.contains("Usage: Cost") == true)

        // "Нажми на иконку со статистикой." -> matches Usage offline via synonym
        let usagePlan = PartialMatchResolver.matchOrSuggestAction(
            command: "Нажми на иконку статистику",
            installedApps: installedApps,
            uiSnapshot: t3Snap
        )
        #expect(usagePlan?.tool == "click_ui_element")
        #expect(usagePlan?.summary.contains("Usage") == true)

        // 3. Russian "пока" / "до свидания" exit Live Mode cleanly without LLM call
        #expect(LiveVoiceClassifier.isListeningExit("Пока...") == true)
        #expect(LiveVoiceClassifier.isListeningExit("пока пока") == true)
        #expect(LiveVoiceClassifier.isListeningExit("до свидания") == true)

        // 4. Static tools prompt section contains no volatile clock timestamp (cache-friendly!)
        let staticBlock = VoiceActionEngine.buildStaticToolsPromptSection(shortcuts: [], mcpTools: [])
        #expect(!staticBlock.contains("Current local date & time:"))

        // 5. Bare "Открой настройки." prefers in-app Settings (NOT macOS System Settings),
        //    while explicit "Открой системные настройки." opens macOS System Settings.
        #expect(PartialMatchResolver.matchExplicitAppCommand(command: "Открой настройки.", installedApps: installedApps) == nil)
        let sysSettingsPlan = PartialMatchResolver.matchExplicitAppCommand(
            command: "Открой системные настройки.",
            installedApps: installedApps
        )
        #expect(sysSettingsPlan?.tool == "open_app")
        #expect(sysSettingsPlan?.summary.contains("System Settings") == true)

        let inAppSettings = PartialMatchResolver.matchOrSuggestAction(
            command: "Открой настройки открытого приложения.",
            installedApps: installedApps,
            uiSnapshot: t3Snap
        )
        #expect(inAppSettings?.tool == "click_ui_element")
        #expect(inAppSettings?.summary.contains("Settings") == true)

        // 6. In-app search prefixes catch clean RU/EN commands offline (0 LLM)
        let searchSnap = UIInspectionSnapshot(
            appName: "T3 Code (Nightly)",
            appBundleId: "com.t3tools.t3code",
            elements: [InspectableUIElement(id: 1, kind: .textField, label: "Search")]
        )
        let sPlan1 = MediaAndWindowEngine.matchFastInAppSearchCommand(
            "Введи в поиск environments.",
            appBundleId: "com.t3tools.t3code",
            uiSnapshot: searchSnap
        )
        #expect(sPlan1?.tool == "in_app_search")
        let sPlan2 = MediaAndWindowEngine.matchFastInAppSearchCommand(
            "Type in search environments",
            appBundleId: "com.t3tools.t3code",
            uiSnapshot: searchSnap
        )
        #expect(sPlan2?.tool == "in_app_search")

        // 7. Verb-at-end and English labels containing "and" extract cleanly for deep_ax
        #expect(PartialMatchResolver.extractUIQuery(from: "Thread details выбери вкладку.", allowBare: true)?.query == "thread details")
        #expect(PartialMatchResolver.extractUIQuery(from: "Выбери project defaults and overrides", allowBare: true)?.query == "project defaults and overrides")

        // 9. Exact match on both button "Settings" and menu "App → Settings…" resolves immediately to the button
        let dupSettingsSnap = UIInspectionSnapshot(
            appName: "T3 Code (Nightly)",
            elements: [
                InspectableUIElement(id: 1, kind: .button, label: "Settings"),
                InspectableUIElement(id: 2, kind: .menuItem, label: "T3 Code (Nightly) → Settings…", menuPath: ["T3 Code (Nightly)", "Settings…"])
            ]
        )
        if case .exact(let chosen) = PartialMatchResolver.resolveUIElements(query: "настройки", in: dupSettingsSnap) {
            #expect(chosen.id == 1)
            #expect(chosen.kind == .button)
        } else {
            Issue.record("Expected direct exact match to window Settings button instead of confirmation prompt")
        }
    }
}

@Suite("Smart Dictation Text Insertion & Overlap Deduplication")
struct SmartTextInsertionFormatterTests {

    private func apply(_ plan: SmartInsertionPlan, to existing: String) -> String {
        var result = existing
        if plan.deleteCharsBeforeCaret > 0 {
            let dropCount = min(plan.deleteCharsBeforeCaret, result.count)
            result.removeLast(dropCount)
        }
        result += plan.textToInsert
        return result
    }

    @Test("Empty field or start of new line inserts text verbatim")
    func testEmptyAndNewline() {
        let emptyCtx = FocusedCaretContext(isEditable: true, textBeforeCaret: "")
        #expect(SmartTextInsertionFormatter.prepareInsertion(newText: "Привет мир.", context: emptyCtx).textToInsert == "Привет мир.")

        let newlineCtx = FocusedCaretContext(isEditable: true, textBeforeCaret: "Первая строка\n")
        #expect(SmartTextInsertionFormatter.prepareInsertion(newText: "Вторая строка.", context: newlineCtx).textToInsert == "Вторая строка.")
    }

    @Test("Granola-style: bare word without space or punctuation gets '. ' separator")
    func testAutoPeriodAfterBareWord() {
        let before = "Я сейчас занят"
        let ctx = FocusedCaretContext(isEditable: true, textBeforeCaret: before)
        let plan = SmartTextInsertionFormatter.prepareInsertion(newText: "Напишу позже.", context: ctx)

        #expect(plan.deleteCharsBeforeCaret == 0)
        #expect(plan.textToInsert == ". Напишу позже.")
        #expect(apply(plan, to: before) == "Я сейчас занят. Напишу позже.")

        // Also capitalizes lowercase raw dictation after injected period
        let lowerPlan = SmartTextInsertionFormatter.prepareInsertion(newText: "напишу позже", context: ctx)
        #expect(apply(lowerPlan, to: before) == "Я сейчас занят. Напишу позже")
    }

    @Test("Existing sentence punctuation without space adds only a single space (never doubles period)")
    func testSingleSpaceAfterExistingPunctuation() {
        let cases: [(String, String, String)] = [
            ("Привет.", "Как дела?", "Привет. Как дела?"),
            ("Привет!", "Как дела?", "Привет! Как дела?"),
            ("Привет?", "Всё хорошо.", "Привет? Всё хорошо."),
            ("Привет,", "как дела?", "Привет, как дела?")
        ]

        for (before, spoken, expected) in cases {
            let ctx = FocusedCaretContext(isEditable: true, textBeforeCaret: before)
            let plan = SmartTextInsertionFormatter.prepareInsertion(newText: spoken, context: ctx)
            #expect(plan.deleteCharsBeforeCaret == 0)
            #expect(apply(plan, to: before) == expected)
        }
    }

    @Test("Word followed by trailing space continues the sentence with lowercase first letter")
    func testContinuationAfterTrailingSpace() {
        let before = "Мне нужно купить "
        let ctx = FocusedCaretContext(isEditable: true, textBeforeCaret: before)
        let plan = SmartTextInsertionFormatter.prepareInsertion(newText: "Молоко и хлеб.", context: ctx)

        #expect(plan.deleteCharsBeforeCaret == 0)
        #expect(plan.textToInsert == "молоко и хлеб.")
        #expect(apply(plan, to: before) == "Мне нужно купить молоко и хлеб.")

        // Preserves acronyms and camelCase brands
        let acronymPlan = SmartTextInsertionFormatter.prepareInsertion(newText: "API для проекта.", context: ctx)
        #expect(apply(acronymPlan, to: before) == "Мне нужно купить API для проекта.")

        let brandPlan = SmartTextInsertionFormatter.prepareInsertion(newText: "TinyASR работает быстро.", context: ctx)
        #expect(apply(brandPlan, to: before) == "Мне нужно купить TinyASR работает быстро.")

        // Preserves English "I" / "I'm" while lowercasing regular English words
        let enBefore = "I think "
        let enCtx = FocusedCaretContext(isEditable: true, textBeforeCaret: enBefore)
        #expect(apply(SmartTextInsertionFormatter.prepareInsertion(newText: "I should go.", context: enCtx), to: enBefore) == "I think I should go.")
        #expect(apply(SmartTextInsertionFormatter.prepareInsertion(newText: "I'm ready.", context: enCtx), to: enBefore) == "I think I'm ready.")
        #expect(apply(SmartTextInsertionFormatter.prepareInsertion(newText: "We should go.", context: enCtx), to: enBefore) == "I think we should go.")
    }

    @Test("Comma followed by space keeps casing untouched (per user preference)")
    func testCommaPlusSpaceDoesNotLowercase() {
        let before = "Привет, "
        let ctx = FocusedCaretContext(isEditable: true, textBeforeCaret: before)
        let plan = SmartTextInsertionFormatter.prepareInsertion(newText: "Как дела?", context: ctx)
        #expect(apply(plan, to: before) == "Привет, Как дела?")
    }

    @Test("Overlap deduplication seamlessly merges repeated lead-in phrases without duplicating")
    func testOverlapDeduplication() {
        // 1. Exact user scenario: no trailing space
        let before1 = "мне нужно купить"
        let plan1 = SmartTextInsertionFormatter.prepareInsertion(
            newText: "Мне нужно купить молоко и хлеб.",
            context: FocusedCaretContext(isEditable: true, textBeforeCaret: before1)
        )
        #expect(plan1.overlapRemovedWords == 3)
        #expect(plan1.deleteCharsBeforeCaret == 0)
        #expect(apply(plan1, to: before1) == "мне нужно купить молоко и хлеб.")

        // 2. Same scenario with trailing space
        let before2 = "Мне нужно купить "
        let plan2 = SmartTextInsertionFormatter.prepareInsertion(
            newText: "Мне нужно купить молоко и хлеб.",
            context: FocusedCaretContext(isEditable: true, textBeforeCaret: before2)
        )
        #expect(plan2.overlapRemovedWords == 3)
        #expect(plan2.deleteCharsBeforeCaret == 0)
        #expect(apply(plan2, to: before2) == "Мне нужно купить молоко и хлеб.")

        // 3. Previous dictation ended with a stray period ("Мне нужно купить.")
        let before3 = "Мне нужно купить."
        let plan3 = SmartTextInsertionFormatter.prepareInsertion(
            newText: "Мне нужно купить молоко и хлеб.",
            context: FocusedCaretContext(isEditable: true, textBeforeCaret: before3)
        )
        #expect(plan3.overlapRemovedWords == 3)
        #expect(plan3.deleteCharsBeforeCaret == 1)
        #expect(apply(plan3, to: before3) == "Мне нужно купить молоко и хлеб.")

        // 4. Suffix of a longer sentence overlaps prefix of new dictation
        let before4 = "Вчера я подумал, что мне нужно купить"
        let plan4 = SmartTextInsertionFormatter.prepareInsertion(
            newText: "Мне нужно купить молоко.",
            context: FocusedCaretContext(isEditable: true, textBeforeCaret: before4)
        )
        #expect(plan4.overlapRemovedWords == 3)
        #expect(apply(plan4, to: before4) == "Вчера я подумал, что мне нужно купить молоко.")

        // 5. Overlap followed by comma in new utterance
        let before5 = "мне нужно купить "
        let plan5 = SmartTextInsertionFormatter.prepareInsertion(
            newText: "Мне нужно купить, наверное, молоко.",
            context: FocusedCaretContext(isEditable: true, textBeforeCaret: before5)
        )
        #expect(plan5.overlapRemovedWords == 3)
        #expect(apply(plan5, to: before5) == "мне нужно купить, наверное, молоко.")

        // 6. Single-word field extended by re-speaking that word
        let before6 = "Мне "
        let plan6 = SmartTextInsertionFormatter.prepareInsertion(
            newText: "Мне нужно купить молоко.",
            context: FocusedCaretContext(isEditable: true, textBeforeCaret: before6)
        )
        #expect(plan6.overlapRemovedWords == 1)
        #expect(apply(plan6, to: before6) == "Мне нужно купить молоко.")

        // 7. Pure duplicate -> no-op (does not double-paste)
        let before7 = "Мне нужно купить."
        let plan7 = SmartTextInsertionFormatter.prepareInsertion(
            newText: "Мне нужно купить.",
            context: FocusedCaretContext(isEditable: true, textBeforeCaret: before7)
        )
        #expect(plan7.isNoOp == true)
    }

    @Test("Multi-word field does NOT falsely deduplicate a single colliding word between sentences")
    func testNoFalseSingleWordOverlap() {
        let before = "У нас есть тест"
        let ctx = FocusedCaretContext(isEditable: true, textBeforeCaret: before)
        let plan = SmartTextInsertionFormatter.prepareInsertion(newText: "Тест прошёл успешно.", context: ctx)

        #expect(plan.overlapRemovedWords == 0)
        #expect(apply(plan, to: before) == "У нас есть тест. Тест прошёл успешно.")
    }

    @Test("Opening brackets, disabled smart formatting, and mid-word caret behave safely")
    func testSpecialCharactersAndGuards() {
        // Opening bracket: attach directly
        let parenCtx = FocusedCaretContext(isEditable: true, textBeforeCaret: "Список (")
        #expect(SmartTextInsertionFormatter.prepareInsertion(newText: "молоко", context: parenCtx).textToInsert == "молоко")

        // Terminal / excluded input (allowSmartFormatting == false): untouched
        let termCtx = FocusedCaretContext(isEditable: true, textBeforeCaret: "git commit", allowSmartFormatting: false)
        #expect(SmartTextInsertionFormatter.prepareInsertion(newText: "status", context: termCtx).textToInsert == "status")

        // Mid-word/before-word caret: does not inject a period in front of next word's letters
        let midCtx = FocusedCaretContext(isEditable: true, textBeforeCaret: "Привет", charAfterCaret: "м")
        let midPlan = SmartTextInsertionFormatter.prepareInsertion(newText: "Большой", context: midCtx)
        #expect(midPlan.textToInsert == " большой ")
    }
}
