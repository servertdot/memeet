import Foundation
import AppKit

/// Metadata about an installed or running macOS application discovered on disk.
public struct InstalledAppInfo: Equatable, Sendable {
    public let name: String
    public let bundlePath: String?
    public let bundleIdentifier: String?

    public init(
        name: String,
        bundlePath: String? = nil,
        bundleIdentifier: String? = nil
    ) {
        self.name = name
        self.bundlePath = bundlePath
        self.bundleIdentifier = bundleIdentifier
    }
}

public enum PartialMatchTier: Int, Comparable, Sendable {
    case fuzzy = 1
    case substring = 2
    case wordBoundary = 3
    case prefixWord = 4
    case exact = 5

    public static func < (lhs: PartialMatchTier, rhs: PartialMatchTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum AppResolutionResult: Equatable, Sendable {
    case exact(InstalledAppInfo)
    case partial([InstalledAppInfo])
    case none
}

public enum UIElementResolutionResult: Equatable, Sendable {
    case exact(InspectableUIElement)
    case partial([InspectableUIElement])
    case none
}

public enum ShortcutResolutionResult: Equatable, Sendable {
    case exact(String)
    case partial([String])
    case none
}

/// Discovers installed macOS applications and performs exact, substring, word-boundary,
/// bilingual alias, Cyrillic-to-Latin transliteration, and fuzzy matching across:
/// - Installed / running macOS apps (`open_app`)
/// - Active window UI controls & Menu Bar items (`click_ui_element`, `trigger_menu_item`)
/// - Installed Apple Shortcuts (`run_shortcut`)
///
/// Exact unambiguous matches can execute immediately; partial/substring/ambiguous matches
/// produce a confirmation `VoiceActionPlan` with up to 4 ranked candidates so the user can
/// approve by voice ("Да" / "Второй") or click.
public enum PartialMatchResolver {

    // MARK: - App Discovery Cache

    private final class AppCacheBox: @unchecked Sendable {
        let lock = NSLock()
        var apps: [InstalledAppInfo] = []
        var updatedAt: TimeInterval = 0
    }

    private static let appCache = AppCacheBox()
    private static let cacheTTLSeconds: TimeInterval = 30.0

    /// Returns cached installed macOS applications, refreshing from standard application
    /// directories and `NSWorkspace.shared.runningApplications` when stale.
    public static func cachedInstalledApps(forceRefresh: Bool = false) -> [InstalledAppInfo] {
        let now = ProcessInfo.processInfo.systemUptime
        appCache.lock.lock()
        let isValid = !forceRefresh && !appCache.apps.isEmpty && (now - appCache.updatedAt) < cacheTTLSeconds
        let existing = appCache.apps
        appCache.lock.unlock()

        if isValid {
            return existing
        }

        let fresh = discoverInstalledApps()
        appCache.lock.lock()
        appCache.apps = fresh
        appCache.updatedAt = now
        appCache.lock.unlock()
        return fresh
    }

    /// Scans standard macOS app folders (`/Applications`, `~/Applications`, `/System/Applications`,
    /// `/System/Library/CoreServices/Applications`) plus currently running regular apps.
    public static func discoverInstalledApps() -> [InstalledAppInfo] {
        let fm = FileManager.default
        let homeApps = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        let searchRoots = [
            "/Applications",
            homeApps,
            "/System/Applications",
            "/System/Applications/Utilities",
            "/System/Library/CoreServices/Applications"
        ]

        var seen = Set<String>()
        var results: [InstalledAppInfo] = []

        for rootPath in searchRoots {
            scanAppDirectory(rootPath, depth: 0, maxDepth: 2, fm: fm, seen: &seen, into: &results)
        }

        // Also include currently running apps (e.g. launched from build/ or custom locations)
        for running in NSWorkspace.shared.runningApplications {
            guard running.activationPolicy == .regular || running.bundleURL?.pathExtension.lowercased() == "app" else {
                continue
            }
            let rawName: String
            if let url = running.bundleURL, url.pathExtension.lowercased() == "app" {
                rawName = url.deletingPathExtension().lastPathComponent
            } else if let localized = running.localizedName, !localized.isEmpty {
                rawName = localized
            } else {
                continue
            }
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                results.append(InstalledAppInfo(
                    name: trimmed,
                    bundlePath: running.bundleURL?.path,
                    bundleIdentifier: running.bundleIdentifier
                ))
            }
        }

        return results
    }

    private static func scanAppDirectory(
        _ dirPath: String,
        depth: Int,
        maxDepth: Int,
        fm: FileManager,
        seen: inout Set<String>,
        into results: inout [InstalledAppInfo]
    ) {
        guard depth <= maxDepth else { return }
        guard let entries = try? fm.contentsOfDirectory(atPath: dirPath) else { return }

        for entry in entries {
            guard !entry.hasPrefix(".") else { continue }
            let fullPath = (dirPath as NSString).appendingPathComponent(entry)

            if entry.lowercased().hasSuffix(".app") {
                let appName = String(entry.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !appName.isEmpty else { continue }
                let key = appName.lowercased()
                if seen.insert(key).inserted {
                    results.append(InstalledAppInfo(name: appName, bundlePath: fullPath))
                }
                continue
            }

            if depth < maxDepth {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: fullPath, isDirectory: &isDir), isDir.boolValue {
                    // Never descend inside bundles or backup directories
                    let lower = entry.lowercased()
                    if lower.contains(".app") || lower.hasSuffix(".bundle") || lower.hasSuffix(".framework") {
                        continue
                    }
                    scanAppDirectory(fullPath, depth: depth + 1, maxDepth: maxDepth, fm: fm, seen: &seen, into: &results)
                }
            }
        }
    }

    // MARK: - Bilingual Aliases & Synonyms

    private static let appAliases: [String: [String]] = [
        "сафари": ["safari"],
        "телеграм": ["telegram"],
        "телеграмм": ["telegram"],
        "телегу": ["telegram"],
        "телега": ["telegram"],
        "тг": ["telegram"],
        "слэк": ["slack"],
        "слак": ["slack"],
        "заметки": ["notes", "apple notes"],
        "заметках": ["notes"],
        "ноутс": ["notes"],
        "напоминания": ["reminders", "apple reminders"],
        "календарь": ["calendar"],
        "терминал": ["terminal"],
        "консоль": ["terminal"],
        "файндер": ["finder"],
        "финдер": ["finder"],
        "проводник": ["finder"],
        "почта": ["mail"],
        "почту": ["mail"],
        "мейл": ["mail"],
        "сообщения": ["messages"],
        "аймесседж": ["messages", "imessage"],
        "зум": ["zoom"],
        "хром": ["google chrome", "chrome"],
        "гугл хром": ["google chrome", "chrome"],
        "арк": ["arc"],
        "курсор": ["cursor"],
        "вс код": ["visual studio code", "vscode"],
        "вскод": ["visual studio code", "vscode"],
        "vscode": ["visual studio code"],
        "vs code": ["visual studio code"],
        "икскод": ["xcode"],
        "спотифай": ["spotify"],
        "споти": ["spotify"],
        "музыка": ["music", "apple music"],
        "музыку": ["music", "apple music"],
        "системные настройки": ["system settings"],
        "настройки системы": ["system settings"],
        "настройки мака": ["system settings"],
        "обсидиан": ["obsidian"],
        "фигма": ["figma"],
        "фигму": ["figma"],
        "клод": ["claude"],
        "клауд": ["claude"],
        "чатгпт": ["chatgpt"],
        "чат джипити": ["chatgpt"],
        "ноушен": ["notion"],
        "ношен": ["notion"],
        "дискорд": ["discord"],
        "брейв": ["brave browser", "brave"],
        "фаерфокс": ["firefox"],
        "файрфокс": ["firefox"],
        "лиса": ["firefox"],
        "гости": ["ghostty"],
        "гостти": ["ghostty"],
        "оллама": ["ollama"],
        "лм студио": ["lm studio"],
        "орбстак": ["orbstack"],
        "т3": ["t3 code", "t3"],
        "т3 код": ["t3 code"],
        "т три": ["t3 code", "t3"],
        "т три код": ["t3 code"],
        "битварден": ["bitwarden"],
        "анки": ["anki"],
        "обс": ["obs"],
        "блендер": ["blender"],
        "гранола": ["granola"],
        "антигравити": ["antigravity"],
        "ватсап": ["whatsapp"],
        "вотсап": ["whatsapp"],
        "впн": ["vpn"],
        "форк": ["fork"],
        "алакрити": ["alacritty"],
        "аллакрити": ["alacritty"]
    ]

    private static let uiSynonyms: [String: [String]] = [
        "настройки": ["settings", "preferences"],
        "настройку": ["settings", "preferences"],
        "параметры": ["settings", "preferences"],
        "поиск": ["search", "find"],
        "найти": ["search", "find"],
        "статистика": ["usage", "stats", "statistics", "analytics"],
        "статистику": ["usage", "stats", "statistics", "analytics"],
        "использование": ["usage"],
        "лимиты": ["limits", "usage"],
        "стоимость": ["cost", "billing", "usage"],
        "кост": ["cost"],
        "внешний вид": ["appearance"],
        "оформление": ["appearance"],
        "темы": ["themes", "appearance"],
        "расширенные": ["advanced"],
        "дополнительно": ["advanced"],
        "плей": ["play", "playback"],
        "играть": ["play"],
        "воспроизвести": ["play"],
        "воспроизведение": ["playback", "play"],
        "пауза": ["pause"],
        "паузу": ["pause"],
        "следующий": ["next"],
        "дальше": ["next"],
        "предыдущий": ["previous"],
        "лайк": ["like", "liked"],
        "любимые": ["liked", "favorites", "favourite"],
        "любимые треки": ["liked songs", "liked"],
        "избранное": ["favorites", "liked", "starred", "saved"],
        "нравится": ["like", "liked"],
        "плейлист": ["playlist"],
        "плейлисты": ["playlists", "playlist"],
        "библиотека": ["library", "your library"],
        "медиатека": ["library", "your library"],
        "главная": ["home"],
        "домой": ["home"],
        "шафл": ["shuffle"],
        "перемешать": ["shuffle"],
        "повтор": ["repeat"],
        "очередь": ["queue"],
        "отправить": ["send", "submit"],
        "сохранить": ["save"],
        "обнови": ["refresh", "reload", "update"],
        "обновить": ["refresh", "reload", "update"],
        "перезагрузить": ["reload", "refresh"],
        "закрыть": ["close"],
        "закрой": ["close"],
        "удалить": ["delete", "remove"],
        "профиль": ["profile", "account"],
        "аккаунт": ["account", "profile"],
        "уведомления": ["notifications"],
        "история": ["history"],
        "закладки": ["bookmarks"],
        "загрузки": ["downloads"],
        "файл": ["file"],
        "правка": ["edit"],
        "вид": ["view"],
        "окно": ["window"],
        "вкладка": ["tab"],
        "вкладки": ["tabs", "tab"],
        "экспорт": ["export"],
        "печать": ["print"]
    ]

    private static let currentAppScopePrefixes: [String] = [
        "в текущем приложении ",
        "в этом приложении ",
        "в этом окне ",
        "в активном окне ",
        "в открытом приложении ",
        "тут в приложении ",
        "in this app ",
        "in the current app ",
        "in current app ",
        "in this window "
    ]

    private static let conversationalLeadInPhrases: [String] = [
        // Multi-word Russian preambles (never strip negations like "нет"/"не"!)
        "я понял спасибо ", "я понял ", "понял спасибо ", "понятно спасибо ",
        "ну давай ", "хорошо давай ", "окей давай ", "ок давай ", "так давай ", "ладно давай ",
        "а теперь ", "а можно ", "можешь ", "давай пожалуйста ",
        // Single-word Russian preambles
        "ага ", "угу ", "ну ", "ок ", "окей ", "давай ", "ладно ", "хорошо ",
        "понял ", "понятно ", "спасибо ", "так ", "короче ", "слушай ", "смотри ",
        "пожалуйста ", "теперь ", "отлично ", "супер ", "классно ",
        // Multi-word English preambles (never strip negations like "no"/"don't"!)
        "got it thanks ", "got it ", "thank you ", "all right ", "okay now ", "can you ", "could you ",
        // Single-word English preambles
        "okay ", "ok ", "alright ", "thanks ", "well ", "so ", "now ", "hey ", "please ", "yeah ", "yep ", "sure ", "great "
    ]

    private static let currentAppScopeSuffixes: [String] = [
        " открытого приложения",
        " текущего приложения",
        " этого приложения",
        " активного приложения",
        " этого окна",
        " активного окна",
        " of this app",
        " of current app",
        " in this app",
        " in current app"
    ]

    /// Strips conversational preambles (e.g. `"Ага, нажми кнопку Обновить"` -> `"нажми кнопку Обновить"`,
    /// `"В текущем приложении открою настройки"` -> `"открою настройки"`, `preferCurrentAppUI: true`)
    /// so offline matchers catch natural spoken commands without wasting an LLM roundtrip.
    public static func stripConversationalLeadIns(_ command: String) -> (cleaned: String, preferCurrentAppUI: Bool) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", false) }

        var working = normalize(trimmed)
        guard !working.isEmpty else { return (trimmed, false) }

        var preferCurrentAppUI = false
        var changed = true
        var passes = 0

        while changed && passes < 5 {
            changed = false
            passes += 1

            for scope in currentAppScopePrefixes {
                if working.hasPrefix(scope) {
                    let rem = String(working.dropFirst(scope.count)).trimmingCharacters(in: .whitespaces)
                    if !rem.isEmpty {
                        working = rem
                        preferCurrentAppUI = true
                        changed = true
                        break
                    }
                }
            }
            if changed { continue }

            for suffix in currentAppScopeSuffixes {
                if working.hasSuffix(suffix) {
                    let rem = String(working.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                    if !rem.isEmpty {
                        working = rem
                        preferCurrentAppUI = true
                        changed = true
                        break
                    }
                }
            }
            if changed { continue }

            for lead in conversationalLeadInPhrases {
                if working.hasPrefix(lead) {
                    let rem = String(working.dropFirst(lead.count)).trimmingCharacters(in: .whitespaces)
                    if !rem.isEmpty {
                        working = rem
                        changed = true
                        break
                    }
                }
            }
        }

        if working == normalize(trimmed) {
            return (trimmed, preferCurrentAppUI)
        }
        return (working, preferCurrentAppUI)
    }

    private static let openAppVerbPrefixes: [String] = [
        "открой приложение ", "открыть приложение ", "запусти приложение ", "запустить приложение ",
        "открой программу ", "запусти программу ", "переключись на приложение ", "перейди в приложение ",
        "переключись на ", "переключись в ", "переключи на ", "перейди в ", "зайди в ",
        "открой ", "открыть ", "откроешь ", "запусти ", "запустить ",
        "open app ", "open application ", "launch app ", "switch to app ",
        "switch to ", "go to ", "open ", "launch ", "start "
    ]

    private static let holdUIVerbPrefixes: [String] = [
        "зажми на кнопку ", "зажми кнопку ", "зажми на ", "зажми по ", "зажми ",
        "зажать кнопку ", "зажать на ", "зажать по ", "зажать ",
        "удерживай кнопку ", "удерживай на ", "удерживай ",
        "удержи кнопку ", "удержи на ", "удержи ",
        "подержи кнопку ", "подержи на ", "подержи ",
        "press and hold the button ", "press and hold button ", "press and hold the ", "press and hold ",
        "hold down the button ", "hold down button ", "hold down the ", "hold down ",
        "hold the button ", "hold button ", "hold on ", "hold the ", "hold ",
        "long press the button ", "long press button ", "long press the ", "long press "
    ]

    /// Fast O(1) prefix check for whether a spoken command asks to press-and-hold a UI element.
    public static func isHoldUICommand(_ command: String) -> Bool {
        let normalized = normalize(command)
        guard !normalized.isEmpty else { return false }
        return stripPrefix(holdUIVerbPrefixes, from: normalized) != nil
    }

    private static let uiCommandVerbPrefixes: [String] = [
        "переключись на вкладку ", "переключи на вкладку ", "перейди на вкладку ", "перейди во вкладку ",
        "переключись на таб ", "переключи на таб ", "перейди на таб ", "перейди в таб ",
        "открой вкладку ", "выбери вкладку ", "вкладка ", "вкладку ",
        "открой таб ", "выбери таб ", "таб ",
        "нажми на кнопку ", "нажми кнопку ", "нажми на иконку ", "нажми иконку ", "нажми на ", "нажми ", "нажать на ", "нажать ",
        "кликни по кнопке ", "кликни на кнопку ", "кликни кнопку ", "кликни по ", "кликни на ", "кликни ",
        "выбери пункт меню ", "выбери в меню ", "открой меню ", "пункт меню ", "меню ", "выбери ", "выбрать ",
        "включи ", "включить ", "выключи ", "выключить ", "покажи ", "показать ",
        "переключись на ", "переключи на ", "перейди на ", "перейди в ", "зайди в ", "открой ", "открыть ",
        "закрой ", "закрыть ",
        "switch to tab ", "go to tab ", "select tab ", "open tab ", "tab ",
        "click on the button ", "click the button ", "click button ", "click on ", "click the ", "click ",
        "press the button ", "press button ", "press the ", "press ",
        "tap on ", "tap the ", "tap ",
        "select menu ", "open menu ", "menu ", "select ", "toggle ", "enable ", "disable ", "show ", "open ", "close "
    ]

    private static let shortcutVerbPrefixes: [String] = [
        "запусти шорткат ", "выполни шорткат ", "включи шорткат ", "шорткат ",
        "запусти быструю команду ", "выполни команду ", "быстрая команда ",
        "run shortcut ", "execute shortcut ", "trigger shortcut ", "shortcut ",
        "запусти ", "выполни ", "включи ", "run ", "trigger ", "execute "
    ]

    private static let blockedPartialCommandKeywords: [String] = [
        "напоминание", "напоминания", "напомни", "reminder", "remind",
        "созвон", "встреч", "митинг", "meeting",
        "перепиши", "перефразируй", "исправь", "rewrite", "rephrase",
        "переведи", "перевод", "translate",
        "ответь", "reply", "respond",
        "напиши", "составь", "запиши", "создай", "добавь",
        "суммар", "резюме", "объясни", "summarize", "summary", "explain",
        "write", "draft", "create", "type", "введи", "ввести"
    ]

    private static let multiStepConjunctions: Set<String> = [
        "и", "потом", "затем", "and", "then"
    ]

    // MARK: - Text Normalization & Transliteration

    public static func normalize(_ text: String) -> String {
        let lowered = text.lowercased().replacingOccurrences(of: "ё", with: "е")
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(lowered.unicodeScalars.count)
        var lastWasSpace = true

        for scalar in lowered.unicodeScalars {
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

    /// Phonetic Cyrillic → Latin transliteration so Russian-dictated English app names or UI labels
    /// (e.g. "спотифай", "обсидиан", "гитхаб", "плейлист") match Latin targets.
    public static func transliterateCyrillicToLatin(_ text: String) -> String {
        let map: [Character: String] = [
            "а": "a", "б": "b", "в": "v", "г": "g", "д": "d",
            "е": "e", "ё": "e", "ж": "zh", "з": "z", "и": "i",
            "й": "y", "к": "k", "л": "l", "м": "m", "н": "n",
            "о": "o", "п": "p", "р": "r", "с": "s", "т": "t",
            "у": "u", "ф": "f", "х": "h", "ц": "ts", "ч": "ch",
            "ш": "sh", "щ": "sch", "ъ": "", "ы": "y", "ь": "",
            "э": "e", "ю": "yu", "я": "ya"
        ]
        var out = String()
        out.reserveCapacity(text.count)
        for ch in text.lowercased() {
            if let mapped = map[ch] {
                out.append(mapped)
            } else {
                out.append(ch)
            }
        }
        return out
    }

    public static func queryVariants(for rawQuery: String, includeUISynonyms: Bool) -> [String] {
        let norm = normalize(rawQuery)
        guard !norm.isEmpty else { return [] }

        var variants: [String] = []
        var seen = Set<String>()

        func append(_ candidate: String) {
            let clean = normalize(candidate)
            guard !clean.isEmpty, seen.insert(clean).inserted else { return }
            variants.append(clean)
        }

        append(norm)

        // Full-phrase alias lookups
        if let mapped = appAliases[norm] {
            for m in mapped { append(m) }
        }
        if includeUISynonyms, let mapped = uiSynonyms[norm] {
            for m in mapped { append(m) }
        }

        // Token-level replacements (e.g. "спотифай олд" -> "spotify old", "любимые песни" -> "liked песни")
        let tokens = norm.split(separator: " ").map(String.init)
        if tokens.count >= 2 {
            var replacedTokens = tokens
            var changed = false
            for i in tokens.indices {
                if let mapped = appAliases[tokens[i]]?.first {
                    replacedTokens[i] = mapped
                    changed = true
                } else if includeUISynonyms, let mapped = uiSynonyms[tokens[i]]?.first {
                    replacedTokens[i] = mapped
                    changed = true
                }
            }
            if changed {
                append(replacedTokens.joined(separator: " "))
            }
        }

        // Cyrillic → Latin transliteration fallback (only if query has Cyrillic characters)
        if norm.unicodeScalars.contains(where: { (0x0400...0x04FF).contains($0.value) }) {
            let translit = transliterateCyrillicToLatin(norm)
            append(translit)
            // Common English phonetic endings: "spotifay" -> "spotify", "pley" -> "play"
            let adjusted = translit
                .replacingOccurrences(of: "ay", with: "y")
                .replacingOccurrences(of: "ey", with: "ay")
            append(adjusted)
        }

        return variants
    }

    // MARK: - Scoring Engine

    /// Scores how well any query variant matches a candidate target string.
    /// Returns `(tier, score)` or `nil` if below matching thresholds.
    public static func scoreMatch(
        queryVariants: [String],
        target: String
    ) -> (tier: PartialMatchTier, score: Double)? {
        let normTarget = normalize(target)
        guard !normTarget.isEmpty else { return nil }
        let targetWords = normTarget.split(separator: " ").map(String.init)
        let compactTarget = normTarget.replacingOccurrences(of: " ", with: "")

        var bestTier: PartialMatchTier? = nil
        var bestScore: Double = 0.0

        func consider(_ tier: PartialMatchTier, _ score: Double) {
            if let curTier = bestTier {
                if tier > curTier || (tier == curTier && score > bestScore) {
                    bestTier = tier
                    bestScore = score
                }
            } else {
                bestTier = tier
                bestScore = score
            }
        }

        for variant in queryVariants where !variant.isEmpty {
            let compactVariant = variant.replacingOccurrences(of: " ", with: "")

            // 1. Exact normalized match
            if normTarget == variant || (!compactVariant.isEmpty && compactTarget == compactVariant && variant.count >= 3) {
                consider(.exact, 1.0)
                continue
            }

            let extraChars = max(0, normTarget.count - variant.count)
            let lengthPenalty = min(0.08, Double(extraChars) * 0.0018)

            // 2. Prefix at word boundary (e.g. "Spotify (old)" starts with "spotify ", "T3 Code (Nightly)" starts with "t3 code ")
            if variant.count >= 2 && normTarget.hasPrefix(variant + " ") {
                consider(.prefixWord, 0.96 - lengthPenalty)
                continue
            }

            // 3. Word-boundary containment (all query words appear as full words or word prefixes in target)
            let variantWords = variant.split(separator: " ").map(String.init)
            if !variantWords.isEmpty {
                let allWordsMatch = variantWords.allSatisfy { vw in
                    if vw.count <= 2 {
                        return targetWords.contains(vw)
                    }
                    return targetWords.contains(where: { tw in
                        tw == vw || tw.hasPrefix(vw)
                    })
                }
                if allWordsMatch {
                    let coverage = Double(variant.count) / Double(max(variant.count, normTarget.count))
                    let startsWithFirst = targetWords.first == variantWords.first
                    let base = startsWithFirst ? 0.90 : 0.84
                    consider(.wordBoundary, base + min(0.05, coverage * 0.05) - lengthPenalty * 0.5)
                    continue
                }
            }

            // 4. Contiguous substring match (min 3 chars, e.g. "vpn" in "OpenVPN Connect", "claude" in "ClaudeProfiles")
            if variant.count >= 3 && (normTarget.contains(variant) || compactTarget.contains(compactVariant)) {
                let startsWith = normTarget.hasPrefix(variant) || compactTarget.hasPrefix(compactVariant)
                let base = startsWith ? 0.81 : 0.75
                consider(.substring, base - lengthPenalty * 0.6)
                continue
            }

            // 5. Fuzzy edit-distance match against full target or individual target words (min 4 chars)
            if variant.count >= 4 {
                let fullSim = normalizedSimilarity(variant, normTarget)
                if fullSim >= 0.78 {
                    consider(.fuzzy, 0.64 + (fullSim - 0.78) * 0.35)
                }
                if variantWords.count == 1 {
                    for tw in targetWords where tw.count >= 4 && abs(tw.count - variant.count) <= 2 {
                        let wordSim = normalizedSimilarity(variant, tw)
                        if wordSim >= 0.78 {
                            consider(.fuzzy, 0.62 + (wordSim - 0.78) * 0.35 - lengthPenalty * 0.4)
                        }
                    }
                }
            }
        }

        guard let bestTier else { return nil }
        return (bestTier, bestScore)
    }

    /// Computes normalized Levenshtein similarity in `[0, 1]`.
    public static func normalizedSimilarity(_ a: String, _ b: String) -> Double {
        if a == b { return 1.0 }
        let aChars = Array(a)
        let bChars = Array(b)
        let maxLen = max(aChars.count, bChars.count)
        guard maxLen > 0 else { return 1.0 }

        var prev = Array(0...bChars.count)
        var curr = Array(repeating: 0, count: bChars.count + 1)

        for (i, ac) in aChars.enumerated() {
            curr[0] = i + 1
            for (j, bc) in bChars.enumerated() {
                let cost = ac == bc ? 0 : 1
                curr[j + 1] = min(
                    prev[j + 1] + 1,
                    curr[j] + 1,
                    prev[j] + cost
                )
            }
            swap(&prev, &curr)
        }

        let distance = prev[bChars.count]
        return max(0.0, 1.0 - (Double(distance) / Double(maxLen)))
    }

    // MARK: - Targeted Resolvers

    /// Resolves an app query (e.g. `"Spotify"`, `"спотифай"`, `"T3 Code"`) against installed macOS apps.
    public static func resolveApp(
        query: String,
        installedApps: [InstalledAppInfo] = cachedInstalledApps(),
        maxSuggestions: Int = 4
    ) -> AppResolutionResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !installedApps.isEmpty else { return .none }

        let variants = queryVariants(for: trimmed, includeUISynonyms: false)
        guard !variants.isEmpty else { return .none }

        var exactMatches: [InstalledAppInfo] = []
        var partialMatches: [(app: InstalledAppInfo, tier: PartialMatchTier, score: Double)] = []

        for app in installedApps {
            guard let scored = scoreMatch(queryVariants: variants, target: app.name) else {
                continue
            }
            if scored.tier == .exact {
                exactMatches.append(app)
            } else {
                partialMatches.append((app, scored.tier, scored.score))
            }
        }

        if let firstExact = exactMatches.first {
            return .exact(firstExact)
        }

        guard !partialMatches.isEmpty else { return .none }

        partialMatches.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
            if abs(lhs.score - rhs.score) > 0.0001 { return lhs.score > rhs.score }
            if lhs.app.name.count != rhs.app.name.count { return lhs.app.name.count < rhs.app.name.count }
            return lhs.app.name.localizedCaseInsensitiveCompare(rhs.app.name) == .orderedAscending
        }

        let topTier = partialMatches[0].tier
        let topScore = partialMatches[0].score
        let filtered = partialMatches.filter { item in
            // Keep strong peers close to the top match so noise doesn't crowd the card
            item.tier == topTier || (topScore - item.score) <= 0.16
        }

        return .partial(Array(filtered.prefix(maxSuggestions).map(\.app)))
    }

    /// Resolves a spoken UI element / menu query against the active window's `UIInspectionSnapshot`.
    public static func resolveUIElements(
        query: String,
        in snapshot: UIInspectionSnapshot,
        preferTab: Bool = false,
        preferMenu: Bool = false,
        maxSuggestions: Int = 4
    ) -> UIElementResolutionResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !snapshot.isEmpty else { return .none }

        let variants = queryVariants(for: trimmed, includeUISynonyms: true)
        guard !variants.isEmpty else { return .none }

        var scored: [(el: InspectableUIElement, tier: PartialMatchTier, score: Double)] = []
        scored.reserveCapacity(snapshot.elements.count)

        for el in snapshot.elements {
            let leafLabel = el.menuPath.last ?? el.label
            let leafMatch = scoreMatch(queryVariants: variants, target: leafLabel)
            let fullMatch = (leafLabel == el.label) ? nil : scoreMatch(queryVariants: variants, target: el.label)

            let best: (tier: PartialMatchTier, score: Double)?
            switch (leafMatch, fullMatch) {
            case let (l?, f?):
                if l.tier > f.tier || (l.tier == f.tier && l.score >= f.score) {
                    best = l
                } else {
                    best = f
                }
            case let (l?, nil):
                best = l
            case let (nil, f?):
                best = f
            case (nil, nil):
                best = nil
            }

            guard var match = best else { continue }

            // Role preference nudge when user explicitly said "вкладка / tab" or "меню / menu"
            if preferTab && el.kind == .tab {
                match.score = min(1.0, match.score + 0.03)
            } else if preferMenu && el.kind == .menuItem {
                match.score = min(1.0, match.score + 0.03)
            }

            scored.append((el, match.tier, match.score))
        }

        guard !scored.isEmpty else { return .none }

        scored.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
            if abs(lhs.score - rhs.score) > 0.0001 { return lhs.score > rhs.score }
            if lhs.el.label.count != rhs.el.label.count { return lhs.el.label.count < rhs.el.label.count }
            return lhs.el.id < rhs.el.id
        }

        let exactItems = scored.filter { $0.tier == .exact }
        if exactItems.count == 1 {
            return .exact(exactItems[0].el)
        }
        if exactItems.count > 1 {
            // If all exact matches refer to the same leaf label (e.g. button "Settings" + menu "App → Settings"),
            // pick the window control directly (or menu item when user explicitly asked for menu) without prompting!
            let uniqueLeafLabels = Set(exactItems.map { normalize($0.el.menuPath.last ?? $0.el.label) })
            if uniqueLeafLabels.count == 1 {
                if preferMenu, let menuMatch = exactItems.first(where: { $0.el.kind == .menuItem }) {
                    return .exact(menuMatch.el)
                }
                if !preferMenu, let windowMatch = exactItems.first(where: { $0.el.kind != .menuItem }) {
                    return .exact(windowMatch.el)
                }
            }
            return .partial(Array(exactItems.prefix(maxSuggestions).map(\.el)))
        }

        let topTier = scored[0].tier
        let topScore = scored[0].score
        let filtered = scored.filter { item in
            item.tier == topTier || (topScore - item.score) <= 0.14
        }
        return .partial(Array(filtered.prefix(maxSuggestions).map(\.el)))
    }

    /// Resolves a shortcut query against installed Apple Shortcuts.
    public static func resolveShortcut(
        query: String,
        shortcuts: [String],
        maxSuggestions: Int = 4
    ) -> ShortcutResolutionResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !shortcuts.isEmpty else { return .none }

        let variants = queryVariants(for: trimmed, includeUISynonyms: false)
        guard !variants.isEmpty else { return .none }

        var scored: [(name: String, tier: PartialMatchTier, score: Double)] = []
        var seen = Set<String>()

        for raw in shortcuts {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            guard let match = scoreMatch(queryVariants: variants, target: name) else { continue }
            if match.tier == .exact {
                return .exact(name)
            }
            scored.append((name, match.tier, match.score))
        }

        guard !scored.isEmpty else { return .none }
        scored.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
            if abs(lhs.score - rhs.score) > 0.0001 { return lhs.score > rhs.score }
            return lhs.name.count < rhs.name.count
        }
        return .partial(Array(scored.prefix(maxSuggestions).map(\.name)))
    }

    // MARK: - Plan Builders

    public static func makeAppPlan(
        exactApp app: InstalledAppInfo,
        commandText: String,
        referencedMeetings: [String] = []
    ) -> VoiceActionPlan {
        let candidate = makeAppCandidate(app)
        return candidate.toExecutablePlan(
            commandText: commandText,
            risk: .low,
            referencedMeetings: referencedMeetings
        )
    }

    public static func makePartialAppProposalPlan(
        query: String,
        matches: [InstalledAppInfo],
        commandText: String,
        referencedMeetings: [String] = []
    ) -> VoiceActionPlan? {
        guard let primary = matches.first else { return nil }
        let candidates = matches.map(makeAppCandidate)
        let primaryCandidate = candidates[0]
        return VoiceActionPlan(
            tool: primaryCandidate.tool,
            rawArgumentsData: primaryCandidate.rawArgumentsData,
            argumentPreviews: primaryCandidate.argumentPreviews,
            summary: L10n.tr(
                "Open \"\(primary.name)\"?",
                ru: "Открыть «\(primary.name)»?"
            ),
            commandText: commandText,
            risk: .medium,
            referencedMeetings: referencedMeetings,
            partialMatch: VoiceActionPartialMatchInfo(
                query: query,
                matchedTarget: primary.name,
                alternatives: candidates
            )
        )
    }

    public static func makeUIElementPlan(
        exactElement el: InspectableUIElement,
        commandText: String,
        referencedMeetings: [String] = [],
        hold: Bool = false
    ) -> VoiceActionPlan {
        let candidate = makeUIElementCandidate(el, hold: hold)
        return candidate.toExecutablePlan(
            commandText: commandText,
            risk: el.isSensitive ? .medium : .low,
            referencedMeetings: referencedMeetings
        )
    }

    public static func makePartialUIProposalPlan(
        query: String,
        matches: [InspectableUIElement],
        commandText: String,
        referencedMeetings: [String] = [],
        hold: Bool = false
    ) -> VoiceActionPlan? {
        guard let primary = matches.first else { return nil }
        let candidates = matches.map { makeUIElementCandidate($0, hold: hold) }
        let primaryCandidate = candidates[0]
        let promptSummary: String
        if hold && primary.kind != .menuItem {
            promptSummary = L10n.tr("Hold \"\(primary.label)\"?", ru: "Зажать «\(primary.label)»?")
        } else if primary.kind == .menuItem {
            promptSummary = L10n.tr("Menu: \(primary.label)?", ru: "Меню: «\(primary.label)»?")
        } else {
            promptSummary = L10n.tr("Click \"\(primary.label)\"?", ru: "Нажать «\(primary.label)»?")
        }
        return VoiceActionPlan(
            tool: primaryCandidate.tool,
            rawArgumentsData: primaryCandidate.rawArgumentsData,
            argumentPreviews: primaryCandidate.argumentPreviews,
            summary: promptSummary,
            commandText: commandText,
            risk: .medium,
            referencedMeetings: referencedMeetings,
            partialMatch: VoiceActionPartialMatchInfo(
                query: query,
                matchedTarget: primary.label,
                alternatives: candidates
            )
        )
    }

    public static func makePartialShortcutProposalPlan(
        query: String,
        matches: [String],
        commandText: String,
        referencedMeetings: [String] = []
    ) -> VoiceActionPlan? {
        guard let primary = matches.first else { return nil }
        let candidates = matches.map(makeShortcutCandidate)
        let primaryCandidate = candidates[0]
        return VoiceActionPlan(
            tool: primaryCandidate.tool,
            rawArgumentsData: primaryCandidate.rawArgumentsData,
            argumentPreviews: primaryCandidate.argumentPreviews,
            summary: L10n.tr(
                "Run shortcut \"\(primary)\"?",
                ru: "Запустить шорткат «\(primary)»?"
            ),
            commandText: commandText,
            risk: .medium,
            referencedMeetings: referencedMeetings,
            partialMatch: VoiceActionPartialMatchInfo(
                query: query,
                matchedTarget: primary,
                alternatives: candidates
            )
        )
    }

    private static let nonAppOpenTargets: Set<String> = [
        "вкладку", "вкладка", "новую", "меню", "кнопку", "кнопка", "ссылку", "ссылка", "сайт", "страницу", "окно", "файл", "папку",
        "настройки", "настройку", "параметры", "таб",
        "tab", "new", "menu", "button", "link", "site", "website", "page", "window", "file", "folder",
        "settings", "preferences"
    ]

    /// Resolves an explicit app-open command (e.g. `"открой спотифай"`, `"open t3 code"`) against
    /// discovered installed macOS apps. Exact matches return a low-risk executable plan; substring/fuzzy
    /// matches return a medium-risk confirmation proposal plan with ranked alternatives.
    public static func matchExplicitAppCommand(
        command: String,
        installedApps: [InstalledAppInfo] = cachedInstalledApps()
    ) -> VoiceActionPlan? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized = normalize(trimmed)
        let words = normalized.split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= 6 else { return nil }
        if words.contains(where: { multiStepConjunctions.contains($0) }) { return nil }
        if containsBlockedKeyword(normalized: normalized, words: words) { return nil }

        guard let rawTarget = stripPrefix(openAppVerbPrefixes, from: normalized) else { return nil }
        let cleanTarget = stripTrailingPoliteWords(rawTarget)
        guard !cleanTarget.isEmpty else { return nil }

        // Avoid hijacking "открой вкладку ...", "открой сайт ...", or URLs ("open github.com")
        if trimmed.contains("://") || trimmed.range(of: #"\.[a-z]{2,6}\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return nil
        }
        let targetWords = cleanTarget.split(separator: " ").map(String.init)
        if let first = targetWords.first, nonAppOpenTargets.contains(first) {
            return nil
        }

        switch resolveApp(query: cleanTarget, installedApps: installedApps) {
        case .exact(let app):
            return makeAppPlan(exactApp: app, commandText: trimmed)
        case .partial(let matches):
            return makePartialAppProposalPlan(query: cleanTarget, matches: matches, commandText: trimmed)
        case .none:
            return nil
        }
    }

    private static let trailingUIVerbSuffixes: [String] = [
        " выбери вкладку", " выбери таб", " открой вкладку", " нажми кнопку",
        " выбери", " выбере", " нажми", " кликни", " открой",
        " select tab", " open tab", " select", " click", " open"
    ]

    /// Extracts a clean target phrase + role hints from a spoken command for query-guided deep AX search.
    public static func extractUIQuery(
        from command: String,
        allowBare: Bool = false
    ) -> (query: String, preferTab: Bool, preferMenu: Bool)? {
        let stripped = stripConversationalLeadIns(command).cleaned
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized = normalize(trimmed)
        let words = normalized.split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= 9 else { return nil }
        // Only reject genuine multi-step commands ("open X and write Y"), NOT English UI labels
        // that legitimately contain "and" (e.g. "Project defaults and overrides", "Diffs & pull requests").
        if UIInspectorEngine.looksLikeMultiStepCommand(trimmed) { return nil }
        if containsBlockedKeyword(normalized: normalized, words: words) { return nil }

        let preferTab = normalized.contains("вкладк") || normalized.contains("таб") || words.contains("tab")
        let preferMenu = normalized.contains("меню") || words.contains("menu")

        if let holdTarget = stripPrefix(holdUIVerbPrefixes, from: normalized) {
            let clean = stripTrailingPoliteWords(holdTarget)
            guard clean.count >= 2 else { return nil }
            return (clean, preferTab, false)
        }
        if let uiTarget = stripPrefix(uiCommandVerbPrefixes, from: normalized) {
            let clean = stripTrailingPoliteWords(uiTarget)
            guard clean.count >= 2 else { return nil }
            return (clean, preferTab, preferMenu)
        }
        for suffix in trailingUIVerbSuffixes {
            if normalized.hasSuffix(suffix) {
                let rem = String(normalized.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                let clean = stripTrailingPoliteWords(rem)
                if clean.count >= 2 {
                    return (clean, preferTab, preferMenu)
                }
            }
        }
        if allowBare && words.count <= 4 {
            let clean = stripTrailingPoliteWords(normalized)
            guard clean.count >= 3 else { return nil }
            return (clean, preferTab, preferMenu)
        }
        return nil
    }

    /// Resolves a spoken command against user-confirmed learned action aliases (`learned_action_aliases`).
    /// When a learned alias matches, returns a low-risk executable `VoiceActionPlan` with `partialMatch == nil`
    /// so repeated commands (e.g. `"открой спотифай"` -> `Spotify (old)`) run instantaneously without re-prompting.
    public static func resolveLearnedAlias(
        command: String,
        aliases: [LearnedActionAlias],
        appBundleId: String? = nil,
        installedApps: [InstalledAppInfo] = cachedInstalledApps(),
        uiSnapshot: UIInspectionSnapshot? = nil,
        shortcuts: [String] = []
    ) -> VoiceActionPlan? {
        guard !aliases.isEmpty else { return nil }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized = normalize(trimmed)
        let words = normalized.split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= 8 else { return nil }
        if words.contains(where: { multiStepConjunctions.contains($0) }) { return nil }
        if containsBlockedKeyword(normalized: normalized, words: words) { return nil }

        let normalizedBundle = appBundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeBundle = (normalizedBundle?.isEmpty == false) ? normalizedBundle : nil

        func findMatchingAlias(query: String, tools: Set<String>) -> LearnedActionAlias? {
            let qNorm = normalize(query)
            guard !qNorm.isEmpty else { return nil }
            // Prefer app-scoped match over global match, then highest confirmCount
            let matching = aliases.filter { alias in
                guard alias.queryNorm == qNorm, tools.contains(alias.tool) else { return false }
                if let scoped = alias.appBundleId, !scoped.isEmpty {
                    return scoped == activeBundle
                }
                return true
            }
            return matching.sorted { lhs, rhs in
                let lhsScoped = lhs.appBundleId != nil
                let rhsScoped = rhs.appBundleId != nil
                if lhsScoped != rhsScoped { return lhsScoped }
                if lhs.confirmCount != rhs.confirmCount { return lhs.confirmCount > rhs.confirmCount }
                return lhs.updatedAt > rhs.updatedAt
            }.first
        }

        // 1. Explicit app-open alias ("открой спотифай" -> "Spotify (old)")
        if let rawAppTarget = stripPrefix(openAppVerbPrefixes, from: normalized) {
            let cleanTarget = stripTrailingPoliteWords(rawAppTarget)
            if let alias = findMatchingAlias(query: cleanTarget, tools: ["open_app"]) {
                let matchedApp = installedApps.first(where: { $0.name.caseInsensitiveCompare(alias.targetTitle) == .orderedSame })
                    ?? InstalledAppInfo(name: alias.targetTitle, bundlePath: alias.targetPath)
                return makeAppPlan(exactApp: matchedApp, commandText: trimmed)
            }
        }

        // 2. Active window UI / Menu alias ("открой любимые" -> "Liked Songs · 432 songs", or "зажми запись" -> hold)
        if let uiSnapshot, !uiSnapshot.isEmpty {
            let isHoldIntent = stripPrefix(holdUIVerbPrefixes, from: normalized) != nil
            let uiQuery: String?
            if let stripped = stripPrefix(holdUIVerbPrefixes, from: normalized) {
                uiQuery = stripTrailingPoliteWords(stripped)
            } else if let stripped = stripPrefix(uiCommandVerbPrefixes, from: normalized) {
                uiQuery = stripTrailingPoliteWords(stripped)
            } else if words.count <= 3 {
                uiQuery = stripTrailingPoliteWords(normalized)
            } else {
                uiQuery = nil
            }

            if let uiQuery, let alias = findMatchingAlias(
                query: uiQuery,
                tools: ["click_ui_element", "hold_ui_element", "trigger_menu_item"]
            ) {
                let targetNorm = normalize(alias.targetTitle)
                let matchedEl = uiSnapshot.elements.first { el in
                    normalize(el.label) == targetNorm
                        || normalize(el.menuPath.last ?? el.label) == targetNorm
                } ?? uiSnapshot.elements.first { el in
                    let normEl = normalize(el.label)
                    return !targetNorm.isEmpty && (normEl.contains(targetNorm) || targetNorm.contains(normEl))
                }
                if let el = matchedEl, !el.isSensitive {
                    return makeUIElementPlan(exactElement: el, commandText: trimmed, hold: isHoldIntent)
                }
            }
        }

        // 3. Shortcut alias ("запусти утренний" -> "Утренний режим (Дом)")
        if let rawShortcut = stripPrefix(shortcutVerbPrefixes, from: normalized) {
            let cleanTarget = stripTrailingPoliteWords(rawShortcut)
            if let alias = findMatchingAlias(query: cleanTarget, tools: ["run_shortcut"]) {
                let exists = shortcuts.isEmpty || shortcuts.contains { $0.caseInsensitiveCompare(alias.targetTitle) == .orderedSame }
                if exists {
                    return makeShortcutCandidate(alias.targetTitle).toExecutablePlan(commandText: trimmed, risk: .low)
                }
            }
        }

        return nil
    }

    // MARK: - Unified Offline Spoken Command Matcher (Exact + Partial Proposal)

    /// Deterministic offline matcher for spoken commands when exact semantic routing misses
    /// (or when the target app / UI element / shortcut only matches partially by substring).
    ///
    /// - Exact app match (e.g. `"открой обсидиан"` -> `Obsidian`) returns a low-risk `VoiceActionPlan`.
    /// - Partial app match (e.g. `"открой спотифай"` -> `Spotify (old)`) returns a medium-risk proposal plan.
    /// - Exact/partial in-app UI control or menu item match returns an immediate or proposed `click_ui_element` / `trigger_menu_item` plan.
    /// - Partial shortcut match returns a proposed `run_shortcut` plan.
    public static func matchOrSuggestAction(
        command: String,
        installedApps: [InstalledAppInfo] = cachedInstalledApps(),
        shortcuts: [String] = [],
        uiSnapshot: UIInspectionSnapshot? = nil,
        allowBareUIMatch: Bool = false,
        skipAppOpenMatch: Bool = false
    ) -> VoiceActionPlan? {
        let stripped = stripConversationalLeadIns(command)
        let trimmed = stripped.cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let preferCurrentUI = skipAppOpenMatch || stripped.preferCurrentAppUI

        let normalized = normalize(trimmed)
        let words = normalized.split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= 8 else { return nil }

        // Reject multi-step commands and text-composition/meeting commands
        if words.contains(where: { multiStepConjunctions.contains($0) }) {
            return nil
        }
        if containsBlockedKeyword(normalized: normalized, words: words) {
            return nil
        }

        // 1. Explicit app-open command ("открой спотифай", "запусти т3", "open spotify")
        if !preferCurrentUI, let appPlan = matchExplicitAppCommand(command: trimmed, installedApps: installedApps) {
            return appPlan
        }

        // 2. Active window UI element & Menu Bar matching (buttons, links, tabs, rows, menu items)
        if let uiSnapshot, !uiSnapshot.isEmpty {
            let preferTab = normalized.contains("вкладк") || normalized.contains("таб") || words.contains("tab")
            let preferMenu = normalized.contains("меню") || words.contains("menu")

            if let holdTarget = stripPrefix(holdUIVerbPrefixes, from: normalized) {
                let cleanTarget = stripTrailingPoliteWords(holdTarget)
                if !cleanTarget.isEmpty {
                    switch resolveUIElements(
                        query: cleanTarget,
                        in: uiSnapshot,
                        preferTab: preferTab,
                        preferMenu: false
                    ) {
                    case .exact(let el):
                        return makeUIElementPlan(exactElement: el, commandText: trimmed, hold: true)
                    case .partial(let matches):
                        return makePartialUIProposalPlan(query: cleanTarget, matches: matches, commandText: trimmed, hold: true)
                    case .none:
                        break
                    }
                }
            } else if let uiTarget = stripPrefix(uiCommandVerbPrefixes, from: normalized) {
                let cleanTarget = stripTrailingPoliteWords(uiTarget)
                if !cleanTarget.isEmpty {
                    switch resolveUIElements(
                        query: cleanTarget,
                        in: uiSnapshot,
                        preferTab: preferTab,
                        preferMenu: preferMenu
                    ) {
                    case .exact(let el):
                        return makeUIElementPlan(exactElement: el, commandText: trimmed)
                    case .partial(let matches):
                        return makePartialUIProposalPlan(query: cleanTarget, matches: matches, commandText: trimmed)
                    case .none:
                        break
                    }
                }
            } else if allowBareUIMatch && words.count <= 3 {
                // In Live Mode, a short bare phrase like "любимые треки" or "шафл" or "настройки"
                // can propose matching controls inside the active app (always with confirmation!).
                let cleanTarget = stripTrailingPoliteWords(normalized)
                if cleanTarget.count >= 3 {
                    switch resolveUIElements(
                        query: cleanTarget,
                        in: uiSnapshot,
                        preferTab: preferTab,
                        preferMenu: preferMenu
                    ) {
                    case .exact(let el):
                        // Always confirm bare (verb-less) UI matches so ambient speech never clicks unexpectedly
                        return makePartialUIProposalPlan(query: cleanTarget, matches: [el], commandText: trimmed)
                    case .partial(let matches):
                        return makePartialUIProposalPlan(query: cleanTarget, matches: matches, commandText: trimmed)
                    case .none:
                        break
                    }
                }
            }
        }

        // 3. Shortcut matching (partial or exact)
        if !shortcuts.isEmpty, let shortcutTarget = stripPrefix(shortcutVerbPrefixes, from: normalized) {
            let cleanTarget = stripTrailingPoliteWords(shortcutTarget)
            if !cleanTarget.isEmpty {
                switch resolveShortcut(query: cleanTarget, shortcuts: shortcuts) {
                case .exact(let name):
                    return makeShortcutCandidate(name).toExecutablePlan(commandText: trimmed, risk: .medium)
                case .partial(let matches):
                    return makePartialShortcutProposalPlan(query: cleanTarget, matches: matches, commandText: trimmed)
                case .none:
                    break
                }
            }
        }

        return nil
    }

    // MARK: - Candidate Construction Helpers

    private static func makeAppCandidate(_ app: InstalledAppInfo) -> VoiceActionCandidate {
        var args: [String: Any] = ["name": app.name]
        if let path = app.bundlePath, !path.isEmpty {
            args["path"] = path
        }
        let data = (try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])) ?? Data("{}".utf8)
        let previews = [VoiceActionArgPreview(key: "name", value: app.name)]
        return VoiceActionCandidate(
            id: "app::\(app.name.lowercased())",
            tool: "open_app",
            rawArgumentsData: data,
            argumentPreviews: previews,
            title: app.name,
            subtitle: app.bundlePath.map { ($0 as NSString).deletingLastPathComponent },
            summary: L10n.tr("Open \(app.name)", ru: "Открыть \(app.name)")
        )
    }

    private static func makeUIElementCandidate(_ el: InspectableUIElement, hold: Bool = false) -> VoiceActionCandidate {
        let isHold = hold && el.kind != .menuItem
        let tool = isHold ? "hold_ui_element" : (el.kind == .menuItem ? "trigger_menu_item" : "click_ui_element")
        var args: [String: Any] = ["id": el.id]
        if el.kind == .menuItem {
            args["path"] = el.label
        } else {
            args["label"] = el.label
        }
        let data = (try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])) ?? Data("{}".utf8)
        let previews = [
            VoiceActionArgPreview(
                key: el.kind == .menuItem ? "menu" : el.kind.promptTag,
                value: el.label
            )
        ]
        let summary: String
        if isHold {
            summary = L10n.tr("Hold \"\(el.label)\"", ru: "Зажать «\(el.label)»")
        } else if el.kind == .menuItem {
            summary = L10n.tr("Menu: \(el.label)", ru: "Меню: \(el.label)")
        } else {
            summary = L10n.tr("Click \"\(el.label)\"", ru: "Нажать «\(el.label)»")
        }
        return VoiceActionCandidate(
            id: "\(isHold ? "hold" : "ui")::\(el.id)::\(el.label.lowercased())",
            tool: tool,
            rawArgumentsData: data,
            argumentPreviews: previews,
            title: el.label,
            subtitle: el.kind.promptTag,
            summary: summary
        )
    }

    private static func makeShortcutCandidate(_ name: String) -> VoiceActionCandidate {
        let args: [String: Any] = ["name": name]
        let data = (try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])) ?? Data("{}".utf8)
        let previews = [VoiceActionArgPreview(key: "name", value: name)]
        return VoiceActionCandidate(
            id: "shortcut::\(name.lowercased())",
            tool: "run_shortcut",
            rawArgumentsData: data,
            argumentPreviews: previews,
            title: name,
            subtitle: "Shortcuts",
            summary: L10n.tr("Run shortcut: \(name)", ru: "Запустить шорткат: \(name)")
        )
    }

    // MARK: - String Helpers

    private static func stripPrefix(_ prefixes: [String], from normalized: String) -> String? {
        for prefix in prefixes {
            if normalized.hasPrefix(prefix) {
                let rem = String(normalized.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if !rem.isEmpty { return rem }
            }
        }
        return nil
    }

    private static func stripTrailingPoliteWords(_ text: String) -> String {
        let polite: Set<String> = ["пожалуйста", "please"]
        var words = text.split(separator: " ").map(String.init)
        while words.count > 1, let last = words.last, polite.contains(last) {
            words.removeLast()
        }
        return words.joined(separator: " ")
    }

    private static func containsBlockedKeyword(normalized: String, words: [String]) -> Bool {
        for kw in blockedPartialCommandKeywords {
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
}
