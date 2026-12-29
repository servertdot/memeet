import Foundation
import AppKit
import ApplicationServices

/// Deterministic offline engine for:
/// 1. Background macOS media key controls (`play_pause`, `next`, `previous`) and relative system volume adjustments.
/// 2. Open window discovery (AX) and background browser tab discovery (AppleScript for Chrome, Brave, Arc, Safari),
///    plus window/tab focusing and bilingual voice matching.
/// 3. Fast local in-app search routing (`"найди X"` / `"поищи X"` / `"search X"`) with app-aware shortcuts and AX search-field focus.
public enum MediaAndWindowEngine {

    // MARK: - Media Key Constants (NX_KEYTYPE_*)

    private static let nxKeyTypePlay: Int = 16
    private static let nxKeyTypeNext: Int = 17
    private static let nxKeyTypePrevious: Int = 18

    // MARK: - Media & Relative Volume Phrase Tables

    private static let playPausePhrases: Set<String> = [
        // Russian
        "пауза", "на паузу", "поставь на паузу", "поставь паузу",
        "плей", "играй", "воспроизведи", "продолжи музыку",
        "останови музыку", "выключи музыку", "включи музыку",
        "музыка пауза", "музыка плей",
        // English
        "pause", "play", "play pause", "play or pause",
        "resume music", "pause music", "stop music", "play music",
        "toggle playback", "toggle music"
    ]

    private static let nextTrackPhrases: Set<String> = [
        // Russian
        "следующий трек", "следующая песня", "дальше",
        "пропусти трек", "пропусти песню", "скип", "скипни", "скипни трек", "переключи трек",
        // English
        "next track", "next song", "skip track", "skip song", "skip"
    ]

    private static let previousTrackPhrases: Set<String> = [
        // Russian
        "предыдущий трек", "предыдущая песня", "прошлый трек", "прошлая песня",
        "верни трек", "назад трек",
        // English
        "previous track", "previous song", "prev track", "prev song", "last track"
    ]

    private static let volumeUpPhrases: Set<String> = [
        // Russian
        "громче", "погромче", "сделай громче", "сделай погромче",
        "прибавь звук", "прибавь громкость", "увеличь громкость", "звук громче", "громкость вверх",
        // English
        "louder", "volume up", "turn up volume", "turn up the volume",
        "turn volume up", "increase volume", "raise volume"
    ]

    private static let volumeDownPhrases: Set<String> = [
        // Russian
        "тише", "потише", "сделай тише", "сделай потише",
        "убавь звук", "убавь громкость", "уменьши громкость", "звук тише", "громкость вниз",
        // English
        "quieter", "softer", "volume down", "turn down volume", "turn down the volume",
        "turn volume down", "decrease volume", "lower volume"
    ]

    // MARK: - Window & Tab Command Prefixes

    private static let windowVerbPrefixes: [String] = [
        "переключись на окно ", "переключи на окно ", "перейди на окно ", "перейди в окно ",
        "открой окно ", "покажи окно ", "выбери окно ", "окно ",
        "switch to window ", "switch window ", "focus window ", "go to window ",
        "open window ", "show window ", "window "
    ]

    private static let tabVerbPrefixes: [String] = [
        "переключись на вкладку ", "переключи на вкладку ", "перейди на вкладку ", "перейди во вкладку ",
        "открой вкладку ", "покажи вкладку ", "выбери вкладку ", "вкладка ", "вкладку ",
        "switch to tab ", "switch tab ", "go to tab ", "open tab ",
        "focus tab ", "select tab ", "tab "
    ]

    private static let genericNewTargets: Set<String> = [
        "новая", "новое", "новую", "new"
    ]

    // MARK: - In-App Search Prefixes & Guards

    private static let inAppSearchRawPrefixes: [String] = [
        "введи в поиск ",
        "ввести в поиск ",
        "введи в поиске ",
        "вбей в поиск ",
        "в поиск введи ",
        "в поиске введи ",
        "напиши в поиск ",
        "напиши в поиске ",
        "type in search ",
        "enter in search ",
        "search for ",
        "search ",
        "find ",
        "найди ",
        "поищи ",
        "найти ",
        "поиск "
    ]

    private static let blockedInAppSearchPhrases: [String] = [
        // Web search cues
        "в интернете", "в гугле", "в гугл", "в браузере", "в яндексе", "в сети",
        "google", "гугл", "on the web", "online", "in browser",
        // Meeting / transcript QA cues
        "на созвоне", "на встрече", "в созвоне", "во встрече",
        "встречу", "встречи", "встречах", "созвон", "митинг",
        "meeting", "meetings",
        // Reminders & composition
        "напоминание", "напомни", "reminder", "remind"
    ]

    private static let multiStepConjunctions: Set<String> = [
        "и", "потом", "затем", "and", "then"
    ]

    private static let textCompositionBlockedKeywords: [String] = [
        "напиши", "составь", "запиши", "создай", "добавь",
        "перепиши", "перефразируй", "исправь", "переведи", "ответь",
        "суммар", "резюме", "объясни", "напомни", "напоминание",
        "созвон", "встреч", "митинг", "введи", "ввести", "отправь",
        "write", "draft", "create", "type", "rewrite", "rephrase",
        "translate", "reply", "respond", "summarize", "summary",
        "explain", "remind", "reminder", "meeting"
    ]

    // MARK: - Supported Browsers

    private enum BrowserKind: Sendable {
        case chromium
        case arc
        case safari
    }

    private struct BrowserDescriptor: Sendable {
        let canonicalName: String
        let bundleIds: Set<String>
        let kind: BrowserKind
    }

    private static let supportedBrowsers: [BrowserDescriptor] = [
        BrowserDescriptor(
            canonicalName: "Google Chrome",
            bundleIds: ["com.google.Chrome", "com.google.Chrome.canary"],
            kind: .chromium
        ),
        BrowserDescriptor(
            canonicalName: "Brave Browser",
            bundleIds: ["com.brave.Browser", "com.brave.Browser.beta"],
            kind: .chromium
        ),
        BrowserDescriptor(
            canonicalName: "Arc",
            bundleIds: ["company.thebrowser.Browser"],
            kind: .arc
        ),
        BrowserDescriptor(
            canonicalName: "Safari",
            bundleIds: ["com.apple.Safari", "com.apple.SafariTechnologyPreview"],
            kind: .safari
        )
    ]

    private static let cmdLBundleIds: Set<String> = [
        "com.spotify.client",
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.brave.Browser",
        "com.brave.Browser.beta",
        "company.thebrowser.Browser",
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "com.microsoft.edgemac",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera"
    ]

    private static let cmdKBundleIds: Set<String> = [
        "com.tinyspeck.slackmacgap",
        "ru.keepcoder.Telegram",
        "org.telegram.desktop",
        "notion.id",
        "com.hnc.Discord",
        "com.todesktop.230313mzl4w4u92",
        "com.linear",
        "md.obsidian",
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders"
    ]

    // MARK: - 1. Background Media Keys & Relative Volume

    /// Synthesizes a background macOS system media key (`"play_pause"`, `"next"`, `"previous"`)
    /// via `NSEvent.otherEvent(with: .systemDefined, ...)` converted to `CGEvent` and posted to `.cghidEventTap`.
    public static func sendMediaKey(_ action: String) throws -> String {
        let normalized = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let keyCode: Int
        let confirmation: String
        switch normalized {
        case "play_pause":
            keyCode = nxKeyTypePlay
            confirmation = L10n.tr("Play / Pause", ru: "Воспроизведение / Пауза")
        case "next":
            keyCode = nxKeyTypeNext
            confirmation = L10n.tr("Next track", ru: "Следующий трек")
        case "previous":
            keyCode = nxKeyTypePrevious
            confirmation = L10n.tr("Previous track", ru: "Предыдущий трек")
        default:
            throw VoiceActionError.invalidArguments("action: \(action)")
        }

        guard SmartContextReader.isAccessibilityTrusted(prompt: false) else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Accessibility permission required to send media keys",
                ru: "Требуется разрешение Универсального доступа для управления медиа"
            ))
        }

        guard postSystemDefinedMediaKey(keyCode: keyCode, isDown: true) else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Failed to synthesize media key (\(normalized))",
                ru: "Не удалось отправить медиа-клавишу (\(normalized))"
            ))
        }
        usleep(12_000)
        guard postSystemDefinedMediaKey(keyCode: keyCode, isDown: false) else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Failed to release media key (\(normalized))",
                ru: "Не удалось отпустить медиа-клавишу (\(normalized))"
            ))
        }

        return confirmation
    }

    private static func postSystemDefinedMediaKey(keyCode: Int, isDown: Bool) -> Bool {
        let keyFlags = isDown ? 0x0a00 : 0x0b00
        let data1 = (keyCode << 16) | keyFlags
        guard let nsEvent = NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(keyFlags)),
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 8,
            data1: data1,
            data2: -1
        ), let cgEvent = nsEvent.cgEvent else {
            return false
        }

        cgEvent.setIntegerValueField(
            .eventSourceUserData,
            value: InputPrimitivesEngine.syntheticEventUserDataMarker
        )
        cgEvent.post(tap: .cghidEventTap)
        return true
    }

    /// Pure volume clamping helper in `0...100`.
    public static func clampVolume(current: Int, deltaPercent: Int) -> Int {
        max(0, min(100, current + deltaPercent))
    }

    /// Reads current macOS output volume via `/usr/bin/osascript`, applies `deltaPercent` clamped to `0...100`,
    /// sets the new output volume, and returns the resulting percentage.
    public static func adjustVolume(deltaPercent: Int) async throws -> Int {
        let script = """
        on run argv
            set deltaVal to (item 1 of argv as integer)
            set curVol to output volume of (get volume settings)
            set newVol to curVol + deltaVal
            if newVol < 0 then set newVol to 0
            if newVol > 100 then set newVol to 100
            set volume output volume newVol
            return newVol as string
        end run
        """

        let res = await runProcessAsync(
            executable: "/usr/bin/osascript",
            arguments: ["-e", script, "--", "\(deltaPercent)"],
            timeoutSeconds: 5.0
        )

        guard res.exitCode == 0 else {
            let reason = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw VoiceActionError.executionFailed(
                reason.isEmpty
                    ? L10n.tr("Could not adjust system volume", ru: "Не удалось изменить громкость системы")
                    : reason
            )
        }

        let trimmedOut = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Int(trimmedOut) else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Unexpected volume response: \(trimmedOut)",
                ru: "Неожиданный ответ громкости: \(trimmedOut)"
            ))
        }
        return max(0, min(100, parsed))
    }

    /// Matches concise RU/EN media playback and relative volume commands (1...5 words),
    /// rejecting multi-step conjunctions and text-composition verbs.
    public static func matchMediaOrVolumeCommand(_ command: String) -> VoiceActionPlan? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized = PartialMatchResolver.normalize(trimmed)
        let rawWords = normalized.split(separator: " ").map(String.init)
        guard !rawWords.isEmpty, rawWords.count <= 5 else { return nil }

        if rawWords.contains(where: { multiStepConjunctions.contains($0) }) { return nil }
        if UIInspectorEngine.looksLikeMultiStepCommand(trimmed) { return nil }
        if containsBlockedCompositionKeyword(normalized: normalized, words: rawWords) { return nil }

        let clean = stripTrailingPoliteWords(normalized)
        guard !clean.isEmpty else { return nil }

        if playPausePhrases.contains(clean) {
            return makeMediaControlPlan(
                action: "play_pause",
                summary: L10n.tr("Play / Pause", ru: "Воспроизведение / Пауза"),
                commandText: trimmed
            )
        }

        if nextTrackPhrases.contains(clean) {
            return makeMediaControlPlan(
                action: "next",
                summary: L10n.tr("Next track", ru: "Следующий трек"),
                commandText: trimmed
            )
        }

        if previousTrackPhrases.contains(clean) {
            return makeMediaControlPlan(
                action: "previous",
                summary: L10n.tr("Previous track", ru: "Предыдущий трек"),
                commandText: trimmed
            )
        }

        if volumeUpPhrases.contains(clean) {
            return makeAdjustVolumePlan(
                delta: 15,
                summary: L10n.tr("Volume +15%", ru: "Громкость +15%"),
                commandText: trimmed
            )
        }

        if volumeDownPhrases.contains(clean) {
            return makeAdjustVolumePlan(
                delta: -15,
                summary: L10n.tr("Volume -15%", ru: "Громкость -15%"),
                commandText: trimmed
            )
        }

        return nil
    }

    private static func makeMediaControlPlan(
        action: String,
        summary: String,
        commandText: String
    ) -> VoiceActionPlan {
        let args: [String: Any] = ["action": action]
        let data = encodeJSONObject(args)
        return VoiceActionPlan(
            tool: "media_control",
            rawArgumentsData: data,
            argumentPreviews: [VoiceActionArgPreview(key: "action", value: action)],
            summary: summary,
            commandText: commandText,
            risk: .low
        )
    }

    private static func makeAdjustVolumePlan(
        delta: Int,
        summary: String,
        commandText: String
    ) -> VoiceActionPlan {
        let args: [String: Any] = ["delta": delta]
        let data = encodeJSONObject(args)
        let formatted = delta >= 0 ? "+\(delta)%" : "\(delta)%"
        return VoiceActionPlan(
            tool: "adjust_volume",
            rawArgumentsData: data,
            argumentPreviews: [VoiceActionArgPreview(key: "delta", value: formatted)],
            summary: summary,
            commandText: commandText,
            risk: .low
        )
    }

    // MARK: - 2. Open Windows & Background Browser Tabs

    /// Enumerates `AXWindows` across running `.regular` macOS applications, excluding MeMeet itself
    /// and apps listed in `SmartContextReader.privacyBlacklist`.
    public static func discoverOpenWindows() -> [OpenWindowCandidate] {
        guard SmartContextReader.isAccessibilityTrusted(prompt: false) else {
            return []
        }

        let selfBundleId = Bundle.main.bundleIdentifier
        var results: [OpenWindowCandidate] = []

        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular, !app.isTerminated else { continue }
            let bundleId = app.bundleIdentifier ?? ""
            if let selfBundleId, !selfBundleId.isEmpty, bundleId == selfBundleId {
                continue
            }
            if !bundleId.isEmpty, SmartContextReader.privacyBlacklist.contains(bundleId) {
                continue
            }

            let appName = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedAppName = (appName?.isEmpty == false) ? appName! : bundleId
            guard !resolvedAppName.isEmpty else { continue }

            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            guard let windows = copyAXWindows(of: appEl), !windows.isEmpty else { continue }

            for (idx, win) in windows.enumerated() {
                let rawTitle = copyAXString(win, attribute: kAXTitleAttribute as String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !rawTitle.isEmpty else { continue }

                let subrole = copyAXString(win, attribute: kAXSubroleAttribute as String) ?? ""
                if subrole == "AXSystemDialog" || subrole == "AXUnknown" {
                    continue
                }

                results.append(OpenWindowCandidate(
                    id: "win::\(app.processIdentifier)::\(idx)",
                    kind: "window",
                    appName: resolvedAppName,
                    appBundleId: bundleId,
                    pid: app.processIdentifier,
                    title: rawTitle,
                    subtitle: rawTitle.caseInsensitiveCompare(resolvedAppName) == .orderedSame ? nil : resolvedAppName,
                    windowIndex: idx,
                    tabIndex: nil
                ))
            }
        }

        return results
    }

    /// Queries currently running supported browsers (Google Chrome, Brave Browser, Arc, Safari)
    /// via fast AppleScript (2s timeout per browser, executed concurrently) to list open tabs.
    public static func discoverBrowserTabs() async -> [OpenWindowCandidate] {
        struct RunningBrowser: Sendable {
            let descriptor: BrowserDescriptor
            let appName: String
            let bundleId: String
            let pid: Int32
        }

        var targets: [RunningBrowser] = []
        var seenCanonical = Set<String>()

        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular, !app.isTerminated else { continue }
            let bundleId = app.bundleIdentifier ?? ""
            guard !bundleId.isEmpty, !SmartContextReader.privacyBlacklist.contains(bundleId) else { continue }

            if let desc = supportedBrowsers.first(where: { $0.bundleIds.contains(bundleId) }),
               seenCanonical.insert(desc.canonicalName).inserted {
                let displayName = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
                targets.append(RunningBrowser(
                    descriptor: desc,
                    appName: (displayName?.isEmpty == false) ? displayName! : desc.canonicalName,
                    bundleId: bundleId,
                    pid: app.processIdentifier
                ))
            }
        }

        guard !targets.isEmpty else { return [] }

        return await withTaskGroup(of: [OpenWindowCandidate].self) { group in
            for target in targets {
                group.addTask {
                    let script = browserTabDiscoveryScript(for: target.descriptor)
                    let res = await runProcessAsync(
                        executable: "/usr/bin/osascript",
                        arguments: ["-e", script],
                        timeoutSeconds: 2.0
                    )
                    guard res.exitCode == 0, !res.stdout.isEmpty else { return [] }
                    return parseBrowserTabLines(
                        res.stdout,
                        appName: target.descriptor.canonicalName,
                        appBundleId: target.bundleId,
                        pid: target.pid
                    )
                }
            }

            var combined: [OpenWindowCandidate] = []
            for await browserTabs in group {
                combined.append(contentsOf: browserTabs)
            }
            return combined
        }
    }

    private static func browserTabDiscoveryScript(for descriptor: BrowserDescriptor) -> String {
        switch descriptor.kind {
        case .safari:
            return """
            set sep to character id 31
            set recSep to character id 30
            set outText to ""
            tell application "Safari"
                set wCount to count of windows
                repeat with wIdx from 1 to wCount
                    try
                        set w to window wIdx
                        set tCount to count of tabs of w
                        repeat with tIdx from 1 to tCount
                            try
                                set t to tab tIdx of w
                                set tTitle to name of t
                                set tURL to ""
                                try
                                    set tURL to URL of t
                                end try
                                set outText to outText & (wIdx as string) & sep & (tIdx as string) & sep & tTitle & sep & tURL & recSep
                            end try
                        end repeat
                    end try
                end repeat
            end tell
            return outText
            """
        case .chromium, .arc:
            let appName = descriptor.canonicalName
            return """
            set sep to character id 31
            set recSep to character id 30
            set outText to ""
            tell application "\(appName)"
                set wCount to count of windows
                repeat with wIdx from 1 to wCount
                    try
                        set w to window wIdx
                        set tCount to count of tabs of w
                        repeat with tIdx from 1 to tCount
                            try
                                set t to tab tIdx of w
                                set tTitle to title of t
                                set tURL to ""
                                try
                                    set tURL to URL of t
                                end try
                                set outText to outText & (wIdx as string) & sep & (tIdx as string) & sep & tTitle & sep & tURL & recSep
                            end try
                        end repeat
                    end try
                end repeat
            end tell
            return outText
            """
        }
    }

    /// Pure parser converting structured AppleScript browser tab output into `OpenWindowCandidate` values.
    /// Supports both `\u{1E}` / `\u{1F}` record/field delimiters and newline/tab fallback for tests.
    public static func parseBrowserTabLines(
        _ rawOutput: String,
        appName: String,
        appBundleId: String,
        pid: Int32
    ) -> [OpenWindowCandidate] {
        let trimmed = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let usesControlSeparators = trimmed.contains("\u{1E}") || trimmed.contains("\u{1F}")
        let records: [String] = usesControlSeparators
            ? trimmed.split(separator: "\u{1E}", omittingEmptySubsequences: true).map(String.init)
            : trimmed.components(separatedBy: .newlines)

        var candidates: [OpenWindowCandidate] = []
        for record in records {
            let cleanRecord = record.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanRecord.isEmpty else { continue }

            let fieldSep: Character = usesControlSeparators ? "\u{1F}" : "\t"
            let parts = cleanRecord.split(separator: fieldSep, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 3,
                  let winIdx = Int(parts[0].trimmingCharacters(in: .whitespaces)),
                  let tabIdx = Int(parts[1].trimmingCharacters(in: .whitespaces)) else {
                continue
            }

            let title = parts[2]
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let urlStr = parts.count >= 4 ? parts[3].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let host = extractURLHost(from: urlStr)

            let resolvedTitle = !title.isEmpty ? title : (host ?? "")
            guard !resolvedTitle.isEmpty else { continue }

            candidates.append(OpenWindowCandidate(
                id: "tab::\(appBundleId)::\(winIdx)::\(tabIdx)",
                kind: "browser_tab",
                appName: appName,
                appBundleId: appBundleId,
                pid: pid,
                title: resolvedTitle,
                subtitle: host,
                windowIndex: winIdx,
                tabIndex: tabIdx
            ))
        }

        return candidates
    }

    private static func extractURLHost(from rawURL: String) -> String? {
        guard !rawURL.isEmpty, let url = URL(string: rawURL), let host = url.host, !host.isEmpty else {
            return nil
        }
        let lower = host.lowercased()
        if lower.hasPrefix("www.") {
            return String(lower.dropFirst(4))
        }
        return lower
    }

    /// Activates the owning application and raises the matching `AXWindow` via `kAXRaiseAction` + `kAXMainAttribute`.
    public static func focusWindow(pid: Int32, windowIndex: Int, title: String?) throws -> String {
        guard SmartContextReader.isAccessibilityTrusted(prompt: false) else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Accessibility permission required to focus windows",
                ru: "Требуется разрешение Универсального доступа для переключения окон"
            ))
        }

        guard let runningApp = NSRunningApplication(processIdentifier: pid), !runningApp.isTerminated else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Target application is no longer running",
                ru: "Целевое приложение больше не запущено"
            ))
        }

        let appEl = AXUIElementCreateApplication(pid)
        let windows = copyAXWindows(of: appEl) ?? []
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)

        var targetWindow: AXUIElement?
        if let trimmedTitle, !trimmedTitle.isEmpty {
            if windows.indices.contains(windowIndex),
               let candidateTitle = copyAXString(windows[windowIndex], attribute: kAXTitleAttribute as String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               candidateTitle.caseInsensitiveCompare(trimmedTitle) == .orderedSame {
                targetWindow = windows[windowIndex]
            } else {
                targetWindow = windows.first(where: {
                    let t = copyAXString($0, attribute: kAXTitleAttribute as String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return t.caseInsensitiveCompare(trimmedTitle) == .orderedSame
                })
                if targetWindow == nil {
                    let normTarget = PartialMatchResolver.normalize(trimmedTitle)
                    targetWindow = windows.first(where: {
                        let t = copyAXString($0, attribute: kAXTitleAttribute as String) ?? ""
                        return PartialMatchResolver.normalize(t) == normTarget
                    })
                }
            }
        }

        if targetWindow == nil, windows.indices.contains(windowIndex) {
            targetWindow = windows[windowIndex]
        }
        if targetWindow == nil {
            targetWindow = windows.first
        }

        if let targetWindow {
            // Unminimize if minimized so the window actually becomes visible
            var minRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(targetWindow, kAXMinimizedAttribute as CFString, &minRef) == .success,
               let isMinimized = minRef as? Bool, isMinimized {
                _ = AXUIElementSetAttributeValue(targetWindow, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            _ = AXUIElementSetAttributeValue(targetWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementSetAttributeValue(targetWindow, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementPerformAction(targetWindow, kAXRaiseAction as CFString)
        }

        _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        _ = runningApp.activate()

        let resolvedTitle = (targetWindow.flatMap { copyAXString($0, attribute: kAXTitleAttribute as String)?.trimmingCharacters(in: .whitespacesAndNewlines) })
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? trimmedTitle
            ?? runningApp.localizedName
            ?? "Window"

        return L10n.tr("Focused: \(resolvedTitle)", ru: "Окно: \(resolvedTitle)")
    }

    /// Activates a specific browser window and selects the requested tab via AppleScript.
    public static func activateBrowserTab(
        appName: String,
        windowIndex: Int,
        tabIndex: Int
    ) async throws -> String {
        let trimmedApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedApp.isEmpty, windowIndex >= 1, tabIndex >= 1 else {
            throw VoiceActionError.invalidArguments("app_name/window_index/tab_index")
        }

        guard let descriptor = supportedBrowsers.first(where: {
            $0.canonicalName.caseInsensitiveCompare(trimmedApp) == .orderedSame
        }) else {
            throw VoiceActionError.invalidArguments("Unsupported browser: \(trimmedApp)")
        }

        let script: String
        switch descriptor.kind {
        case .safari:
            script = """
            on run argv
                set winIdx to (item 1 of argv as integer)
                set tabIdx to (item 2 of argv as integer)
                tell application "Safari"
                    set targetWin to window winIdx
                    set current tab of targetWin to tab tabIdx of targetWin
                    set index of targetWin to 1
                    activate
                    return name of current tab of targetWin
                end tell
            end run
            """
        case .chromium:
            script = """
            on run argv
                set winIdx to (item 1 of argv as integer)
                set tabIdx to (item 2 of argv as integer)
                tell application "\(descriptor.canonicalName)"
                    set targetWin to window winIdx
                    set active tab index of targetWin to tabIdx
                    set index of targetWin to 1
                    activate
                    return title of active tab of targetWin
                end tell
            end run
            """
        case .arc:
            script = """
            on run argv
                set winIdx to (item 1 of argv as integer)
                set tabIdx to (item 2 of argv as integer)
                tell application "Arc"
                    set targetWin to window winIdx
                    set targetTab to tab tabIdx of targetWin
                    tell targetTab to select
                    set index of targetWin to 1
                    activate
                    return title of targetTab
                end tell
            end run
            """
        }

        let res = await runProcessAsync(
            executable: "/usr/bin/osascript",
            arguments: ["-e", script, "--", "\(windowIndex)", "\(tabIndex)"],
            timeoutSeconds: 4.0
        )

        guard res.exitCode == 0 else {
            let reason = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw VoiceActionError.executionFailed(
                reason.isEmpty
                    ? L10n.tr("Could not switch browser tab", ru: "Не удалось переключить вкладку браузера")
                    : reason
            )
        }

        let tabTitle = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = tabTitle.isEmpty ? "\(descriptor.canonicalName) #\(tabIndex)" : tabTitle
        return L10n.tr("Switched tab: \(display)", ru: "Вкладка: \(display)")
    }

    /// Matches spoken window/tab switching commands against discovered `OpenWindowCandidate`s.
    /// - Single exact match -> low-risk `"focus_window"` or `"switch_browser_tab"` plan.
    /// - Partial or multiple matches -> medium-risk proposal plan with up to 4 ranked alternatives in `partialMatch`.
    public static func matchWindowOrBrowserTabCommand(
        _ command: String,
        candidates: [OpenWindowCandidate]
    ) -> VoiceActionPlan? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !candidates.isEmpty else { return nil }

        let normalized = PartialMatchResolver.normalize(trimmed)
        let words = normalized.split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= 8 else { return nil }

        if words.contains(where: { multiStepConjunctions.contains($0) }) { return nil }
        if UIInspectorEngine.looksLikeMultiStepCommand(trimmed) { return nil }
        if containsBlockedCompositionKeyword(normalized: normalized, words: words) { return nil }

        enum SwitchTargetKind {
            case window
            case browserTab
        }

        let requestedKind: SwitchTargetKind
        let rawQuery: String
        if let q = stripPrefix(tabVerbPrefixes, from: normalized) {
            requestedKind = .browserTab
            rawQuery = q
        } else if let q = stripPrefix(windowVerbPrefixes, from: normalized) {
            requestedKind = .window
            rawQuery = q
        } else {
            return nil
        }

        let cleanQuery = stripTrailingPoliteWords(rawQuery)
        guard !cleanQuery.isEmpty, !genericNewTargets.contains(cleanQuery) else { return nil }

        let variants = PartialMatchResolver.queryVariants(for: cleanQuery, includeUISynonyms: true)
        guard !variants.isEmpty else { return nil }

        let preferredKindString = requestedKind == .browserTab ? "browser_tab" : "window"
        let preferredPool = candidates.filter { $0.kind == preferredKindString }

        // Prefer candidates matching the explicitly spoken kind (tab vs window), falling back to all candidates if empty.
        let primaryScored = scoreWindowCandidates(preferredPool, variants: variants)
        let scored = !primaryScored.isEmpty
            ? primaryScored
            : scoreWindowCandidates(candidates, variants: variants)

        guard !scored.isEmpty else { return nil }

        let exactItems = scored.filter { $0.tier == .exact }
        if exactItems.count == 1 {
            let winner = exactItems[0].candidate
            let actionCandidate = makeWindowOrTabCandidate(winner)
            return actionCandidate.toExecutablePlan(commandText: trimmed, risk: .low)
        }

        let proposalCandidates: [OpenWindowCandidate]
        if exactItems.count > 1 {
            proposalCandidates = Array(exactItems.prefix(4).map(\.candidate))
        } else {
            let topTier = scored[0].tier
            let topScore = scored[0].score
            let filtered = scored.filter { item in
                item.tier == topTier || (topScore - item.score) <= 0.16
            }
            proposalCandidates = Array(filtered.prefix(4).map(\.candidate))
        }

        guard let primary = proposalCandidates.first else { return nil }
        let actionCandidates = proposalCandidates.map(makeWindowOrTabCandidate)
        let primaryAction = actionCandidates[0]
        let promptSummary = primary.kind == "browser_tab"
            ? L10n.tr("Switch to tab \"\(primary.title)\"?", ru: "Переключиться на вкладку «\(primary.title)»?")
            : L10n.tr("Focus window \"\(primary.title)\"?", ru: "Переключиться на окно «\(primary.title)»?")

        return VoiceActionPlan(
            tool: primaryAction.tool,
            rawArgumentsData: primaryAction.rawArgumentsData,
            argumentPreviews: primaryAction.argumentPreviews,
            summary: promptSummary,
            commandText: trimmed,
            risk: .medium,
            partialMatch: VoiceActionPartialMatchInfo(
                query: cleanQuery,
                matchedTarget: primary.title,
                alternatives: actionCandidates
            )
        )
    }

    private static func scoreWindowCandidates(
        _ pool: [OpenWindowCandidate],
        variants: [String]
    ) -> [(candidate: OpenWindowCandidate, tier: PartialMatchTier, score: Double)] {
        var scored: [(candidate: OpenWindowCandidate, tier: PartialMatchTier, score: Double)] = []
        scored.reserveCapacity(pool.count)

        for candidate in pool {
            var bestTier: PartialMatchTier?
            var bestScore: Double = 0.0

            func consider(_ match: (tier: PartialMatchTier, score: Double)?, penalty: Double = 0.0) {
                guard let match else { return }
                let adjustedScore = max(0.0, match.score - penalty)
                if let curTier = bestTier {
                    if match.tier > curTier || (match.tier == curTier && adjustedScore > bestScore) {
                        bestTier = match.tier
                        bestScore = adjustedScore
                    }
                } else {
                    bestTier = match.tier
                    bestScore = adjustedScore
                }
            }

            consider(PartialMatchResolver.scoreMatch(queryVariants: variants, target: candidate.title))
            if let subtitle = candidate.subtitle, !subtitle.isEmpty {
                consider(PartialMatchResolver.scoreMatch(queryVariants: variants, target: subtitle), penalty: 0.005)
            }
            consider(PartialMatchResolver.scoreMatch(queryVariants: variants, target: candidate.appName), penalty: 0.015)

            let combined = "\(candidate.appName) \(candidate.title)"
            consider(PartialMatchResolver.scoreMatch(queryVariants: variants, target: combined), penalty: 0.02)

            if let bestTier {
                scored.append((candidate, bestTier, bestScore))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
            if abs(lhs.score - rhs.score) > 0.0001 { return lhs.score > rhs.score }
            if lhs.candidate.title.count != rhs.candidate.title.count {
                return lhs.candidate.title.count < rhs.candidate.title.count
            }
            return lhs.candidate.id < rhs.candidate.id
        }

        return scored
    }

    private static func makeWindowOrTabCandidate(_ item: OpenWindowCandidate) -> VoiceActionCandidate {
        if item.kind == "browser_tab" {
            let tabIdx = item.tabIndex ?? 1
            let args: [String: Any] = [
                "app_name": item.appName,
                "window_index": item.windowIndex,
                "tab_index": tabIdx,
                "title": item.title
            ]
            let subtitle: String
            if let host = item.subtitle, !host.isEmpty, host.caseInsensitiveCompare(item.appName) != .orderedSame {
                subtitle = "\(item.appName) · \(host)"
            } else {
                subtitle = item.appName
            }
            return VoiceActionCandidate(
                id: item.id,
                tool: "switch_browser_tab",
                rawArgumentsData: encodeJSONObject(args),
                argumentPreviews: [
                    VoiceActionArgPreview(key: "browser", value: item.appName),
                    VoiceActionArgPreview(key: "tab", value: item.title)
                ],
                title: item.title,
                subtitle: subtitle,
                summary: L10n.tr("Switch to tab \"\(item.title)\"", ru: "Вкладка «\(item.title)»")
            )
        } else {
            let args: [String: Any] = [
                "pid": Int(item.pid),
                "window_index": item.windowIndex,
                "title": item.title,
                "app_name": item.appName
            ]
            return VoiceActionCandidate(
                id: item.id,
                tool: "focus_window",
                rawArgumentsData: encodeJSONObject(args),
                argumentPreviews: [
                    VoiceActionArgPreview(key: "app", value: item.appName),
                    VoiceActionArgPreview(key: "window", value: item.title)
                ],
                title: item.title,
                subtitle: item.appName,
                summary: L10n.tr("Focus \"\(item.title)\"", ru: "Окно «\(item.title)»")
            )
        }
    }

    // MARK: - 3. Fast Local In-App Search

    /// Selects the preferred in-app search shortcut for a given macOS app bundle identifier.
    public static func preferredSearchShortcut(for appBundleId: String) -> String {
        let trimmed = appBundleId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "cmd+f" }

        if cmdLBundleIds.contains(trimmed) {
            return "cmd+l"
        }
        if cmdKBundleIds.contains(trimmed) {
            return "cmd+k"
        }

        let lower = trimmed.lowercased()
        if lower.contains("spotify") || lower.contains("chrome") || lower.contains("brave")
            || lower.contains("safari") || lower.contains("firefox") || lower.contains("thebrowser") {
            return "cmd+l"
        }
        if lower.contains("slack") || lower.contains("telegram") || lower.contains("notion")
            || lower.contains("discord") || lower.contains("cursor") || lower.contains("linear")
            || lower.contains("obsidian") || lower.contains("vscode") {
            return "cmd+k"
        }
        return "cmd+f"
    }

    /// Matches concise local in-app search commands (`"найди X"`, `"поищи X"`, `"search X"`, `"find X"`),
    /// rejecting web-search, meeting-QA, reminder, and multi-step commands.
    public static func matchFastInAppSearchCommand(
        _ command: String,
        appBundleId: String,
        uiSnapshot: UIInspectionSnapshot?
    ) -> VoiceActionPlan? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized = PartialMatchResolver.normalize(trimmed)
        let words = normalized.split(separator: " ").map(String.init)
        guard words.count >= 2, words.count <= 9 else { return nil }

        if words.contains(where: { multiStepConjunctions.contains($0) }) { return nil }
        if UIInspectorEngine.looksLikeMultiStepCommand(trimmed) { return nil }

        for blocked in blockedInAppSearchPhrases {
            if blocked.contains(" ") {
                if normalized.contains(blocked) { return nil }
            } else if words.contains(blocked) || normalized.contains(blocked) {
                return nil
            }
        }

        var extractedRawQuery: String?
        for prefix in inAppSearchRawPrefixes {
            if let range = trimmed.range(of: prefix, options: [.anchored, .caseInsensitive]) {
                extractedRawQuery = String(trimmed[range.upperBound...])
                break
            }
        }
        guard var query = extractedRawQuery?.trimmingCharacters(in: .whitespacesAndNewlines),
              !query.isEmpty else {
            return nil
        }

        // Strip trailing sentence punctuation and polite words while preserving query casing
        query = query.trimmingCharacters(in: CharacterSet(charactersIn: ".!?,;:"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        query = stripTrailingPoliteWordsPreservingCase(query)
        guard !query.isEmpty else { return nil }

        let shortcut = preferredSearchShortcut(for: appBundleId)

        let searchFieldElement: InspectableUIElement? = uiSnapshot?.elements
            .filter { el in
                guard el.kind == .textField else { return false }
                let lower = el.label.lowercased()
                return lower.contains("search") || lower.contains("поиск") || lower.contains("find")
            }
            .sorted { lhs, rhs in
                if lhs.isFocused != rhs.isFocused { return lhs.isFocused }
                return lhs.id < rhs.id
            }
            .first

        var args: [String: Any] = [
            "query": query,
            "shortcut": shortcut
        ]
        var previews: [VoiceActionArgPreview] = [
            VoiceActionArgPreview(key: "query", value: query),
            VoiceActionArgPreview(key: "shortcut", value: shortcut)
        ]

        if let el = searchFieldElement {
            args["element_id"] = el.id
            previews.append(VoiceActionArgPreview(key: "element_id", value: "#\(el.id) \(el.label)"))
        }

        return VoiceActionPlan(
            tool: "in_app_search",
            rawArgumentsData: encodeJSONObject(args),
            argumentPreviews: previews,
            summary: L10n.tr("Search \"\(query)\"", ru: "Поиск «\(query)»"),
            commandText: trimmed,
            risk: .low
        )
    }

    /// Executes an in-app search by focusing the captured search field (if available) or pressing `shortcut`,
    /// waiting 110ms for the input to become ready, and typing `query` without auto-submitting.
    public static func executeInAppSearch(
        query: String,
        shortcut: String,
        elementId: Int?,
        uiSnapshot: UIInspectionSnapshot?
    ) async throws -> String {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            throw VoiceActionError.invalidArguments("query")
        }

        var focusedDirectField = false
        if let elementId, let uiSnapshot {
            focusedDirectField = await MainActor.run {
                UIInspectorEngine.focus(elementId: elementId, in: uiSnapshot)
            }
        }

        if !focusedDirectField {
            let trimmedShortcut = shortcut.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveShortcut = trimmedShortcut.isEmpty ? "cmd+f" : trimmedShortcut
            _ = try await MainActor.run {
                try InputPrimitivesEngine.pressHotkey(effectiveShortcut)
            }
        }

        try await Task.sleep(nanoseconds: 110_000_000)
        try await InputPrimitivesEngine.typeText(trimmedQuery, submit: false)

        return L10n.tr("Searched: \(trimmedQuery)", ru: "Поиск: \(trimmedQuery)")
    }

    // MARK: - Private AX, Process & String Helpers

    private static func copyAXWindows(of appElement: AXUIElement) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &ref) == .success,
              let windows = ref as? [AXUIElement] else {
            return nil
        }
        return windows
    }

    private static func copyAXString(_ element: AXUIElement, attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? String
    }

    private static func stripPrefix(_ prefixes: [String], from normalized: String) -> String? {
        for prefix in prefixes {
            if normalized.hasPrefix(prefix) {
                let rem = String(normalized.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if !rem.isEmpty { return rem }
            }
        }
        return nil
    }

    private static func stripTrailingPoliteWords(_ normalized: String) -> String {
        let polite: Set<String> = ["пожалуйста", "please"]
        var words = normalized.split(separator: " ").map(String.init)
        while words.count > 1, let last = words.last, polite.contains(last) {
            words.removeLast()
        }
        return words.joined(separator: " ")
    }

    private static func stripTrailingPoliteWordsPreservingCase(_ text: String) -> String {
        var current = text
        let suffixes = [" пожалуйста", " please"]
        var changed = true
        while changed {
            changed = false
            for suffix in suffixes {
                if current.count > suffix.count,
                   let range = current.range(of: suffix, options: [.anchored, .backwards, .caseInsensitive]) {
                    current = String(current[..<range.lowerBound])
                        .trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?"))
                    changed = true
                }
            }
        }
        return current
    }

    private static func containsBlockedCompositionKeyword(normalized: String, words: [String]) -> Bool {
        for kw in textCompositionBlockedKeywords {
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

    private static func encodeJSONObject(_ dict: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    private struct ProcessOutput: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private static func runProcessAsync(
        executable: String,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) async -> ProcessOutput {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let res = runProcessSync(
                    executable: executable,
                    arguments: arguments,
                    timeoutSeconds: timeoutSeconds
                )
                continuation.resume(returning: res)
            }
        }
    }

    private static func runProcessSync(
        executable: String,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) -> ProcessOutput {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return ProcessOutput(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }

        let waitRes = sem.wait(timeout: .now() + timeoutSeconds)
        if waitRes == .timedOut {
            proc.terminate()
            return ProcessOutput(
                exitCode: -1,
                stdout: "",
                stderr: L10n.tr("Action timed out", ru: "Истекло время ожидания действия")
            )
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return ProcessOutput(
            exitCode: proc.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }
}

// MARK: - Live Sound Cue Player

/// Non-blocking subtle macOS system sound feedback player for Live Action Mode cues.
public enum LiveSoundCuePlayer {
    public static let defaultVolume: Float = 0.22

    public static func soundName(for cue: LiveSoundCue) -> String {
        switch cue {
        case .commandAccepted:
            return "Tink"
        case .confirmationPrompt:
            return "Pop"
        case .actionSuccess:
            return "Hero"
        case .actionErrorOrCancel:
            return "Funk"
        }
    }

    /// Plays a subtle low-volume macOS system sound asynchronously without blocking the caller.
    public static func play(_ cue: LiveSoundCue, enabled: Bool) {
        guard enabled else { return }
        let primaryName = soundName(for: cue)
        let fallbackName: String? = (cue == .actionSuccess) ? "Glass" : nil

        DispatchQueue.main.async {
            let baseSound = NSSound(named: NSSound.Name(primaryName))
                ?? fallbackName.flatMap { NSSound(named: NSSound.Name($0)) }
            guard let sound = (baseSound?.copy() as? NSSound) ?? baseSound else { return }
            sound.volume = defaultVolume
            sound.play()
        }
    }
}
