import Foundation

/// Output decision of the zero-LLM single-hotkey smart router.
public enum SmartRouteDecision: Equatable, Sendable {
    case dictate(confidence: Float)
    case fastLocalAction(plan: VoiceActionPlan, confidence: Float)
    case voiceCommand(reason: String, confidence: Float)
}

/// High-precision local semantic intent router powered by `TextEmbeddingProvider`
/// (`intfloat/multilingual-e5-small` via CoreML ANE).
///
/// Provides two capabilities:
/// 1. `matchFastLocalAction`: zero-LLM instant execution for unambiguous macOS actions
///    (`open_app`, `toggle_mute`, `run_shortcut`).
/// 2. `classifySingleHotkey`: context-aware single-hotkey classifier deciding whether a spoken
///    utterance is normal dictation, a fast local action, or an LLM voice command.
public final class LocalIntentRouter: @unchecked Sendable {
    public static let commonMacApps: [String] = [
        "Safari",
        "Telegram",
        "Slack",
        "Notes",
        "Reminders",
        "Calendar",
        "Terminal",
        "Finder",
        "Mail",
        "Messages",
        "Zoom",
        "Google Chrome",
        "Arc",
        "Cursor",
        "Visual Studio Code",
        "Xcode",
        "Spotify",
        "Music",
        "System Settings"
    ]

    public static let defaultWakePrefixes: [String] = [
        "эй мимит",
        "эй мемит",
        "hey memeet",
        "ми мит",
        "мимит",
        "мемит",
        "memeet",
        "агент",
        "команда",
        "command",
        "agent"
    ]

    // Canonical macOS app -> Russian & English spoken aliases
    private static let appAliases: [String: [String]] = [
        "Safari": ["сафари", "safari"],
        "Telegram": ["телеграм", "телеграмм", "телегу", "телега", "тг", "telegram"],
        "Slack": ["слэк", "слак", "slack"],
        "Notes": ["заметки", "заметках", "ноутс", "notes", "apple notes"],
        "Reminders": ["напоминания", "напоминаниях", "reminders", "apple reminders"],
        "Calendar": ["календарь", "календаре", "calendar"],
        "Terminal": ["терминал", "терминале", "консоль", "terminal"],
        "Finder": ["файндер", "финдер", "проводник", "finder"],
        "Mail": ["почта", "почту", "мейл", "mail"],
        "Messages": ["сообщения", "аймесседж", "messages", "imessage"],
        "Zoom": ["зум", "zoom"],
        "Google Chrome": ["хром", "гугл хром", "chrome", "google chrome"],
        "Arc": ["арк", "arc"],
        "Cursor": ["курсор", "cursor"],
        "Visual Studio Code": ["вс код", "вскод", "vs code", "vscode", "visual studio code"],
        "Xcode": ["икскод", "xcode"],
        "Spotify": ["спотифай", "spotify"],
        "Music": ["музыка", "музыку", "music", "apple music"],
        "System Settings": ["системные настройки", "настройки системы", "настройки мака", "system settings"]
    ]

    // Open / launch verbs required before matching open_app
    private static let openAppVerbs: [String] = [
        "открой",
        "открыть",
        "откроешь",
        "запусти",
        "запустить",
        "переключись на",
        "переключись в",
        "переключись",
        "переключи на",
        "перейди в",
        "open",
        "launch",
        "switch to"
    ]

    // Verbs indicating shortcut execution
    private static let shortcutVerbs: [String] = [
        "запусти",
        "выполни",
        "включи",
        "шорткат",
        "быструю команду",
        "команду",
        "run",
        "start",
        "trigger",
        "execute",
        "shortcut"
    ]

    // Keywords that indicate text generation, scheduling, notes/reminders creation, or meeting Q&A
    // (must NOT be hijacked by fast local actions)
    private static let fastActionBlockedKeywords: [String] = [
        "напоминание",
        "напоминания",
        "напомни",
        "reminder",
        "remind",
        "заметк",
        "note",
        "созвон",
        "встреч",
        "митинг",
        "meeting",
        "перепиши",
        "перефразируй",
        "исправь",
        "rewrite",
        "rephrase",
        "переведи",
        "перевод",
        "translate",
        "ответь",
        "reply",
        "respond",
        "завтра",
        "послезавтра",
        "tomorrow",
        "yesterday",
        "напиши",
        "составь",
        "запиши",
        "создай",
        "добавь",
        "суммар",
        "резюме",
        "объясни",
        "summarize",
        "summary",
        "explain",
        "write",
        "draft",
        "create"
    ]

    // Keywords that indicate numeric volume control (should go to set_volume via LLM, not toggle_mute)
    private static let volumeNumericKeywords: [String] = [
        "громкост",
        "потише",
        "погромче",
        "тише",
        "громче",
        "процент",
        "volume",
        "louder",
        "quieter",
        "percent"
    ]

    private static let toggleMutePhrases: [String] = [
        "выключи звук",
        "включи звук",
        "без звука",
        "убери звук",
        "отключи звук",
        "mute audio",
        "unmute audio",
        "toggle mute",
        "mute sound"
    ]

    // MARK: - Semantic Prototypes for Single-Hotkey Classification

    private static let rewritePrototypes: [String] = [
        "перепиши этот текст короче и понятнее",
        "сделай текст более официально и вежливо",
        "исправь грамматику и опечатки в этом тексте",
        "переведи этот текст на английский язык",
        "переведи выделенный фрагмент на русский",
        "сократи этот абзац в краткий список",
        "напиши вежливый ответ на это сообщение",
        "улучши стиль и убери воду из текста",
        "rewrite this text to be shorter and clearer",
        "make this sound more professional and polite",
        "fix grammar and spelling mistakes in this text",
        "translate this selection into English",
        "translate this text to Russian",
        "summarize this paragraph into concise bullet points",
        "write a polite reply to this message"
    ]

    private static let meetingQueryPrototypes: [String] = [
        "что мы решили на последнем созвоне",
        "какие задачи поставили на встрече с командой",
        "напомни итоги вчерашнего митинга",
        "кто отвечает за релиз по итогам созвона",
        "сделай краткое саммари последней встречи",
        "о чём мы договаривались на созвоне на прошлой неделе",
        "what did we decide in the last meeting",
        "what were the action items from our call",
        "summarize yesterday's team meeting",
        "who owns the release from our last sync",
        "remind me what we agreed on during the call"
    ]

    private static let actionCommandPrototypes: [String] = [
        "открой приложение телеграм на маке",
        "создай напоминание позвонить клиенту завтра утром",
        "добавь заметку в заметки с итогами встречи",
        "выключи звук на компьютере",
        "поставь громкость системы на пятьдесят процентов",
        "запусти шорткат рабочий режим",
        "открой сайт в браузере",
        "open the Telegram application",
        "create a reminder to call the client tomorrow morning",
        "create a new note in Apple Notes",
        "mute system audio volume",
        "set system volume to fifty percent",
        "run my morning routine shortcut",
        "open this link in the browser"
    ]

    private static let composeCommandPrototypes: [String] = [
        "напиши вежливое письмо коллеге о переносе встречи",
        "составь короткий ответ клиенту по срокам",
        "придумай три варианта заголовка для письма",
        "write a polite email to my colleague about rescheduling",
        "draft a short reply to the client about the timeline",
        "generate a quick status update message"
    ]

    private static let dictationPrototypes: [String] = [
        "привет, давай созвонимся завтра в три часа дня",
        "спасибо большое, я уже посмотрел задачу и скоро отвечу",
        "нужно проверить логи на продакшене перед релизом",
        "отправил тебе обновлённый документ, посмотри пожалуйста",
        "сегодня успеем закрыть два бага и подготовить сборку",
        "хорошо, договорились, тогда напишу тебе ближе к вечеру",
        "я сейчас на встрече, перезвоню через двадцать минут",
        "отличная идея, давай обсудим детали завтра утром",
        "пока ничего критичного не нашли, тестирование идёт по плану",
        "hi, let's catch up tomorrow afternoon around three",
        "thanks a lot, I checked the issue and will get back to you soon",
        "we need to check production logs before shipping the release",
        "I sent you the updated document, please take a look when you can",
        "sounds good, I will message you later this evening",
        "I am currently in a meeting and will call you back in twenty minutes",
        "great idea, let's go over the details tomorrow morning"
    ]

    private let embedder: any TextEmbeddingProvider
    private let cacheLock = NSLock()
    private var passageCache: [String: [Float]] = [:]

    public init(embedder: any TextEmbeddingProvider) {
        self.embedder = embedder
    }

    /// Precomputes and caches prototype embeddings on a background thread if desired.
    public func warmUp() {
        _ = embeddings(for: Self.rewritePrototypes)
        _ = embeddings(for: Self.meetingQueryPrototypes)
        _ = embeddings(for: Self.actionCommandPrototypes)
        _ = embeddings(for: Self.composeCommandPrototypes)
        _ = embeddings(for: Self.dictationPrototypes)
        _ = embeddings(for: Self.toggleMutePhrases)
    }

    // MARK: - A. Fast Offline Local Action Router

    /// Attempts to match a concise spoken command to a deterministic local macOS action
    /// (`toggle_mute`, `run_shortcut`, or `open_app`) with zero LLM roundtrip.
    public func matchFastLocalAction(
        command: String,
        shortcuts: [String],
        installedApps: [String] = LocalIntentRouter.commonMacApps
    ) -> (plan: VoiceActionPlan, confidence: Float)? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized = Self.normalizeText(trimmed)
        let words = normalized.split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= 9 else { return nil }

        let hasOpenVerb = Self.hasOpenVerb(in: normalized, words: words)

        // Block text-generation / reminder / note / meeting / date commands,
        // while still allowing simple 2-3 word "открой заметки" / "open notes" app launches.
        if Self.containsBlockedFastActionKeyword(normalized: normalized, words: words, hasOpenVerb: hasOpenVerb) {
            return nil
        }

        guard let queryVec = embedder.embedQuery(trimmed) else {
            return nil
        }

        struct Candidate {
            let id: String
            let tool: String
            let args: [String: Any]
            let summary: String
            let risk: VoiceActionRisk
            let semanticScore: Float
            let isExplicitExactMatch: Bool
            let exactMatchLength: Int
        }

        var candidates: [Candidate] = []

        // 1. toggle_mute candidate (skip if numeric volume adjustment)
        if !Self.looksLikeNumericVolumeCommand(normalized: normalized) {
            let muteScore = maxSimilarity(query: queryVec, passages: Self.toggleMutePhrases)
            let exactMute = Self.toggleMutePhrases.contains { normalized == $0 }
            candidates.append(Candidate(
                id: "toggle_mute",
                tool: "toggle_mute",
                args: [:],
                summary: L10n.tr("Toggle system audio mute", ru: "Переключить звук системы"),
                risk: .low,
                semanticScore: muteScore,
                isExplicitExactMatch: exactMute,
                exactMatchLength: exactMute ? normalized.count : 0
            ))
        }

        // 2. Apple Shortcuts candidates
        let hasShortcutVerb = Self.hasShortcutVerb(in: normalized, words: words)
        var seenShortcuts = Set<String>()
        for rawName in shortcuts {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let normName = Self.normalizeText(name)
            guard !normName.isEmpty, seenShortcuts.insert(normName).inserted else { continue }

            let passages = [
                name,
                "запусти \(name)",
                "включи \(name)",
                "run shortcut \(name)"
            ]
            var score = maxSimilarity(query: queryVec, passages: passages)

            let literalMatch = normName.count >= 2 && Self.containsPhrase(normName, in: normalized)
            if literalMatch {
                // Boost slightly when spoken text literally contains the user's shortcut name
                score = min(1.0, score + (hasShortcutVerb ? 0.06 : 0.03))
            }

            candidates.append(Candidate(
                id: "run_shortcut::\(normName)",
                tool: "run_shortcut",
                args: ["name": name],
                summary: L10n.tr("Run shortcut: \(name)", ru: "Запустить шорткат: \(name)"),
                risk: .medium,
                semanticScore: score,
                isExplicitExactMatch: literalMatch && (hasShortcutVerb || normalized == normName),
                exactMatchLength: literalMatch ? normName.count : 0
            ))
        }

        // 3. macOS App launch candidates (ONLY when command includes an open/launch verb)
        if hasOpenVerb {
            let canonicalApps = Self.deduplicatedAppList(installedApps)
            for appName in canonicalApps {
                let normApp = Self.normalizeText(appName)
                let aliases = Self.aliasesForApp(appName)
                let aliasFragment = aliases.prefix(4).joined(separator: " / ")
                let passages = [
                    "открой \(appName) / open \(appName) / \(aliasFragment)",
                    "запусти \(aliasFragment)"
                ]
                let score = maxSimilarity(query: queryVec, passages: passages)

                let matchedAliasLen = Self.longestMatchingAliasLength(aliases: aliases, in: normalized, words: words)
                let exactAppMatch = matchedAliasLen > 0

                candidates.append(Candidate(
                    id: "open_app::\(normApp)",
                    tool: "open_app",
                    args: ["name": appName],
                    summary: L10n.tr("Open \(appName)", ru: "Открыть \(appName)"),
                    risk: .low,
                    semanticScore: score,
                    isExplicitExactMatch: exactAppMatch,
                    exactMatchLength: matchedAliasLen
                ))
            }
        }

        guard !candidates.isEmpty else { return nil }

        // Sort candidates: prefer explicit exact matches when score >= 0.80, otherwise highest semantic score
        let sorted = candidates.sorted { lhs, rhs in
            let lhsStrongExact = lhs.isExplicitExactMatch && lhs.semanticScore >= 0.80
            let rhsStrongExact = rhs.isExplicitExactMatch && rhs.semanticScore >= 0.80
            if lhsStrongExact != rhsStrongExact {
                return lhsStrongExact
            }
            if lhsStrongExact && rhsStrongExact && lhs.exactMatchLength != rhs.exactMatchLength {
                return lhs.exactMatchLength > rhs.exactMatchLength
            }
            return lhs.semanticScore > rhs.semanticScore
        }

        let best = sorted[0]
        let runnerUpScore: Float = sorted.count > 1 ? sorted[1].semanticScore : 0.0
        let margin = best.semanticScore - runnerUpScore

        // E5 InfoNCE cosine similarities are tightly scaled (unrelated ~0.79-0.83, strong match ~0.87-0.94).
        let passesHighConfidence = (best.semanticScore >= 0.87 && margin >= 0.018)
            || (best.semanticScore >= 0.84 && margin >= 0.028)
        let passesExplicitExact = best.isExplicitExactMatch && best.semanticScore >= 0.80

        guard passesHighConfidence || passesExplicitExact else {
            return nil
        }

        let rawArgsData = (try? JSONSerialization.data(withJSONObject: best.args)) ?? Data("{}".utf8)
        let previews: [VoiceActionArgPreview] = best.args.keys.sorted().compactMap { key in
            guard let val = best.args[key] else { return nil }
            let rendered = "\(val)".trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rendered.isEmpty else { return nil }
            return VoiceActionArgPreview(key: key, value: rendered)
        }

        let plan = VoiceActionPlan(
            tool: best.tool,
            rawArgumentsData: rawArgsData,
            argumentPreviews: previews,
            summary: best.summary,
            commandText: trimmed,
            risk: best.risk,
            referencedMeetings: []
        )

        return (plan: plan, confidence: best.semanticScore)
    }

    // MARK: - A2. Fast Offline UI Element & Menu Bar Matcher (Chrome / macOS Accessibility)

    /// Matches concise UI interaction commands ("нажми Отправить", "переключись на вкладку GitHub",
    /// "закрой вкладку", "click Reload") directly against the frontmost window's Accessibility elements
    /// and Menu Bar using CoreML E5 (~2-10 ms offline, zero cloud latency).
    public func matchFastUIElement(
        command: String,
        uiSnapshot: UIInspectionSnapshot
    ) -> (plan: VoiceActionPlan, confidence: Float)? {
        guard !uiSnapshot.isEmpty else { return nil }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized = Self.normalizeText(trimmed)
        let words = normalized.split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= 8 else { return nil }

        guard UIInspectorEngine.looksLikeUICommand(trimmed) else { return nil }
        guard !Self.containsBlockedFastActionKeyword(normalized: normalized, words: words, hasOpenVerb: false) else { return nil }

        let targetPhrase = Self.stripUILeadingVerbs(from: normalized)
        guard !targetPhrase.isEmpty else { return nil }

        guard let targetVec = embedder.embedQuery(targetPhrase),
              let fullVec = embedder.embedQuery(trimmed) else {
            return nil
        }

        let wantsTab = normalized.contains("вкладк") || normalized.contains("таб") || words.contains("tab")
        let wantsMenu = normalized.contains("меню") || normalized.contains("экспорт") || normalized.contains("печать")
            || words.contains("menu") || words.contains("export") || words.contains("print")

        struct UICandidate {
            let element: InspectableUIElement
            let score: Float
            let isLiteralMatch: Bool
            let matchLength: Int
        }

        var scored: [UICandidate] = []
        scored.reserveCapacity(uiSnapshot.elements.count)

        for el in uiSnapshot.elements {
            let leafLabel = el.menuPath.last ?? el.label
            let normFull = Self.normalizeText(el.label)
            let normLeaf = Self.normalizeText(leafLabel)
            guard !normLeaf.isEmpty else { continue }

            let passages = normFull == normLeaf ? [leafLabel] : [leafLabel, el.label]
            let sTarget = maxSimilarity(query: targetVec, passages: passages)
            let sFull = maxSimilarity(query: fullVec, passages: passages)
            var score = max(sTarget, sFull)

            // Role-alignment boost when user explicitly said "вкладка / tab" or "меню / export"
            if wantsTab && (el.kind == .tab || normLeaf.contains("tab") || normLeaf.contains("вкладк")) {
                score = min(1.0, score + 0.025)
            } else if wantsMenu && el.kind == .menuItem {
                score = min(1.0, score + 0.02)
            }

            // Literal containment boost:
            // - Exact leaf/full match is always strong.
            // - For menu items, NEVER auto-match partial substrings unless user explicitly asked for a menu
            //   (prevents "Выбери select" -> "Edit → Select All" and "at Right Details" -> "Move & Resize → Right"!).
            // - Never treat short leaf labels embedded inside longer multi-word queries as literal matches.
            let exactLeaf = normLeaf == targetPhrase || normFull == targetPhrase
            let allowSubstringForElement = (el.kind != .menuItem) || wantsMenu
            let containsTarget = allowSubstringForElement
                && targetPhrase.count >= 4
                && (normLeaf.contains(targetPhrase) || normFull.contains(targetPhrase))
            let isLiteral = exactLeaf || containsTarget
            if exactLeaf {
                score = min(1.0, score + 0.06)
            } else if containsTarget {
                score = min(1.0, score + 0.03)
            }

            scored.append(UICandidate(
                element: el,
                score: score,
                isLiteralMatch: isLiteral,
                matchLength: exactLeaf ? normLeaf.count + 100 : (containsTarget ? targetPhrase.count : normLeaf.count)
            ))
        }

        guard !scored.isEmpty else { return nil }
        scored.sort { lhs, rhs in
            let lLit = lhs.isLiteralMatch && lhs.score >= 0.84
            let rLit = rhs.isLiteralMatch && rhs.score >= 0.84
            if lLit != rLit { return lLit }
            if lLit && rLit && lhs.matchLength != rhs.matchLength {
                return lhs.matchLength > rhs.matchLength
            }
            return lhs.score > rhs.score
        }

        let best = scored[0]
        let runnerUp: Float = scored.count > 1 ? scored[1].score : 0.0
        let margin = best.score - runnerUp

        // Never blindly click a menu item on pure semantic similarity unless exact or user said "menu".
        if best.element.kind == .menuItem && !wantsMenu {
            let bestLeaf = Self.normalizeText(best.element.menuPath.last ?? best.element.label)
            if bestLeaf != targetPhrase && Self.normalizeText(best.element.label) != targetPhrase {
                return nil
            }
        }

        let passesSemantic = best.score >= 0.88 && margin >= 0.024
        let passesLiteral = best.isLiteralMatch && best.score >= 0.84 && margin >= 0.015

        guard passesSemantic || passesLiteral else {
            return nil
        }

        let isHoldIntent = PartialMatchResolver.isHoldUICommand(trimmed)
        let el = best.element
        let useHoldTool = isHoldIntent && el.kind != .menuItem
        let tool = useHoldTool ? "hold_ui_element" : ((el.kind == .menuItem) ? "trigger_menu_item" : "click_ui_element")
        var argsDict: [String: Any] = ["id": el.id]
        if el.kind == .menuItem {
            argsDict["path"] = el.label
        } else {
            argsDict["label"] = el.label
        }
        let rawArgs = (try? JSONSerialization.data(withJSONObject: argsDict)) ?? Data("{}".utf8)
        let previews = [
            VoiceActionArgPreview(
                key: el.kind == .menuItem ? "menu" : el.kind.promptTag,
                value: el.label
            )
        ]
        let summary: String
        if useHoldTool {
            summary = L10n.tr("Hold \"\(el.label)\"", ru: "Зажать «\(el.label)»")
        } else if el.kind == .menuItem {
            summary = L10n.tr("Menu: \(el.label)", ru: "Меню: \(el.label)")
        } else {
            summary = L10n.tr("Click \"\(el.label)\"", ru: "Нажать «\(el.label)»")
        }

        let plan = VoiceActionPlan(
            tool: tool,
            rawArgumentsData: rawArgs,
            argumentPreviews: previews,
            summary: summary,
            commandText: trimmed,
            risk: el.isSensitive ? .medium : .low,
            referencedMeetings: []
        )
        return (plan: plan, confidence: best.score)
    }

    private static func stripUILeadingVerbs(from normalized: String) -> String {
        let prefixes = [
            "зажми на кнопку ", "зажми кнопку ", "зажми на ", "зажми по ", "зажми ",
            "зажать кнопку ", "зажать на ", "зажать ",
            "удерживай кнопку ", "удерживай на ", "удерживай ",
            "удержи кнопку ", "удержи на ", "удержи ",
            "подержи кнопку ", "подержи на ", "подержи ",
            "press and hold the button ", "press and hold button ", "press and hold the ", "press and hold ",
            "hold down the button ", "hold down button ", "hold down the ", "hold down ",
            "hold the button ", "hold button ", "hold on ", "hold the ", "hold ",
            "long press the button ", "long press button ", "long press the ", "long press ",
            "переключись на вкладку ", "переключи на вкладку ", "перейди на вкладку ", "перейди во вкладку ",
            "переключись на таб ", "переключи на таб ", "перейди на таб ", "перейди в таб ", "открой таб ", "таб ",
            "переключись на ", "переключи на ", "перейди на ", "перейди в ",
            "нажми на кнопку ", "нажми кнопку ", "нажми на иконку ", "нажми иконку ", "нажми на ", "нажми ",
            "кликни по кнопке ", "кликни на кнопку ", "кликни кнопку ", "кликни на ", "кликни по ", "кликни ",
            "выбери пункт меню ", "выбери в меню ", "выбери ", "открой ",
            "switch to tab ", "go to tab ", "select tab ", "open tab ",
            "click on the button ", "click the button ", "click button ", "click on ", "click the ", "click ",
            "press the button ", "press button ", "press the ", "press ",
            "tap on ", "tap the ", "tap ", "select menu ", "select "
        ]
        for p in prefixes {
            if normalized.hasPrefix(p) {
                let rem = String(normalized.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
                if !rem.isEmpty { return rem }
            }
        }
        return normalized
    }

    // MARK: - B. Smart Single-Hotkey Classifier

    /// Classifies a spoken utterance triggered by a single universal hotkey into:
    /// `.dictate`, `.fastLocalAction`, or `.voiceCommand` by combining wake prefixes,
    /// negative-feedback examples, screen/selection context, and semantic prototypes.
    public func classifySingleHotkey(
        text: String,
        context: SmartContextSnapshot,
        shortcuts: [String],
        negativeExamples: [[Float]] = [],
        wakePrefixes: [String] = LocalIntentRouter.defaultWakePrefixes,
        installedApps: [String] = LocalIntentRouter.commonMacApps
    ) -> SmartRouteDecision {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .dictate(confidence: 1.0)
        }

        // Signal 1: Explicit wake prefix ("мимит ...", "агент ...", "hey memeet ...", "command ...")
        let wake = Self.stripWakePrefix(from: trimmed, wakePrefixes: wakePrefixes)
        if wake.matched {
            if !wake.remainder.isEmpty,
               let fast = matchFastLocalAction(
                   command: wake.remainder,
                   shortcuts: shortcuts,
                   installedApps: installedApps
               ) {
                return .fastLocalAction(plan: fast.plan, confidence: max(fast.confidence, 0.95))
            }
            return .voiceCommand(reason: "wake_prefix", confidence: 0.98)
        }

        guard let queryVec = embedder.embedQuery(trimmed) else {
            return .dictate(confidence: 0.5)
        }

        let hasSelection = !context.selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let wordCount = Self.normalizeText(trimmed).split(separator: " ").count

        // Signal 2: Negative feedback guard (user previously clicked "Paste as text" on a similar phrase)
        if context.hasEditableInput && !hasSelection && !negativeExamples.isEmpty {
            for neg in negativeExamples {
                if SemanticEmbedder.cosineSimilarity(queryVec, neg) >= 0.85 {
                    return .dictate(confidence: 0.95)
                }
            }
        }

        // Signal 3: Screen Context + Semantic Prototype Classification
        let rewriteScore = maxSimilarity(query: queryVec, passages: Self.rewritePrototypes)
        let meetingScore = maxSimilarity(query: queryVec, passages: Self.meetingQueryPrototypes)
        let actionScore = maxSimilarity(query: queryVec, passages: Self.actionCommandPrototypes)
        let composeScore = maxSimilarity(query: queryVec, passages: Self.composeCommandPrototypes)
        let dictationScore = maxSimilarity(query: queryVec, passages: Self.dictationPrototypes)

        // Case 1: No editable text field focused
        if !context.hasEditableInput {
            if let fast = matchFastLocalAction(
                command: trimmed,
                shortcuts: shortcuts,
                installedApps: installedApps
            ) {
                return .fastLocalAction(plan: fast.plan, confidence: fast.confidence)
            }

            let bestRewriteOrReply = max(rewriteScore, composeScore)
            if hasSelection && bestRewriteOrReply >= 0.76 && bestRewriteOrReply > dictationScore {
                return .voiceCommand(reason: "rewrite_readonly_selection", confidence: bestRewriteOrReply)
            }

            let bestCommand = max(max(meetingScore, actionScore), bestRewriteOrReply)
            if bestCommand >= 0.78 && bestCommand > dictationScore {
                let reason: String
                if meetingScore == bestCommand {
                    reason = "meeting_query"
                } else if actionScore == bestCommand {
                    reason = "action_command"
                } else {
                    reason = "rewrite_or_compose"
                }
                return .voiceCommand(reason: reason, confidence: bestCommand)
            }

            return .dictate(confidence: max(dictationScore, 0.5))
        }

        // Case 2: Editable text field focused WITH selected text
        if hasSelection {
            let transformScore = max(rewriteScore, composeScore)
            if wordCount <= 14 && transformScore >= 0.79 && (transformScore - dictationScore) >= 0.02 {
                return .voiceCommand(reason: "rewrite_selection", confidence: transformScore)
            }
            return .dictate(confidence: max(dictationScore, 0.5))
        }

        // Case 3: Editable text field focused, NO selection (strict guard against false triggers)
        if wordCount <= 5,
           let fast = matchFastLocalAction(
               command: trimmed,
               shortcuts: shortcuts,
               installedApps: installedApps
           ),
           fast.confidence >= 0.89 {
            return .fastLocalAction(plan: fast.plan, confidence: fast.confidence)
        }

        let focusedCommandScore = max(max(meetingScore, actionScore), composeScore)
        if wordCount <= 12 && focusedCommandScore >= 0.86 && (focusedCommandScore - dictationScore) >= 0.05 {
            let reason: String
            if meetingScore == focusedCommandScore {
                reason = "meeting_query"
            } else if actionScore == focusedCommandScore {
                reason = "action_command"
            } else {
                reason = "compose_command"
            }
            return .voiceCommand(reason: reason, confidence: focusedCommandScore)
        }

        return .dictate(confidence: max(dictationScore, 0.5))
    }

    // MARK: - Fast Zero-LLM Navigation Action Matcher

    private enum FastNavigationActionKind: Sendable {
        case scroll(direction: String, amount: Int)
        case pressHotkey(keys: String)
        case toggleMute
    }

    private struct FastNavigationSpec: Sendable {
        let kind: FastNavigationActionKind
        let summaryEn: String
        let summaryRu: String
        let risk: VoiceActionRisk
    }

    private static let fastNavigationMultiStepConjunctions: Set<String> = [
        "и",
        "затем",
        "потом",
        "после",
        "and",
        "then"
    ]

    private static let fastNavigationBlockedVerbs: Set<String> = [
        "напиши",
        "написать",
        "введи",
        "ввести",
        "создай",
        "создать",
        "добавь",
        "добавить",
        "запиши",
        "записать",
        "напомни",
        "напомнить",
        "переведи",
        "перевести",
        "перепиши",
        "переписать",
        "составь",
        "ответь",
        "суммаризируй",
        "type",
        "write",
        "create",
        "remind",
        "translate",
        "rewrite",
        "summarize",
        "draft"
    ]

    private static let fastNavigationPoliteWords: Set<String> = [
        "пожалуйста",
        "please"
    ]

    private static let fastNavigationLookup: [String: FastNavigationSpec] = {
        let entries: [([String], FastNavigationSpec)] = [
            (
                [
                    "прокрути вниз",
                    "прокрутить вниз",
                    "листай вниз",
                    "скролл вниз",
                    "вниз",
                    "ниже",
                    "пролистай вниз",
                    "прокрути немного вниз",
                    "прокрути чуть вниз",
                    "scroll down",
                    "scroll slightly down"
                ],
                FastNavigationSpec(
                    kind: .scroll(direction: "down", amount: 6),
                    summaryEn: "Scroll down",
                    summaryRu: "Прокрутить вниз",
                    risk: .low
                )
            ),
            (
                [
                    "прокрути вверх",
                    "прокрутить вверх",
                    "листай вверх",
                    "скролл вверх",
                    "вверх",
                    "выше",
                    "пролистай вверх",
                    "прокрути немного вверх",
                    "прокрути чуть вверх",
                    "scroll up",
                    "scroll slightly up"
                ],
                FastNavigationSpec(
                    kind: .scroll(direction: "up", amount: 6),
                    summaryEn: "Scroll up",
                    summaryRu: "Прокрутить вверх",
                    risk: .low
                )
            ),
            (
                [
                    "прокрути влево",
                    "прокрутить влево",
                    "листай влево",
                    "пролистай влево",
                    "скролл влево",
                    "scroll left"
                ],
                FastNavigationSpec(
                    kind: .scroll(direction: "left", amount: 6),
                    summaryEn: "Scroll left",
                    summaryRu: "Прокрутить влево",
                    risk: .low
                )
            ),
            (
                [
                    "прокрути вправо",
                    "прокрутить вправо",
                    "листай вправо",
                    "пролистай вправо",
                    "скролл вправо",
                    "scroll right"
                ],
                FastNavigationSpec(
                    kind: .scroll(direction: "right", amount: 6),
                    summaryEn: "Scroll right",
                    summaryRu: "Прокрутить вправо",
                    risk: .low
                )
            ),
            (
                [
                    "страница вниз",
                    "страницу вниз",
                    "page down"
                ],
                FastNavigationSpec(
                    kind: .pressHotkey(keys: "pagedown"),
                    summaryEn: "Page down",
                    summaryRu: "Страница вниз",
                    risk: .low
                )
            ),
            (
                [
                    "страница вверх",
                    "страницу вверх",
                    "page up"
                ],
                FastNavigationSpec(
                    kind: .pressHotkey(keys: "pageup"),
                    summaryEn: "Page up",
                    summaryRu: "Страница вверх",
                    risk: .low
                )
            ),
            (
                [
                    "назад",
                    "вернись назад",
                    "go back",
                    "back"
                ],
                FastNavigationSpec(
                    kind: .pressHotkey(keys: "cmd+["),
                    summaryEn: "Go back",
                    summaryRu: "Назад",
                    risk: .low
                )
            ),
            (
                [
                    "вперед",
                    "вперёд",
                    "go forward",
                    "forward"
                ],
                FastNavigationSpec(
                    kind: .pressHotkey(keys: "cmd+]"),
                    summaryEn: "Go forward",
                    summaryRu: "Вперёд",
                    risk: .low
                )
            ),
            (
                [
                    "новая вкладка",
                    "открой новую вкладку",
                    "new tab",
                    "open new tab"
                ],
                FastNavigationSpec(
                    kind: .pressHotkey(keys: "cmd+t"),
                    summaryEn: "New tab",
                    summaryRu: "Новая вкладка",
                    risk: .low
                )
            ),
            (
                [
                    "закрой вкладку",
                    "закрыть вкладку",
                    "close tab"
                ],
                FastNavigationSpec(
                    kind: .pressHotkey(keys: "cmd+w"),
                    summaryEn: "Close tab",
                    summaryRu: "Закрыть вкладку",
                    risk: .low
                )
            ),
            (
                [
                    "нажми энтер",
                    "нажми enter",
                    "энтер",
                    "нажми ввод",
                    "press enter",
                    "press return",
                    "hit enter"
                ],
                FastNavigationSpec(
                    kind: .pressHotkey(keys: "return"),
                    summaryEn: "Press Enter",
                    summaryRu: "Нажать Enter",
                    risk: .medium
                )
            ),
            (
                [
                    "нажми эскейп",
                    "нажми escape",
                    "эскейп",
                    "press escape",
                    "press esc"
                ],
                FastNavigationSpec(
                    kind: .pressHotkey(keys: "escape"),
                    summaryEn: "Press Escape",
                    summaryRu: "Нажать Escape",
                    risk: .low
                )
            ),
            (
                [
                    "скопируй",
                    "копировать",
                    "copy"
                ],
                FastNavigationSpec(
                    kind: .pressHotkey(keys: "cmd+c"),
                    summaryEn: "Copy",
                    summaryRu: "Копировать",
                    risk: .low
                )
            ),
            (
                [
                    "вставь",
                    "вставить",
                    "paste"
                ],
                FastNavigationSpec(
                    kind: .pressHotkey(keys: "cmd+v"),
                    summaryEn: "Paste",
                    summaryRu: "Вставить",
                    risk: .low
                )
            ),
            (
                [
                    "отмени ввод",
                    "отменить действие",
                    "верни как было",
                    "undo"
                ],
                FastNavigationSpec(
                    kind: .pressHotkey(keys: "cmd+z"),
                    summaryEn: "Undo",
                    summaryRu: "Отменить действие",
                    risk: .low
                )
            ),
            (
                [
                    "выключи звук",
                    "включи звук",
                    "без звука",
                    "убери звук",
                    "отключи звук",
                    "mute",
                    "unmute",
                    "mute audio",
                    "unmute audio",
                    "toggle mute",
                    "mute sound"
                ],
                FastNavigationSpec(
                    kind: .toggleMute,
                    summaryEn: "Toggle system audio mute",
                    summaryRu: "Переключить звук системы",
                    risk: .low
                )
            )
        ]

        var table: [String: FastNavigationSpec] = [:]
        table.reserveCapacity(entries.reduce(0) { $0 + $1.0.count })
        for (phrases, spec) in entries {
            for phrase in phrases {
                let key = normalizeNavigationText(phrase)
                if !key.isEmpty {
                    table[key] = spec
                }
            }
        }
        return table
    }()

    /// Pure, deterministic, zero-LLM matcher for concise RU/EN navigation, editing, and mute commands
    /// (works even when the CoreML embedder is unavailable).
    ///
    /// Rejects multi-step phrases (containing conjunctions like "и", "затем", "потом", "and", "then"),
    /// text-composition verbs ("напиши", "введи", "type", "write", ...), commands outside 1...6 words,
    /// and Live-mode voice control phrases ("отмена", "cancel", "стоп", "stop").
    public static func matchFastNavigationAction(command: String) -> VoiceActionPlan? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized = normalizeNavigationText(trimmed)
        let words = normalized.split(separator: " ").map(String.init)
        guard (1...6).contains(words.count) else { return nil }

        for word in words {
            if fastNavigationMultiStepConjunctions.contains(word) || fastNavigationBlockedVerbs.contains(word) {
                return nil
            }
        }

        let matchedSpec: FastNavigationSpec?
        if let direct = fastNavigationLookup[normalized] {
            matchedSpec = direct
        } else {
            var strippedWords = words
            while let first = strippedWords.first, fastNavigationPoliteWords.contains(first) {
                strippedWords.removeFirst()
            }
            while let last = strippedWords.last, fastNavigationPoliteWords.contains(last) {
                strippedWords.removeLast()
            }
            guard !strippedWords.isEmpty else { return nil }
            let candidate = strippedWords.joined(separator: " ")
            matchedSpec = fastNavigationLookup[candidate]
        }

        guard let spec = matchedSpec else { return nil }

        let tool: String
        let args: [String: Any]
        switch spec.kind {
        case let .scroll(direction, amount):
            tool = "scroll"
            args = ["direction": direction, "amount": amount]
        case let .pressHotkey(keys):
            tool = "press_hotkey"
            args = ["keys": keys]
        case .toggleMute:
            tool = "toggle_mute"
            args = [:]
        }

        let rawArgsData = (try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])) ?? Data("{}".utf8)
        let previews: [VoiceActionArgPreview] = args.keys.sorted().compactMap { key in
            guard let val = args[key] else { return nil }
            let rendered = "\(val)".trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rendered.isEmpty else { return nil }
            return VoiceActionArgPreview(key: key, value: rendered)
        }

        return VoiceActionPlan(
            tool: tool,
            rawArgumentsData: rawArgsData,
            argumentPreviews: previews,
            summary: L10n.tr(spec.summaryEn, ru: spec.summaryRu),
            commandText: trimmed,
            risk: spec.risk,
            referencedMeetings: []
        )
    }

    private static func normalizeNavigationText(_ text: String) -> String {
        normalizeText(text).replacingOccurrences(of: "ё", with: "е")
    }

    // MARK: - Wake Prefix Utility

    /// Strips a leading wake word/prefix (case-insensitive, tolerating trailing punctuation) if present.
    public static func stripWakePrefix(
        from text: String,
        wakePrefixes: [String] = LocalIntentRouter.defaultWakePrefixes
    ) -> (matched: Bool, remainder: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "") }

        let sortedPrefixes = wakePrefixes
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }

        for prefix in sortedPrefixes {
            guard let matchRange = trimmed.range(of: prefix, options: [.anchored, .caseInsensitive]) else {
                continue
            }
            // Require word boundary after prefix (end of string, space, or punctuation)
            if matchRange.upperBound < trimmed.endIndex {
                let nextScalar = trimmed[matchRange.upperBound].unicodeScalars.first
                if let nextScalar, CharacterSet.alphanumerics.contains(nextScalar) {
                    continue
                }
            }

            let rawRemainder = String(trimmed[matchRange.upperBound...])
            let cleanRemainder = rawRemainder.trimmingCharacters(
                in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.:;-—!?"))
            )
            return (true, cleanRemainder)
        }

        return (false, trimmed)
    }

    // MARK: - Embedding Cache Helpers

    private func embeddings(for passages: [String]) -> [[Float]] {
        passages.compactMap { passageEmbedding(for: $0) }
    }

    private func passageEmbedding(for passage: String) -> [Float]? {
        cacheLock.lock()
        if let cached = passageCache[passage] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        guard let vec = embedder.embedPassage(passage) else {
            return nil
        }

        cacheLock.lock()
        passageCache[passage] = vec
        cacheLock.unlock()
        return vec
    }

    private func maxSimilarity(query: [Float], passages: [String]) -> Float {
        var best: Float = -1.0
        for passage in passages {
            guard let vec = passageEmbedding(for: passage) else { continue }
            let sim = SemanticEmbedder.cosineSimilarity(query, vec)
            if sim > best {
                best = sim
            }
        }
        return best > -1.0 ? best : 0.0
    }

    // MARK: - Text Normalization & Guard Helpers

    private static func normalizeText(_ text: String) -> String {
        let lower = text.lowercased()
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(lower.unicodeScalars.count)
        var lastWasSpace = true

        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                scalars.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace {
                scalars.append(" ")
                lastWasSpace = true
            }
        }
        if scalars.last == " " {
            scalars.removeLast()
        }
        return String(String.UnicodeScalarView(scalars))
    }

    private static func containsPhrase(_ phrase: String, in normalizedText: String) -> Bool {
        guard !phrase.isEmpty else { return false }
        let paddedText = " \(normalizedText) "
        let paddedPhrase = " \(phrase) "
        return paddedText.contains(paddedPhrase)
    }

    private static func hasOpenVerb(in normalized: String, words: [String]) -> Bool {
        for verb in openAppVerbs {
            if verb.contains(" ") {
                if containsPhrase(verb, in: normalized) { return true }
            } else if words.contains(verb) {
                return true
            }
        }
        return false
    }

    private static func hasShortcutVerb(in normalized: String, words: [String]) -> Bool {
        for verb in shortcutVerbs {
            if verb.contains(" ") {
                if containsPhrase(verb, in: normalized) { return true }
            } else if words.contains(verb) {
                return true
            }
        }
        return false
    }

    private static func looksLikeNumericVolumeCommand(normalized: String) -> Bool {
        if normalized.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) }) {
            return true
        }
        for kw in volumeNumericKeywords where normalized.contains(kw) {
            return true
        }
        return false
    }

    private static func containsBlockedFastActionKeyword(
        normalized: String,
        words: [String],
        hasOpenVerb: Bool
    ) -> Bool {
        // Allow concise explicit app-open commands for Notes / Reminders apps
        // (e.g. "открой заметки", "open notes", "открой напоминания", "open reminders")
        let isSimpleOpenNotesOrReminders: Bool = {
            guard hasOpenVerb, words.count <= 3 else { return false }
            let allowedTargets: Set<String> = ["заметки", "notes", "напоминания", "reminders"]
            return words.contains(where: { allowedTargets.contains($0) })
        }()

        for kw in fastActionBlockedKeywords {
            if isSimpleOpenNotesOrReminders && (kw == "заметк" || kw == "note" || kw == "напоминания" || kw == "reminder" || kw == "remind") {
                continue
            }
            if kw.count <= 4 {
                if words.contains(where: { $0 == kw || $0.hasPrefix(kw) }) {
                    return true
                }
            } else if normalized.contains(kw) {
                return true
            }
        }
        return false
    }

    private static func deduplicatedAppList(_ apps: [String]) -> [String] {
        let hasSystemSettings = apps.contains { $0.caseInsensitiveCompare("System Settings") == .orderedSame }
        var seen = Set<String>()
        var result: [String] = []

        for raw in apps {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            // Avoid Settings vs System Settings margin collision
            if hasSystemSettings && trimmed.caseInsensitiveCompare("Settings") == .orderedSame {
                continue
            }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private static func aliasesForApp(_ appName: String) -> [String] {
        var result: [String] = [normalizeText(appName)]
        if let mapped = appAliases[appName] {
            for alias in mapped {
                let norm = normalizeText(alias)
                if !norm.isEmpty && !result.contains(norm) {
                    result.append(norm)
                }
            }
        }
        return result
    }

    private static func longestMatchingAliasLength(
        aliases: [String],
        in normalized: String,
        words: [String]
    ) -> Int {
        var bestLen = 0
        for alias in aliases where !alias.isEmpty {
            if alias.contains(" ") {
                if containsPhrase(alias, in: normalized) {
                    bestLen = max(bestLen, alias.count)
                }
            } else if words.contains(alias) {
                bestLen = max(bestLen, alias.count)
            }
        }
        return bestLen
    }
}
