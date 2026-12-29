import Foundation
import AppKit

public enum VoiceActionError: LocalizedError {
    case invalidArguments(String)
    case unsafeURL(String)
    case executionFailed(String)
    case unknownTool(String)
    case mcpServerNotFound(String)
    case partialMatchConfirmationRequired(VoiceActionPlan)

    public var errorDescription: String? {
        switch self {
        case .invalidArguments(let msg):
            return L10n.tr("Invalid action parameters: \(msg)", ru: "Некорректные параметры действия: \(msg)")
        case .unsafeURL(let u):
            return L10n.tr("Blocked unsafe URL: \(u)", ru: "Заблокирован небезопасный URL: \(u)")
        case .executionFailed(let msg):
            return msg
        case .unknownTool(let name):
            return L10n.tr("Unknown action tool: \(name)", ru: "Неизвестный инструмент: \(name)")
        case .mcpServerNotFound(let id):
            return L10n.tr("MCP server not found or disabled: \(id)", ru: "MCP-сервер не найден или отключён: \(id)")
        case .partialMatchConfirmationRequired(let plan):
            return plan.summary
        }
    }
}

public struct VoiceActionExecutionOutcome: Equatable, Sendable {
    public let toastMessage: String
    public let cardOutput: String?
    public let startedHoldLabel: String?

    public init(toastMessage: String, cardOutput: String? = nil, startedHoldLabel: String? = nil) {
        self.toastMessage = toastMessage
        self.cardOutput = cardOutput
        self.startedHoldLabel = startedHoldLabel
    }
}

/// Deterministic, zero-Screen-Recording macOS Action & Tool Routing engine for Voice Commands.
/// Supports built-in macOS actions (Apps, URLs, Apple Notes, Apple Reminders, Volume),
/// user-installed Apple Shortcuts, and custom local MCP stdio servers.
public enum VoiceActionEngine {
    public static let builtInTools: Set<String> = [
        "open_app",
        "open_url",
        "create_note",
        "create_reminder",
        "set_volume",
        "toggle_mute",
        "run_shortcut",
        "click_ui_element",
        "hold_ui_element",
        "release_ui_element",
        "trigger_menu_item",
        "type_text",
        "press_hotkey",
        "scroll",
        "wait",
        "media_control",
        "adjust_volume",
        "focus_window",
        "switch_browser_tab",
        "in_app_search",
        "click_screen_point",
        "inspect_screen_vision"
    ]

    public static let lowRiskTools: Set<String> = [
        "open_app",
        "open_url",
        "set_volume",
        "toggle_mute",
        "scroll",
        "wait",
        "release_ui_element",
        "media_control",
        "adjust_volume",
        "focus_window",
        "switch_browser_tab",
        "in_app_search",
        "inspect_screen_vision"
    ]

    // MARK: - Prompt Section & Directive Parsing

    /// Prefix-stable (cacheable) static tools block without changing timestamps or window UI elements.
    public static func buildStaticToolsPromptSection(
        shortcuts: [String],
        mcpTools: [MCPToolDescriptor],
        includeUITools: Bool = true,
        visionFallbackEnabled: Bool = false
    ) -> String {
        var lines: [String] = [
            "=== MACOS ACTIONS & TOOLS (use ONLY if the user explicitly asks to perform an action, NOT for text rewriting/translation/Q&A) ===",
            "If the user explicitly asks to perform an action below, output ONLY a single action block and nothing else:",
            "[[ACTION]]",
            "{\"tool\": \"<tool_name>\", \"args\": { ... }, \"summary\": \"<short human-readable summary in the user's language>\"}",
            "[[/ACTION]]",
            "",
            "Built-in macOS tools:",
            "- open_app: {\"name\": \"App Name\"} — open or focus a macOS app (e.g. Safari, Telegram, Slack, Notes, Zoom, Terminal).",
            "- open_url: {\"url\": \"https://...\"} — open a web URL (http/https/mailto) or web search in default browser.",
            "- create_note: {\"title\": \"Note Title\", \"body\": \"Plain text or bullet lines\"} — create a new note in Apple Notes.",
            "- create_reminder: {\"title\": \"Reminder title\", \"due_iso\": \"YYYY-MM-DDTHH:MM\" (optional), \"notes\": \"...\" (optional)} — create a reminder in Apple Reminders.",
            "- set_volume: {\"percent\": 0..100} — set macOS output volume.",
            "- toggle_mute: {} — mute or unmute macOS output audio.",
            "- type_text: {\"text\": \"...\", \"element_id\": <optional input id>, \"submit\": false} — paste text into the focused field (or focus element_id first); set submit: true only to also press Return/Send.",
            "- press_hotkey: {\"keys\": \"cmd+k\" | \"cmd+l\" | \"cmd+f\" | \"cmd+t\" | \"return\" | \"down\" | \"up\" | \"tab\" | \"escape\"} — send a keyboard shortcut. To close an in-app modal, dialog, or settings overlay, prefer clicking a visible Close/Done button or pressing `escape` rather than `cmd+w` (which closes the entire window).",
            "- scroll: {\"direction\": \"down\" | \"up\" | \"left\" | \"right\", \"amount\": 5} — scroll active view.",
            "- wait: {\"ms\": 400} — brief wait for UI/page load."
        ]

        if includeUITools {
            lines.append("- click_ui_element: {\"id\": <number>, \"label\": \"<element label>\"} — click a visible button, link, tab, or checkbox from ACTIVE WINDOW UI ELEMENTS below.")
            lines.append("- hold_ui_element: {\"id\": <number>, \"label\": \"<element label>\"} — press and hold a visible button/control from ACTIVE WINDOW UI ELEMENTS below (in Live Mode stays held until released).")
            lines.append("- trigger_menu_item: {\"id\": <number>, \"path\": \"<Menu → Item>\"} — execute an app menu command from ACTIVE WINDOW UI ELEMENTS below.")
        }

        if visionFallbackEnabled {
            lines.append("- click_screen_point: {\"x\": 0.0..1.0, \"y\": 0.0..1.0, \"label\": \"<visual element label>\", \"double_click\": false, \"right_click\": false} — click a visual target inside the attached active window screenshot using normalized coordinates (x=0 left..1 right, y=0 top..1 bottom). Use ONLY when the target is missing from ACTIVE WINDOW UI ELEMENTS.")
            lines.append("- inspect_screen_vision: {\"reason\": \"<what to inspect visually>\"} — request a fresh screenshot of the frontmost window for the next turn when Accessibility elements are insufficient.")
        }

        if !shortcuts.isEmpty {
            let listed = shortcuts.prefix(25).joined(separator: ", ")
            lines.append("- run_shortcut: {\"name\": \"Exact Shortcut Name\", \"input\": \"optional text\"} — run one of the user's installed Apple Shortcuts: [\(listed)].")
        }

        if !mcpTools.isEmpty {
            lines.append("")
            lines.append("Connected MCP tools:")
            for tool in mcpTools.prefix(30) {
                let schema = tool.inputSchemaSummary.isEmpty ? "" : " args(\(tool.inputSchemaSummary))"
                let desc = tool.description.isEmpty ? "" : " — \(tool.description)"
                lines.append("- \(tool.qualifiedName):\(schema)\(desc)")
            }
        }

        return lines.joined(separator: "\n")
    }

    /// Dynamic per-request context (current timestamp + active window UI elements) kept outside the cached prefix.
    public static func buildDynamicToolsContextSection(
        uiSnapshot: UIInspectionSnapshot? = nil,
        referenceDate: Date = Date()
    ) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "EEEE, yyyy-MM-dd HH:mm"
        let nowStr = df.string(from: referenceDate)

        var parts: [String] = ["Current local date & time: \(nowStr)"]
        if let uiSnapshot, !uiSnapshot.isEmpty {
            let uiBlock = UIInspectorEngine.formatForPrompt(uiSnapshot)
            if !uiBlock.isEmpty {
                parts.append(uiBlock)
            }
        }
        return parts.joined(separator: "\n\n")
    }

    public static func buildToolsPromptSection(
        shortcuts: [String],
        mcpTools: [MCPToolDescriptor],
        uiSnapshot: UIInspectionSnapshot? = nil,
        referenceDate: Date = Date(),
        visionFallbackEnabled: Bool = false
    ) -> String {
        let staticPart = buildStaticToolsPromptSection(
            shortcuts: shortcuts,
            mcpTools: mcpTools,
            includeUITools: uiSnapshot != nil && !(uiSnapshot?.isEmpty ?? true),
            visionFallbackEnabled: visionFallbackEnabled
        )
        let dynamicPart = buildDynamicToolsContextSection(
            uiSnapshot: uiSnapshot,
            referenceDate: referenceDate
        )
        return "\(staticPart)\n\n\(dynamicPart)"
    }

    /// Builds a structured `VoiceActionPlan` from a decoded JSON object dictionary.
    static func buildPlan(
        from obj: [String: Any],
        commandText: String,
        referencedMeetings: [String] = [],
        uiSnapshot: UIInspectionSnapshot? = nil
    ) -> VoiceActionPlan? {
        guard let tool = (obj["tool"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !tool.isEmpty else {
            return nil
        }

        guard builtInTools.contains(tool) || tool.hasPrefix("mcp::") else {
            return nil
        }

        let argsDict = (obj["args"] as? [String: Any]) ?? [:]
        let rawArgsData = (try? JSONSerialization.data(withJSONObject: argsDict)) ?? Data("{}".utf8)
        let summary = ((obj["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? commandText

        let previews = buildArgPreviews(argsDict)
        let risk: VoiceActionRisk
        switch tool {
        case "click_ui_element", "hold_ui_element", "trigger_menu_item":
            let elId: Int? = (argsDict["id"] as? Int) ?? (argsDict["id"] as? String).flatMap(Int.init)
            let labelStr = (argsDict["label"] as? String) ?? (argsDict["path"] as? String) ?? summary
            let matchedEl = elId.flatMap { uiSnapshot?.element(withId: $0) }
            let sensitive = (matchedEl?.isSensitive ?? false) || UIInspectorEngine.isSensitiveLabel(labelStr)
            risk = sensitive ? .medium : .low
        case "type_text":
            risk = (argsDict["submit"] as? Bool) == true ? .medium : .low
        case "press_hotkey":
            let keys = (argsDict["keys"] as? String) ?? ""
            let sensitive = InputPrimitivesEngine.isSensitiveHotkey(keys, appBundleId: uiSnapshot?.appBundleId ?? "")
            risk = sensitive ? .medium : .low
        case "click_screen_point":
            let labelStr = (argsDict["label"] as? String) ?? ""
            let sensitive = UIInspectorEngine.isSensitiveLabel(labelStr)
                || UIInspectorEngine.isSensitiveLabel(summary)
            risk = sensitive ? .medium : .low
        case "inspect_screen_vision":
            risk = .low
        case "scroll", "wait":
            risk = .low
        default:
            risk = lowRiskTools.contains(tool) ? .low : .medium
        }

        return VoiceActionPlan(
            tool: tool,
            rawArgumentsData: rawArgsData,
            argumentPreviews: previews,
            summary: summary,
            commandText: commandText,
            risk: risk,
            referencedMeetings: referencedMeetings
        )
    }

    private static func stripMarkdownCodeFence(_ raw: String) -> String {
        var str = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if str.hasPrefix("```") {
            var lines = str.components(separatedBy: .newlines)
            if lines.count >= 2 {
                lines.removeFirst()
                if let last = lines.last, last.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("```") {
                    lines.removeLast()
                }
                str = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return str
    }

    /// Parses an `[[ACTION]] { ... } [[/ACTION]]` block returned by the LLM into a structured `VoiceActionPlan`.
    public static func parseActionDirective(
        from response: String,
        commandText: String,
        referencedMeetings: [String] = [],
        uiSnapshot: UIInspectionSnapshot? = nil
    ) -> VoiceActionPlan? {
        let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = try? NSRegularExpression(pattern: #"(?s)\[\[ACTION\]\]\s*(.*?)\s*\[\[/ACTION\]\]"#) else {
            return nil
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = regex.firstMatch(in: trimmed, range: range),
              match.numberOfRanges >= 2,
              let innerRange = Range(match.range(at: 1), in: trimmed) else {
            return nil
        }

        let jsonStr = stripMarkdownCodeFence(String(trimmed[innerRange]))
        guard let data = jsonStr.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        return buildPlan(
            from: obj,
            commandText: commandText,
            referencedMeetings: referencedMeetings,
            uiSnapshot: uiSnapshot
        )
    }

    /// Parses a multi-step agent turn response into a structured `AgentTurnDirective`.
    /// Checks in priority order: `[[DONE]]`, `[[FETCH_MEETING: id]]`, `[[ACTIONS]]` batch (max 4), single `[[ACTION]]`.
    public static func parseAgentDirective(
        from response: String,
        commandText: String,
        referencedMeetings: [String] = [],
        uiSnapshot: UIInspectionSnapshot? = nil
    ) -> AgentTurnDirective? {
        let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fullRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)

        // 1. [[DONE]] ... [[/DONE]]
        if let doneRegex = try? NSRegularExpression(pattern: #"(?s)\[\[DONE\]\]\s*(.*?)\s*\[\[/DONE\]\]"#),
           let match = doneRegex.firstMatch(in: trimmed, range: fullRange),
           match.numberOfRanges >= 2,
           let innerRange = Range(match.range(at: 1), in: trimmed) {
            let message = String(trimmed[innerRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            return .done(message: message)
        }

        // 2. [[FETCH_MEETING: id]]
        if let meetingId = MeetingContextRetriever.parseFetchMeetingDirective(from: trimmed) {
            return .needMeeting(id: meetingId)
        }

        // 3. [[ACTIONS]] [ {...}, {...} ] [[/ACTIONS]] (capped to max 4 actions per batch)
        if let batchRegex = try? NSRegularExpression(pattern: #"(?s)\[\[ACTIONS\]\]\s*(.*?)\s*\[\[/ACTIONS\]\]"#),
           let match = batchRegex.firstMatch(in: trimmed, range: fullRange),
           match.numberOfRanges >= 2,
           let innerRange = Range(match.range(at: 1), in: trimmed) {
            let jsonStr = stripMarkdownCodeFence(String(trimmed[innerRange]))
            if let data = jsonStr.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) {
                if let array = parsed as? [[String: Any]] {
                    let plans = array.compactMap {
                        buildPlan(
                            from: $0,
                            commandText: commandText,
                            referencedMeetings: referencedMeetings,
                            uiSnapshot: uiSnapshot
                        )
                    }.prefix(4)
                    if !plans.isEmpty {
                        return .actions(Array(plans))
                    }
                } else if let singleObj = parsed as? [String: Any],
                          let plan = buildPlan(
                            from: singleObj,
                            commandText: commandText,
                            referencedMeetings: referencedMeetings,
                            uiSnapshot: uiSnapshot
                          ) {
                    return .actions([plan])
                }
            }
        }

        // 4. Single [[ACTION]] { ... } [[/ACTION]]
        if let plan = parseActionDirective(
            from: trimmed,
            commandText: commandText,
            referencedMeetings: referencedMeetings,
            uiSnapshot: uiSnapshot
        ) {
            return .actions([plan])
        }

        return nil
    }

    /// Recommended settle delay (in milliseconds) after executing a tool before re-observing UI state.
    public static func defaultPostActionDelayMs(for tool: String) -> UInt64 {
        switch tool {
        case "open_app": return 450
        case "open_url": return 500
        case "click_ui_element": return 260
        case "click_screen_point": return 260
        case "trigger_menu_item": return 260
        case "press_hotkey": return 220
        case "type_text": return 200
        case "scroll": return 200
        case "wait": return 0
        case "inspect_screen_vision": return 0
        default: return 150
        }
    }

    /// Validates that a URL is safe to open (only http, https, or mailto).
    public static func validatedWebURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://") || trimmed.lowercased().hasPrefix("mailto:")
            ? trimmed
            : "https://\(trimmed)"
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              ["http", "https", "mailto"].contains(scheme) else {
            return nil
        }
        return url
    }

    // MARK: - Apple Shortcuts Discovery

    public static func discoverInstalledShortcuts() async -> [String] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let result = runProcessSync(
                    executable: "/usr/bin/shortcuts",
                    arguments: ["list"],
                    timeoutSeconds: 6
                )
                guard result.exitCode == 0 else {
                    continuation.resume(returning: [])
                    return
                }
                let names = result.stdout
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                continuation.resume(returning: names)
            }
        }
    }

    // MARK: - Execution

    public static func execute(
        plan: VoiceActionPlan,
        mcpServers: [MCPServerConfig],
        uiSnapshot: UIInspectionSnapshot? = nil,
        installedApps: [InstalledAppInfo]? = nil,
        availableShortcuts: [String]? = nil,
        isLiveActionMode: Bool = false,
        visionWindowFrame: CGRect? = nil
    ) async throws -> VoiceActionExecutionOutcome {
        let args = (try? JSONSerialization.jsonObject(with: plan.rawArgumentsData) as? [String: Any]) ?? [:]

        switch plan.tool {
        case "open_app":
            guard let name = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                throw VoiceActionError.invalidArguments("name")
            }

            // 1. Direct bundle path launch (set by exact or user-confirmed partial app match)
            if let path = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !path.isEmpty,
               FileManager.default.fileExists(atPath: path) {
                let res = await runProcessAsync(executable: "/usr/bin/open", arguments: [path], timeoutSeconds: 8)
                guard res.exitCode == 0 else {
                    throw VoiceActionError.executionFailed(res.stderr.isEmpty ? "Could not open \(name)" : res.stderr)
                }
                return VoiceActionExecutionOutcome(
                    toastMessage: L10n.tr("Opened \(name)", ru: "Открыто: \(name)")
                )
            }

            // 2. Resolve against installed macOS apps: exact launches directly; substring/fuzzy proposes confirmation
            let apps = installedApps ?? PartialMatchResolver.cachedInstalledApps()
            switch PartialMatchResolver.resolveApp(query: name, installedApps: apps) {
            case .exact(let app):
                let openArgs: [String]
                if let bundlePath = app.bundlePath, FileManager.default.fileExists(atPath: bundlePath) {
                    openArgs = [bundlePath]
                } else {
                    openArgs = ["-a", app.name]
                }
                let res = await runProcessAsync(executable: "/usr/bin/open", arguments: openArgs, timeoutSeconds: 8)
                guard res.exitCode == 0 else {
                    throw VoiceActionError.executionFailed(res.stderr.isEmpty ? "Could not open \(app.name)" : res.stderr)
                }
                return VoiceActionExecutionOutcome(
                    toastMessage: L10n.tr("Opened \(app.name)", ru: "Открыто: \(app.name)")
                )

            case .partial(let matches):
                if let proposal = PartialMatchResolver.makePartialAppProposalPlan(
                    query: name,
                    matches: matches,
                    commandText: plan.commandText,
                    referencedMeetings: plan.referencedMeetings
                ) {
                    throw VoiceActionError.partialMatchConfirmationRequired(proposal)
                }

            case .none:
                break
            }

            // 3. Fallback to macOS LaunchServices (-a) for apps outside standard scanned folders
            let res = await runProcessAsync(executable: "/usr/bin/open", arguments: ["-a", name], timeoutSeconds: 8)
            guard res.exitCode == 0 else {
                throw VoiceActionError.executionFailed(res.stderr.isEmpty ? "Could not open \(name)" : res.stderr)
            }
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Opened \(name)", ru: "Открыто: \(name)")
            )

        case "open_url":
            guard let raw = args["url"] as? String else {
                throw VoiceActionError.invalidArguments("url")
            }
            guard let url = validatedWebURL(from: raw) else {
                throw VoiceActionError.unsafeURL(raw)
            }
            let opened = await MainActor.run { NSWorkspace.shared.open(url) }
            guard opened else {
                throw VoiceActionError.executionFailed(L10n.tr("Failed to open URL", ru: "Не удалось открыть ссылку"))
            }
            let host = url.host ?? url.absoluteString
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Opened \(host)", ru: "Открыто: \(host)")
            )

        case "set_volume":
            let pct: Int
            if let i = args["percent"] as? Int {
                pct = i
            } else if let d = args["percent"] as? Double {
                pct = Int(d.rounded())
            } else if let s = args["percent"] as? String, let i = Int(s) {
                pct = i
            } else {
                throw VoiceActionError.invalidArguments("percent")
            }
            let clamped = max(0, min(100, pct))
            let script = """
            on run argv
                set v to (item 1 of argv as integer)
                set volume output volume v
            end run
            """
            let res = await runProcessAsync(
                executable: "/usr/bin/osascript",
                arguments: ["-e", script, "--", "\(clamped)"],
                timeoutSeconds: 6
            )
            guard res.exitCode == 0 else {
                throw VoiceActionError.executionFailed(res.stderr.isEmpty ? "Could not set volume" : res.stderr)
            }
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Volume \(clamped)%", ru: "Громкость \(clamped)%")
            )

        case "toggle_mute":
            let script = """
            set curMuted to output muted of (get volume settings)
            set volume output muted (not curMuted)
            if not curMuted then
                return "muted"
            else
                return "unmuted"
            end if
            """
            let res = await runProcessAsync(
                executable: "/usr/bin/osascript",
                arguments: ["-e", script],
                timeoutSeconds: 6
            )
            guard res.exitCode == 0 else {
                throw VoiceActionError.executionFailed(res.stderr.isEmpty ? "Could not toggle mute" : res.stderr)
            }
            let isMuted = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "muted"
            return VoiceActionExecutionOutcome(
                toastMessage: isMuted
                    ? L10n.tr("Audio muted", ru: "Звук выключен")
                    : L10n.tr("Audio unmuted", ru: "Звук включён")
            )

        case "create_note":
            let title = ((args["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let body = ((args["body"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty || !body.isEmpty else {
                throw VoiceActionError.invalidArguments("title/body")
            }
            let html = buildAppleNotesHTML(title: title, body: body)
            let script = """
            on run argv
                set noteHTML to item 1 of argv
                tell application "Notes"
                    set targetFolder to default folder of default account
                    make new note at targetFolder with properties {body:noteHTML}
                end tell
            end run
            """
            let res = await runProcessAsync(
                executable: "/usr/bin/osascript",
                arguments: ["-e", script, "--", html],
                timeoutSeconds: 10
            )
            guard res.exitCode == 0 else {
                throw VoiceActionError.executionFailed(res.stderr.isEmpty ? "Apple Notes failed" : res.stderr)
            }
            let label = title.isEmpty ? L10n.tr("Note saved", ru: "Заметка сохранена") : title
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Note saved: \(label)", ru: "Заметка в Notes: \(label)")
            )

        case "create_reminder":
            guard let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
                throw VoiceActionError.invalidArguments("title")
            }
            let notes = ((args["notes"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let dueISO = ((args["due_iso"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let dueComponents = parseISOComponents(dueISO)

            let script: String
            var argv: [String]
            if let comps = dueComponents {
                script = """
                on run argv
                    set remTitle to item 1 of argv
                    set remNotes to item 2 of argv
                    set d to current date
                    set day of d to 1
                    set year of d to (item 3 of argv as integer)
                    set month of d to (item 4 of argv as integer)
                    set day of d to (item 5 of argv as integer)
                    set hours of d to (item 6 of argv as integer)
                    set minutes of d to (item 7 of argv as integer)
                    set seconds of d to 0
                    tell application "Reminders"
                        set targetList to default list
                        if remNotes is not "" then
                            make new reminder at end of targetList with properties {name:remTitle, body:remNotes, remind me date:d}
                        else
                            make new reminder at end of targetList with properties {name:remTitle, remind me date:d}
                        end if
                    end tell
                end run
                """
                argv = [title, notes, "\(comps.year)", "\(comps.month)", "\(comps.day)", "\(comps.hour)", "\(comps.minute)"]
            } else {
                script = """
                on run argv
                    set remTitle to item 1 of argv
                    set remNotes to item 2 of argv
                    tell application "Reminders"
                        set targetList to default list
                        if remNotes is not "" then
                            make new reminder at end of targetList with properties {name:remTitle, body:remNotes}
                        else
                            make new reminder at end of targetList with properties {name:remTitle}
                        end if
                    end tell
                end run
                """
                argv = [title, notes]
            }

            let res = await runProcessAsync(
                executable: "/usr/bin/osascript",
                arguments: ["-e", script, "--"] + argv,
                timeoutSeconds: 10
            )
            guard res.exitCode == 0 else {
                throw VoiceActionError.executionFailed(res.stderr.isEmpty ? "Apple Reminders failed" : res.stderr)
            }
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Reminder created: \(title)", ru: "Напоминание: \(title)")
            )

        case "run_shortcut":
            guard let name = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                throw VoiceActionError.invalidArguments("name")
            }
            var resolvedName = name
            if let shortcuts = availableShortcuts, !shortcuts.isEmpty {
                switch PartialMatchResolver.resolveShortcut(query: name, shortcuts: shortcuts) {
                case .exact(let exact):
                    resolvedName = exact
                case .partial(let matches):
                    if let proposal = PartialMatchResolver.makePartialShortcutProposalPlan(
                        query: name,
                        matches: matches,
                        commandText: plan.commandText,
                        referencedMeetings: plan.referencedMeetings
                    ) {
                        throw VoiceActionError.partialMatchConfirmationRequired(proposal)
                    }
                case .none:
                    break
                }
            }

            let input = ((args["input"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var cliArgs = ["run", resolvedName]
            var tempInputURL: URL?
            if !input.isEmpty {
                let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("memeet-shortcut-\(UUID().uuidString).txt")
                try input.write(to: tmp, atomically: true, encoding: .utf8)
                tempInputURL = tmp
                cliArgs += ["-i", tmp.path]
            }
            defer {
                if let tempInputURL { try? FileManager.default.removeItem(at: tempInputURL) }
            }

            let res = await runProcessAsync(executable: "/usr/bin/shortcuts", arguments: cliArgs, timeoutSeconds: 25)
            guard res.exitCode == 0 else {
                if availableShortcuts == nil {
                    let discovered = await discoverInstalledShortcuts()
                    if case .partial(let matches) = PartialMatchResolver.resolveShortcut(query: name, shortcuts: discovered),
                       let proposal = PartialMatchResolver.makePartialShortcutProposalPlan(
                           query: name,
                           matches: matches,
                           commandText: plan.commandText,
                           referencedMeetings: plan.referencedMeetings
                       ) {
                        throw VoiceActionError.partialMatchConfirmationRequired(proposal)
                    }
                }
                throw VoiceActionError.executionFailed(res.stderr.isEmpty ? "Shortcut \"\(resolvedName)\" failed" : res.stderr)
            }
            let out = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Shortcut ran: \(resolvedName)", ru: "Шорткат выполнен: \(resolvedName)"),
                cardOutput: out.isEmpty ? nil : out
            )

        case "click_ui_element":
            guard let uiSnapshot, !uiSnapshot.isEmpty else {
                throw VoiceActionError.executionFailed(L10n.tr(
                    "Active window UI snapshot unavailable",
                    ru: "Снимок интерфейса активного окна недоступен"
                ))
            }
            let parsedId: Int? = (args["id"] as? Int) ?? (args["id"] as? String).flatMap(Int.init)
            if let targetId = parsedId, uiSnapshot.element(withId: targetId) != nil {
                let pressed = try await MainActor.run {
                    try UIInspectorEngine.press(elementId: targetId, in: uiSnapshot)
                }
                return VoiceActionExecutionOutcome(
                    toastMessage: L10n.tr("Clicked: \(pressed.label)", ru: "Нажато: \(pressed.label)")
                )
            }

            // Fallback when ID is missing or stale: resolve by label (exact presses directly; partial proposes confirmation)
            let fallbackQuery = ((args["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
                .flatMap { $0.isEmpty ? nil : $0 } ?? plan.summary
            if !fallbackQuery.isEmpty {
                switch PartialMatchResolver.resolveUIElements(query: fallbackQuery, in: uiSnapshot) {
                case .exact(let el):
                    let pressed = try await MainActor.run {
                        try UIInspectorEngine.press(elementId: el.id, in: uiSnapshot)
                    }
                    return VoiceActionExecutionOutcome(
                        toastMessage: L10n.tr("Clicked: \(pressed.label)", ru: "Нажато: \(pressed.label)")
                    )
                case .partial(let matches):
                    if let proposal = PartialMatchResolver.makePartialUIProposalPlan(
                        query: fallbackQuery,
                        matches: matches,
                        commandText: plan.commandText,
                        referencedMeetings: plan.referencedMeetings
                    ) {
                        throw VoiceActionError.partialMatchConfirmationRequired(proposal)
                    }
                case .none:
                    break
                }
            }

            guard let targetId = parsedId else {
                throw VoiceActionError.invalidArguments("id")
            }
            let pressed = try await MainActor.run {
                try UIInspectorEngine.press(elementId: targetId, in: uiSnapshot)
            }
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Clicked: \(pressed.label)", ru: "Нажато: \(pressed.label)")
            )

        case "hold_ui_element":
            guard let uiSnapshot, !uiSnapshot.isEmpty else {
                throw VoiceActionError.executionFailed(L10n.tr(
                    "Active window UI snapshot unavailable",
                    ru: "Снимок интерфейса активного окна недоступен"
                ))
            }
            let explicitDurationMs: Int? = (args["duration_ms"] as? Int)
                ?? (args["duration_ms"] as? Double).map { Int($0.rounded()) }
                ?? (args["duration_ms"] as? String).flatMap(Int.init)

            func performHold(elementId: Int) async throws -> VoiceActionExecutionOutcome {
                if isLiveActionMode && explicitDurationMs == nil {
                    let held = try await MainActor.run {
                        try UIInspectorEngine.beginHold(elementId: elementId, in: uiSnapshot)
                    }
                    return VoiceActionExecutionOutcome(
                        toastMessage: L10n.tr(
                            "Holding: \(held.label) · say \"release\"",
                            ru: "Зажато: \(held.label) · скажите «отпусти»"
                        ),
                        startedHoldLabel: held.label
                    )
                } else {
                    let durationMs = explicitDurationMs ?? 1500
                    let held = try await UIInspectorEngine.holdTemporarily(
                        elementId: elementId,
                        in: uiSnapshot,
                        durationMs: durationMs
                    )
                    return VoiceActionExecutionOutcome(
                        toastMessage: L10n.tr("Held: \(held.label)", ru: "Удержано: \(held.label)")
                    )
                }
            }

            let parsedId: Int? = (args["id"] as? Int) ?? (args["id"] as? String).flatMap(Int.init)
            if let targetId = parsedId, uiSnapshot.element(withId: targetId) != nil {
                return try await performHold(elementId: targetId)
            }

            let fallbackQuery = ((args["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
                .flatMap { $0.isEmpty ? nil : $0 } ?? plan.summary
            if !fallbackQuery.isEmpty {
                switch PartialMatchResolver.resolveUIElements(query: fallbackQuery, in: uiSnapshot) {
                case .exact(let el):
                    return try await performHold(elementId: el.id)
                case .partial(let matches):
                    if let proposal = PartialMatchResolver.makePartialUIProposalPlan(
                        query: fallbackQuery,
                        matches: matches,
                        commandText: plan.commandText,
                        referencedMeetings: plan.referencedMeetings,
                        hold: true
                    ) {
                        throw VoiceActionError.partialMatchConfirmationRequired(proposal)
                    }
                case .none:
                    break
                }
            }

            guard let targetId = parsedId else {
                throw VoiceActionError.invalidArguments("id")
            }
            return try await performHold(elementId: targetId)

        case "release_ui_element":
            let released = await MainActor.run {
                UIInspectorEngine.releaseActiveHold()
            }
            if let released {
                return VoiceActionExecutionOutcome(
                    toastMessage: L10n.tr("Released: \(released)", ru: "Отпущено: \(released)")
                )
            }
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Nothing held", ru: "Ничего не зажато")
            )

        case "trigger_menu_item":
            guard let uiSnapshot, !uiSnapshot.isEmpty else {
                throw VoiceActionError.executionFailed(L10n.tr(
                    "Active app menu bar unavailable",
                    ru: "Меню активного приложения недоступно"
                ))
            }
            let targetId: Int? = (args["id"] as? Int) ?? (args["id"] as? String).flatMap(Int.init)
            let path = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

            if let targetId, let el = uiSnapshot.element(withId: targetId), el.kind == .menuItem {
                let pressed = try await MainActor.run {
                    try UIInspectorEngine.press(elementId: targetId, in: uiSnapshot)
                }
                return VoiceActionExecutionOutcome(
                    toastMessage: L10n.tr("Menu: \(pressed.label)", ru: "Меню: \(pressed.label)")
                )
            }

            if let path, !path.isEmpty {
                switch PartialMatchResolver.resolveUIElements(query: path, in: uiSnapshot, preferMenu: true) {
                case .exact(let el):
                    let pressed = try await MainActor.run {
                        try UIInspectorEngine.press(elementId: el.id, in: uiSnapshot)
                    }
                    return VoiceActionExecutionOutcome(
                        toastMessage: L10n.tr("Menu: \(pressed.label)", ru: "Меню: \(pressed.label)")
                    )
                case .partial(let matches):
                    if let proposal = PartialMatchResolver.makePartialUIProposalPlan(
                        query: path,
                        matches: matches,
                        commandText: plan.commandText,
                        referencedMeetings: plan.referencedMeetings
                    ) {
                        throw VoiceActionError.partialMatchConfirmationRequired(proposal)
                    }
                case .none:
                    break
                }
            }

            let pressed = try await MainActor.run {
                try UIInspectorEngine.triggerMenuItem(id: targetId, path: path, in: uiSnapshot)
            }
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Menu: \(pressed.label)", ru: "Меню: \(pressed.label)")
            )

        case "type_text":
            guard let text = args["text"] as? String, !text.isEmpty else {
                throw VoiceActionError.invalidArguments("text")
            }
            let elementId: Int? = (args["element_id"] as? Int)
                ?? (args["element_id"] as? String).flatMap(Int.init)
            let submit = (args["submit"] as? Bool) ?? false
            if let elId = elementId, let uiSnapshot {
                await MainActor.run {
                    _ = UIInspectorEngine.focus(elementId: elId, in: uiSnapshot)
                }
                try await Task.sleep(nanoseconds: 90_000_000)
            }
            try await InputPrimitivesEngine.typeText(text, submit: submit)
            let preview = text
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let clipped = preview.count > 40 ? String(preview.prefix(40)) + "…" : preview
            return VoiceActionExecutionOutcome(
                toastMessage: submit
                    ? L10n.tr("Typed & sent: \(clipped)", ru: "Введено и отправлено: \(clipped)")
                    : L10n.tr("Typed: \(clipped)", ru: "Введено: \(clipped)")
            )

        case "press_hotkey":
            guard let keys = (args["keys"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !keys.isEmpty else {
                throw VoiceActionError.invalidArguments("keys")
            }
            let formatted = try await MainActor.run {
                try InputPrimitivesEngine.pressHotkey(keys)
            }
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Pressed: \(formatted)", ru: "Нажато: \(formatted)")
            )

        case "scroll":
            let rawDir = (args["direction"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let direction = (rawDir?.isEmpty == false) ? rawDir! : "down"
            let amount: Int
            if let i = args["amount"] as? Int {
                amount = i
            } else if let d = args["amount"] as? Double {
                amount = Int(d.rounded())
            } else if let s = args["amount"] as? String, let i = Int(s) {
                amount = i
            } else {
                amount = 5
            }
            try await MainActor.run {
                try InputPrimitivesEngine.scroll(direction: direction, amount: amount)
            }
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Scrolled \(direction)", ru: "Прокрутка: \(direction)")
            )

        case "wait":
            let rawMs: Int
            if let i = args["ms"] as? Int {
                rawMs = i
            } else if let d = args["ms"] as? Double {
                rawMs = Int(d.rounded())
            } else if let s = args["ms"] as? String, let i = Int(s) {
                rawMs = i
            } else {
                rawMs = 400
            }
            let clamped = max(100, min(2500, rawMs))
            try await Task.sleep(nanoseconds: UInt64(clamped) * 1_000_000)
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Waited \(clamped)ms", ru: "Пауза \(clamped) мс")
            )

        case "media_control":
            guard let action = (args["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !action.isEmpty else {
                throw VoiceActionError.invalidArguments("action")
            }
            let label = try await MainActor.run {
                try MediaAndWindowEngine.sendMediaKey(action)
            }
            return VoiceActionExecutionOutcome(toastMessage: label)

        case "adjust_volume":
            let delta: Int
            if let i = args["delta"] as? Int {
                delta = i
            } else if let d = args["delta"] as? Double {
                delta = Int(d.rounded())
            } else if let s = args["delta"] as? String, let i = Int(s) {
                delta = i
            } else {
                throw VoiceActionError.invalidArguments("delta")
            }
            let newPercent = try await MediaAndWindowEngine.adjustVolume(deltaPercent: delta)
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Volume \(newPercent)%", ru: "Громкость \(newPercent)%")
            )

        case "focus_window":
            let pidValue: Int32
            if let i = args["pid"] as? Int {
                pidValue = Int32(i)
            } else if let n = args["pid"] as? NSNumber {
                pidValue = n.int32Value
            } else {
                throw VoiceActionError.invalidArguments("pid")
            }
            let windowIndex = (args["window_index"] as? Int) ?? (args["window_index"] as? NSNumber)?.intValue ?? 0
            let title = args["title"] as? String
            let focusedTitle = try await MainActor.run {
                try MediaAndWindowEngine.focusWindow(pid: pidValue, windowIndex: windowIndex, title: title)
            }
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Switched to \(focusedTitle)", ru: "Окно: \(focusedTitle)")
            )

        case "switch_browser_tab":
            guard let appName = (args["app_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !appName.isEmpty else {
                throw VoiceActionError.invalidArguments("app_name")
            }
            let windowIndex = (args["window_index"] as? Int) ?? (args["window_index"] as? NSNumber)?.intValue ?? 1
            let tabIndex = (args["tab_index"] as? Int) ?? (args["tab_index"] as? NSNumber)?.intValue ?? 1
            let tabTitle = try await MediaAndWindowEngine.activateBrowserTab(
                appName: appName,
                windowIndex: windowIndex,
                tabIndex: tabIndex
            )
            return VoiceActionExecutionOutcome(
                toastMessage: L10n.tr("Tab: \(tabTitle)", ru: "Вкладка: \(tabTitle)")
            )

        case "in_app_search":
            guard let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !query.isEmpty else {
                throw VoiceActionError.invalidArguments("query")
            }
            let shortcut = (args["shortcut"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "cmd+f"
            let elementId: Int? = (args["element_id"] as? Int) ?? (args["element_id"] as? String).flatMap(Int.init)
            let msg = try await MediaAndWindowEngine.executeInAppSearch(
                query: query,
                shortcut: shortcut,
                elementId: elementId,
                uiSnapshot: uiSnapshot
            )
            return VoiceActionExecutionOutcome(toastMessage: msg)

        case "click_screen_point":
            guard let normX = parseDoubleArg(args["x"]),
                  let normY = parseDoubleArg(args["y"]) else {
                throw VoiceActionError.invalidArguments("x/y")
            }
            let doubleClick = parseBoolArg(args["double_click"]) ?? false
            let rightClick = parseBoolArg(args["right_click"]) ?? false
            let label = ((args["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
                .flatMap { $0.isEmpty ? nil : $0 }

            let resolvedFrame = visionWindowFrame ?? VisionScreenCapture.frontmostWindowFrame()
            guard let frame = resolvedFrame, frame.width > 0, frame.height > 0 else {
                throw VoiceActionError.executionFailed(L10n.tr(
                    "Active window bounds unavailable for screen click",
                    ru: "Не удалось определить границы активного окна для клика"
                ))
            }

            let screenPoint = VisionScreenCapture.resolveScreenPoint(
                normX: normX,
                normY: normY,
                windowFrame: frame
            )
            let clicked = await MainActor.run {
                InputPrimitivesEngine.clickAtScreenPoint(
                    screenPoint,
                    doubleClick: doubleClick,
                    rightClick: rightClick
                )
            }
            guard clicked else {
                throw VoiceActionError.executionFailed(L10n.tr(
                    "Accessibility permission required to click screen point",
                    ru: "Требуется разрешение Универсального доступа для клика по экрану"
                ))
            }

            let pctX = Int((min(1.0, max(0.0, normX)) * 100.0).rounded())
            let pctY = Int((min(1.0, max(0.0, normY)) * 100.0).rounded())
            let targetDesc = label ?? "(\(pctX)%, \(pctY)%)"
            let toast: String
            if doubleClick {
                toast = L10n.tr("Double-clicked: \(targetDesc)", ru: "Двойной клик: \(targetDesc)")
            } else if rightClick {
                toast = L10n.tr("Right-clicked: \(targetDesc)", ru: "Правый клик: \(targetDesc)")
            } else {
                toast = L10n.tr("Clicked: \(targetDesc)", ru: "Нажато: \(targetDesc)")
            }
            return VoiceActionExecutionOutcome(toastMessage: toast)

        case "inspect_screen_vision":
            guard visionWindowFrame != nil || VisionScreenCapture.isScreenRecordingAuthorized() else {
                throw VoiceActionError.executionFailed(L10n.tr(
                    "Screen Recording permission required for Vision Fallback",
                    ru: "Требуется разрешение «Запись экрана» для визуального режима"
                ))
            }
            let reason = ((args["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
                .flatMap { $0.isEmpty ? nil : $0 }
            let toast: String
            if let reason {
                toast = L10n.tr("Inspecting screen: \(reason)", ru: "Анализ экрана: \(reason)")
            } else {
                toast = L10n.tr("Captured window for visual inspection", ru: "Сделан снимок окна для визуального анализа")
            }
            return VoiceActionExecutionOutcome(toastMessage: toast)

        default:
            if plan.tool.hasPrefix("mcp::") {
                let pieces = plan.tool.components(separatedBy: "::")
                guard pieces.count >= 3 else {
                    throw VoiceActionError.unknownTool(plan.tool)
                }
                let serverId = pieces[1]
                let toolName = pieces.dropFirst(2).joined(separator: "::")
                guard let server = mcpServers.first(where: { $0.id == serverId && $0.isEnabled }) else {
                    throw VoiceActionError.mcpServerNotFound(serverId)
                }
                let output = try await MCPClient.callTool(
                    server: server,
                    toolName: toolName,
                    argumentsData: plan.rawArgumentsData
                )
                return VoiceActionExecutionOutcome(
                    toastMessage: L10n.tr("MCP \(server.name): \(toolName) done", ru: "MCP \(server.name): \(toolName) выполнено"),
                    cardOutput: output.isEmpty ? nil : output
                )
            }
            throw VoiceActionError.unknownTool(plan.tool)
        }
    }

    // MARK: - Helpers

    private static func parseDoubleArg(_ value: Any?) -> Double? {
        if let d = value as? Double {
            return d.isFinite ? d : nil
        }
        if let i = value as? Int {
            return Double(i)
        }
        if let n = value as? NSNumber {
            // Avoid accidentally converting JSON booleans into 0.0 / 1.0
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let s = value as? String,
           let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return d.isFinite ? d : nil
        }
        return nil
    }

    private static func parseBoolArg(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return n.boolValue
            }
        }
        if let s = value as? String {
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }

    private static func buildArgPreviews(_ dict: [String: Any]) -> [VoiceActionArgPreview] {
        dict.keys.sorted().prefix(5).compactMap { key in
            guard let val = dict[key] else { return nil }
            let rendered: String
            if let s = val as? String {
                rendered = s
            } else if let b = val as? Bool {
                rendered = b ? "true" : "false"
            } else if let n = val as? NSNumber {
                rendered = n.stringValue
            } else if let data = try? JSONSerialization.data(withJSONObject: val),
                      let str = String(data: data, encoding: .utf8) {
                rendered = str
            } else {
                rendered = "\(val)"
            }
            let clean = rendered.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            let clipped = clean.count > 140 ? String(clean.prefix(140)) + "…" : clean
            return VoiceActionArgPreview(key: key, value: clipped)
        }
    }

    private static func buildAppleNotesHTML(title: String, body: String) -> String {
        func escapeHTML(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
        var htmlParts: [String] = []
        if !title.isEmpty {
            htmlParts.append("<div><b>\(escapeHTML(title))</b></div>")
        }
        if !body.isEmpty {
            let lines = body.components(separatedBy: .newlines)
            for line in lines {
                if line.trimmingCharacters(in: .whitespaces).isEmpty {
                    htmlParts.append("<div><br></div>")
                } else {
                    htmlParts.append("<div>\(escapeHTML(line))</div>")
                }
            }
        }
        return htmlParts.joined()
    }

    struct DateParts {
        let year: Int
        let month: Int
        let day: Int
        let hour: Int
        let minute: Int
    }

    static func parseISOComponents(_ raw: String) -> DateParts? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Match YYYY-MM-DD optionally followed by T/space HH:MM
        let pattern = #"^(\d{4})-(\d{2})-(\d{2})(?:[T\s](\d{2}):(\d{2}))?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let m = regex.firstMatch(in: trimmed, range: range), m.numberOfRanges >= 4 else {
            return nil
        }
        func intGroup(_ idx: Int) -> Int? {
            let r = m.range(at: idx)
            guard r.location != NSNotFound, let sr = Range(r, in: trimmed) else { return nil }
            return Int(trimmed[sr])
        }
        guard let year = intGroup(1), let month = intGroup(2), let day = intGroup(3),
              (1...12).contains(month), (1...31).contains(day) else {
            return nil
        }
        let hour = min(23, max(0, intGroup(4) ?? 9))
        let minute = min(59, max(0, intGroup(5) ?? 0))
        return DateParts(year: year, month: month, day: day, hour: hour, minute: minute)
    }

    private struct ProcessOutput {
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
                let res = runProcessSync(executable: executable, arguments: arguments, timeoutSeconds: timeoutSeconds)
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
            return ProcessOutput(exitCode: -1, stdout: "", stderr: L10n.tr("Action timed out", ru: "Истекло время ожидания действия"))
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
