import Foundation
import AppKit
import ApplicationServices

public enum UIElementKind: String, Codable, Sendable {
    case button
    case link
    case tab
    case checkbox
    case popup
    case menuItem
    case textField
    case row

    public var promptTag: String {
        switch self {
        case .button: return "button"
        case .link: return "link"
        case .tab: return "tab"
        case .checkbox: return "checkbox"
        case .popup: return "popup"
        case .menuItem: return "menu"
        case .textField: return "input"
        case .row: return "row"
        }
    }
}

public struct InspectableUIElement: Identifiable, Equatable, Sendable {
    public let id: Int
    public let kind: UIElementKind
    public let label: String
    public let menuPath: [String]
    public let frame: CGRect?
    public let isSensitive: Bool
    public let isFocused: Bool

    public init(
        id: Int,
        kind: UIElementKind,
        label: String,
        menuPath: [String] = [],
        frame: CGRect? = nil,
        isSensitive: Bool = false,
        isFocused: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.menuPath = menuPath
        self.frame = frame
        self.isSensitive = isSensitive
        self.isFocused = isFocused
    }
}

/// Snapshot of visible interactive UI elements (buttons, links, tabs, checkboxes, popups)
/// and menu bar items of the frontmost macOS application (Chrome, Safari, Electron, native AppKit).
public final class UIInspectionSnapshot: @unchecked Sendable {
    public let appName: String
    public let appBundleId: String
    public let windowTitle: String
    public let elements: [InspectableUIElement]
    public let capturedAt: Date

    private let liveElements: [Int: AXUIElement]

    public init(
        appName: String = "",
        appBundleId: String = "",
        windowTitle: String = "",
        elements: [InspectableUIElement] = [],
        liveElements: [Int: AXUIElement] = [:],
        capturedAt: Date = Date()
    ) {
        self.appName = appName
        self.appBundleId = appBundleId
        self.windowTitle = windowTitle
        self.elements = elements
        self.liveElements = liveElements
        self.capturedAt = capturedAt
    }

    public var isEmpty: Bool { elements.isEmpty }

    public func element(withId id: Int) -> InspectableUIElement? {
        elements.first(where: { $0.id == id })
    }

    func liveAXElement(for id: Int) -> AXUIElement? {
        liveElements[id]
    }
}

/// Zero-Screen-Recording macOS UI inspector and clicker built on Accessibility (`AXUIElement`).
/// Works across Chrome, Safari, Electron (Slack, Telegram, Notion, Cursor/VS Code), and native apps.
public enum UIInspectorEngine {
    /// Keywords indicating destructive, financial, submission, or account-mutating UI actions
    /// that must always require confirmation when confirmation is enabled.
    private static let sensitiveKeywords: [String] = [
        // English
        "delete", "remove", "trash", "erase", "destroy", "reset", "clear all",
        "send", "submit", "post", "publish", "merge", "deploy", "approve",
        "pay", "purchase", "buy", "checkout", "confirm order", "transfer",
        "sign out", "log out", "logout", "quit", "shut down", "restart",
        // Russian
        "удалить", "удали", "очистить всё", "сбросить", "отправить", "отправь",
        "опубликовать", "подтвердить заказ", "оплатить", "купить", "перевести",
        "выйти", "завершить", "перезагрузить", "выключить"
    ]

    /// Spoken command cues suggesting the user wants to interact with a UI button, link, tab, or menu item.
    private static let uiCommandCues: [String] = [
        // Russian
        "нажми", "нажать", "кликни", "кликнуть", "зажми", "зажать", "удержи", "подержи",
        "отпусти", "отпустить", "отпускай", "кнопк", "вкладк", "таб",
        "меню", "переключи", "перейди на", "перейди в", "закрой", "открой вкладк",
        "обнови страниц", "перезагрузи", "экспортир", "сохрани как", "печать",
        "распечат", "ссылк", "чекбокс", "галочк", "выбери", "поставь галочк",
        "назад", "вперёд", "вперед", "новая вкладка", "новое окно",
        // English
        "click", "press", "tap", "hold", "long press", "release", "button", "link", "tab", "menu", "checkbox",
        "toggle", "switch to", "close tab", "new tab", "reload", "refresh",
        "export", "print", "go back", "go forward", "select", "submit", "open menu"
    ]

    /// Fast heuristic check for whether a voice command likely targets active window UI / menus.
    public static func looksLikeUICommand(_ command: String) -> Bool {
        let lower = command.lowercased()
        return uiCommandCues.contains { lower.contains($0) }
    }

    private static let multiStepSequencePhrases: [String] = [
        // Russian
        " и напиши", " и отправь", " и найди", " и нажми", " и открой",
        " и кликни", " и перейди", " и выбери", " и сохрани", " и создай",
        " и введи", " потом ", " затем ", " после этого ",
        // English
        " and write", " and send", " and message", " and find", " and search",
        " and click", " and open", " and type", " and then", " then "
    ]

    private static let crossAppMessagingPhrases: [String] = [
        "напиши в телеграм", "напиши в телегу", "напиши в слэк", "напиши в слак",
        "напиши в telegram", "напиши в slack",
        "отправь в телеграм", "отправь в слэк", "отправь в слак",
        "отправь в telegram", "отправь в slack",
        "message on telegram", "message in telegram",
        "message on slack", "message in slack",
        "send in slack", "send on slack",
        "send in telegram", "send on telegram"
    ]

    private static let multiStepOpenTokens: Set<String> = [
        "открой", "открыть", "open"
    ]

    private static let multiStepOpenPhrases: [String] = [
        "зайди в", "go to"
    ]

    private static let multiStepRussianActionPrefixes: [String] = [
        "напиши", "написать", "сообщени", "чат", "найди", "найти",
        "поищи", "поискать", "введи", "ввести", "вбей", "загугли"
    ]

    private static let multiStepEnglishActionTokens: Set<String> = [
        "message", "messages", "chat", "chats", "search", "type", "find"
    ]

    /// Detects chained or cross-app multi-step intents (RU & EN) while staying `false`
    /// for simple single-step rewrites, single app opens, or single clicks.
    public static func looksLikeMultiStepCommand(_ command: String) -> Bool {
        let lower = command.lowercased()
        let cleaned = lower
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !cleaned.isEmpty else { return false }

        let padded = " \(cleaned) "
        if multiStepSequencePhrases.contains(where: { padded.contains($0) }) {
            return true
        }
        if crossAppMessagingPhrases.contains(where: { cleaned.contains($0) }) {
            return true
        }

        let tokens = cleaned.split(separator: " ").map(String.init)
        let hasOpenVerb = tokens.contains(where: { multiStepOpenTokens.contains($0) })
            || multiStepOpenPhrases.contains(where: { padded.contains(" \($0) ") })

        if hasOpenVerb {
            let hasFollowUpAction = tokens.contains { token in
                if multiStepEnglishActionTokens.contains(token) {
                    return true
                }
                return multiStepRussianActionPrefixes.contains { token.hasPrefix($0) }
            }
            if hasFollowUpAction {
                return true
            }
        }

        return false
    }

    public static func isSensitiveLabel(_ label: String) -> Bool {
        let lower = label.lowercased()
        return sensitiveKeywords.contains { lower.contains($0) }
    }

    /// Deterministic compact fingerprint of a UI snapshot so multi-step loops can detect UI changes vs stalls.
    public static func snapshotFingerprint(_ snapshot: UIInspectionSnapshot) -> String {
        let focusedLabel = snapshot.elements.first(where: { $0.isFocused })?.label ?? ""
        let topLabels = snapshot.elements
            .prefix(25)
            .map { "\($0.kind.rawValue):\($0.label)" }
            .joined(separator: "|")
        let payload = "\(snapshot.appBundleId)\u{1F}\(snapshot.windowTitle)\u{1F}\(focusedLabel)\u{1F}\(topLabels)"

        // FNV-1a 64-bit hash (deterministic across runs)
        var hash: UInt64 = 14695981039346656037
        for byte in payload.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return "\(snapshot.appBundleId)#\(String(hash, radix: 16))"
    }

    // MARK: - Capture Active Window & Menu Bar

    /// Inspects the frontmost application's visible window controls + menu bar items within a strict time budget (~120 ms).
    public static func captureFrontmostWindow(
        maxWindowElements: Int = 100,
        maxMenuItems: Int = 28,
        timeBudgetMs: Double = 120
    ) -> UIInspectionSnapshot {
        guard SmartContextReader.isAccessibilityTrusted(prompt: false),
              let app = NSWorkspace.shared.frontmostApplication else {
            return UIInspectionSnapshot()
        }
        let appName = app.localizedName ?? ""
        let bundleId = app.bundleIdentifier ?? ""
        if SmartContextReader.privacyBlacklist.contains(bundleId) || bundleId == Bundle.main.bundleIdentifier {
            return UIInspectionSnapshot(appName: appName, appBundleId: bundleId)
        }

        let deadline = CFAbsoluteTimeGetCurrent() + (timeBudgetMs / 1000.0)
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        enableAccessibilityForWebApps(appElement)

        let systemWide = AXUIElementCreateSystemWide()
        var focusedElement = copyAXElement(systemWide, attribute: kAXFocusedUIElementAttribute)
        if let focused = focusedElement {
            var pid: pid_t = 0
            if AXUIElementGetPid(focused, &pid) != .success || pid != app.processIdentifier {
                focusedElement = nil
            }
        }
        if focusedElement == nil {
            focusedElement = copyAXElement(appElement, attribute: kAXFocusedUIElementAttribute)
        }

        var collected: [InspectableUIElement] = []
        var liveMap: [Int: AXUIElement] = [:]
        var nextId = 1
        var seenKeys = Set<String>()
        var foundFocused = false

        var windowTitle = ""
        var visibleStaticLabels: [StaticTextAnchor] = []
        if let focusedWindow = copyAXElement(appElement, attribute: kAXFocusedWindowAttribute) {
            windowTitle = copyString(focusedWindow, attribute: kAXTitleAttribute) ?? ""
            let windowFrame = readFrame(of: focusedWindow)

            collectWindowElementsBFS(
                root: focusedWindow,
                windowFrame: windowFrame,
                focusedElement: focusedElement,
                maxElements: maxWindowElements,
                maxVisitedNodes: 2600,
                deadline: deadline,
                collected: &collected,
                liveMap: &liveMap,
                staticLabels: &visibleStaticLabels,
                nextId: &nextId,
                seenKeys: &seenKeys,
                foundFocused: &foundFocused
            )
        }

        if !visibleStaticLabels.isEmpty && !collected.isEmpty {
            collected = Self.enrichControlLabelsWithRowHeadings(
                elements: collected,
                staticLabels: visibleStaticLabels
            )
        }

        // Ensure the currently focused editable input is always present (never secure password fields)
        if let focused = focusedElement, !foundFocused {
            let role = copyString(focused, attribute: kAXRoleAttribute) ?? ""
            let subrole = copyString(focused, attribute: kAXSubroleAttribute) ?? ""
            let isSecure = subrole == (kAXSecureTextFieldSubrole as String) || role == "AXSecureTextField"
            if !isSecure && isEditableInputElement(focused, role: role) {
                let label = extractInputLabel(of: focused, role: role, isFocused: true) ?? "Focused input"
                let id = nextId
                nextId += 1
                collected.append(InspectableUIElement(
                    id: id,
                    kind: .textField,
                    label: label,
                    frame: readFrame(of: focused),
                    isSensitive: false,
                    isFocused: true
                ))
                liveMap[id] = focused
            }
        }

        collectMenuBarItems(
            appElement: appElement,
            maxItems: maxMenuItems,
            deadline: deadline + 0.04, // small extra allowance for menu bar scan
            collected: &collected,
            liveMap: &liveMap,
            nextId: &nextId,
            seenKeys: &seenKeys
        )

        return UIInspectionSnapshot(
            appName: appName,
            appBundleId: bundleId,
            windowTitle: windowTitle,
            elements: collected,
            liveElements: liveMap
        )
    }

    // MARK: - Deep Query-Guided AX Search & Biasing Helpers

    private struct RankedElementEntry {
        let element: InspectableUIElement
        let tier: PartialMatchTier
        let score: Double
        let index: Int
    }

    private struct LiveScoredCandidate {
        let element: InspectableUIElement
        let axElement: AXUIElement
        let tier: PartialMatchTier
        let score: Double
        let order: Int
    }

    public struct StaticTextAnchor: Equatable, Sendable {
        public let text: String
        public let frame: CGRect

        public init(text: String, frame: CGRect) {
            self.text = text
            self.frame = frame
        }
    }

    /// Enriches generic/value-only settings controls (e.g., `[popup] 11 of 16 on`, `[button] Customize`,
    /// `[checkbox] Off`) with the primary heading label sitting to their left on the same horizontal row
    /// (e.g., `"Thread details: 11 of 16 on"`, `"Sidebar thread rows: Customize"`).
    /// Pure in-memory geometry pass (< 0.1 ms, zero extra AX calls).
    public static func enrichControlLabelsWithRowHeadings(
        elements: [InspectableUIElement],
        staticLabels: [StaticTextAnchor]
    ) -> [InspectableUIElement] {
        guard !elements.isEmpty, !staticLabels.isEmpty else { return elements }

        let usableLabels = staticLabels.filter { anchor in
            let t = anchor.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.count >= 2 && t.count <= 70 && anchor.frame.width >= 8 && anchor.frame.height >= 6 && anchor.frame.height <= 52
        }
        guard !usableLabels.isEmpty else { return elements }

        return elements.map { el in
            guard el.kind == .popup || el.kind == .checkbox || el.kind == .button || el.kind == .textField,
                  let elFrame = el.frame,
                  elFrame.height >= 12, elFrame.height <= 68 else {
                return el
            }

            guard let heading = findRowHeading(for: elFrame, in: usableLabels) else {
                return el
            }

            let normHeading = PartialMatchResolver.normalize(heading)
            let normExisting = PartialMatchResolver.normalize(el.label)
            guard !normHeading.isEmpty else { return el }
            if normExisting.contains(normHeading) || normHeading == normExisting {
                return el
            }

            let combined = el.label.isEmpty ? heading : clampLabel("\(heading): \(el.label)")
            return InspectableUIElement(
                id: el.id,
                kind: el.kind,
                label: combined,
                menuPath: el.menuPath,
                frame: el.frame,
                isSensitive: el.isSensitive || isSensitiveLabel(heading),
                isFocused: el.isFocused
            )
        }
    }

    private static func findRowHeading(
        for controlFrame: CGRect,
        in labels: [StaticTextAnchor]
    ) -> String? {
        // 1. Collect labels strictly to the left of the control within the same horizontal row band.
        let candidates = labels.filter { lbl in
            let f = lbl.frame
            guard f.maxX <= controlFrame.minX + 16,
                  f.minX < controlFrame.minX - 18,
                  (controlFrame.minX - f.maxX) <= 920 else {
                return false
            }
            guard f.minY >= controlFrame.minY - 28,
                  f.maxY <= controlFrame.maxY + 24,
                  abs(f.midY - controlFrame.midY) <= 30 else {
                return false
            }
            return true
        }
        guard !candidates.isEmpty else { return nil }

        // 2. Prefer concise headings (<= 46 chars) over long multi-word descriptions if any concise label exists.
        let concise = candidates.filter { $0.text.count <= 46 }
        let pool = concise.isEmpty ? candidates : concise

        // 3. Pick the rightmost text column (closest to the control horizontally, ignoring far-left sidebar text).
        let rightmostMinX = pool.map(\.frame.minX).max() ?? 0
        let sameColumn = pool.filter { abs($0.frame.minX - rightmostMinX) <= 28 }

        // 4. Within that row column, pick the topmost label (smallest minY -> title above subtitle).
        guard let best = sameColumn.min(by: { lhs, rhs in
            if abs(lhs.frame.minY - rhs.frame.minY) > 3 {
                return lhs.frame.minY < rhs.frame.minY
            }
            return lhs.text.count < rhs.text.count
        }) else {
            return nil
        }
        return best.text
    }

    /// Performs a deeper query-guided BFS over the frontmost app's focused window and full menu bar
    /// (including 1-level submenus), scoring interactive candidates against `query` during traversal
    /// and keeping the top `maxMatches` live `AXUIElement`s in a valid `UIInspectionSnapshot`
    /// with 1-based IDs so `press(elementId:in:)` and `focus(elementId:in:)` work directly.
    public static func searchFrontmostWindow(
        query: String,
        preferTab: Bool = false,
        preferMenu: Bool = false,
        maxVisitedNodes: Int = 3600,
        timeBudgetMs: Double = 180,
        maxMatches: Int = 6
    ) -> UIInspectionSnapshot {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let variants = PartialMatchResolver.queryVariants(for: trimmedQuery, includeUISynonyms: true)
        guard !variants.isEmpty, maxMatches > 0, maxVisitedNodes > 0 else {
            return UIInspectionSnapshot()
        }

        guard SmartContextReader.isAccessibilityTrusted(prompt: false),
              let app = NSWorkspace.shared.frontmostApplication else {
            return UIInspectionSnapshot()
        }

        let appName = app.localizedName ?? ""
        let bundleId = app.bundleIdentifier ?? ""
        if SmartContextReader.privacyBlacklist.contains(bundleId) || bundleId == Bundle.main.bundleIdentifier {
            return UIInspectionSnapshot(appName: appName, appBundleId: bundleId)
        }

        let now = CFAbsoluteTimeGetCurrent()
        let totalBudgetSec = max(0.01, timeBudgetMs / 1000.0)
        let totalDeadline = now + totalBudgetSec

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        enableAccessibilityForWebApps(appElement)

        let systemWide = AXUIElementCreateSystemWide()
        var focusedElement = copyAXElement(systemWide, attribute: kAXFocusedUIElementAttribute)
        if let focused = focusedElement {
            var pid: pid_t = 0
            if AXUIElementGetPid(focused, &pid) != .success || pid != app.processIdentifier {
                focusedElement = nil
            }
        }
        if focusedElement == nil {
            focusedElement = copyAXElement(appElement, attribute: kAXFocusedUIElementAttribute)
        }

        var windowTitle = ""
        let focusedWindow = copyAXElement(appElement, attribute: kAXFocusedWindowAttribute)
        let windowFrame: CGRect?
        if let focusedWindow {
            windowTitle = copyString(focusedWindow, attribute: kAXTitleAttribute) ?? ""
            windowFrame = readFrame(of: focusedWindow)
        } else {
            windowFrame = nil
        }

        var bestByKey: [String: LiveScoredCandidate] = [:]
        var nextOrder = 0
        var foundFocused = false
        var deepRawControls: [(InspectableUIElement, AXUIElement)] = []
        var deepStaticLabels: [StaticTextAnchor] = []

        func recordCandidate(
            _ kind: UIElementKind,
            _ label: String,
            _ menuPath: [String],
            _ frame: CGRect?,
            _ isSensitive: Bool,
            _ isFocused: Bool,
            _ axElement: AXUIElement
        ) {
            guard let match = scoreCandidate(
                kind: kind,
                label: label,
                menuPath: menuPath,
                variants: variants,
                preferTab: preferTab,
                preferMenu: preferMenu
            ) else { return }

            let key = "\(kind.rawValue)|\(label.lowercased())"
            let order = nextOrder
            nextOrder += 1
            let candidate = LiveScoredCandidate(
                element: InspectableUIElement(
                    id: 0,
                    kind: kind,
                    label: label,
                    menuPath: menuPath,
                    frame: frame,
                    isSensitive: isSensitive,
                    isFocused: isFocused
                ),
                axElement: axElement,
                tier: match.tier,
                score: match.score,
                order: order
            )

            if let existing = bestByKey[key] {
                let isBetter = candidate.tier > existing.tier
                    || (candidate.tier == existing.tier && candidate.score > existing.score + 0.0001)
                    || (candidate.tier == existing.tier
                        && abs(candidate.score - existing.score) <= 0.0001
                        && candidate.element.isFocused
                        && !existing.element.isFocused)
                if isBetter {
                    bestByKey[key] = candidate
                }
            } else {
                bestByKey[key] = candidate
            }
        }

        if preferMenu {
            let menuDeadline = now + totalBudgetSec * 0.40
            searchMenuBarItems(
                appElement: appElement,
                deadline: menuDeadline,
                onCandidate: recordCandidate
            )
            if let focusedWindow {
                searchWindowElementsBFS(
                    root: focusedWindow,
                    windowFrame: windowFrame,
                    focusedElement: focusedElement,
                    maxVisitedNodes: maxVisitedNodes,
                    deadline: totalDeadline,
                    foundFocused: &foundFocused,
                    rawControls: &deepRawControls,
                    staticLabels: &deepStaticLabels,
                    onCandidate: recordCandidate
                )
            }
        } else {
            let windowDeadline = now + totalBudgetSec * 0.78
            if let focusedWindow {
                searchWindowElementsBFS(
                    root: focusedWindow,
                    windowFrame: windowFrame,
                    focusedElement: focusedElement,
                    maxVisitedNodes: maxVisitedNodes,
                    deadline: windowDeadline,
                    foundFocused: &foundFocused,
                    rawControls: &deepRawControls,
                    staticLabels: &deepStaticLabels,
                    onCandidate: recordCandidate
                )
            }
            searchMenuBarItems(
                appElement: appElement,
                deadline: totalDeadline,
                onCandidate: recordCandidate
            )
        }

        // Enrich deep-discovered controls with left-side row headings (e.g. "Thread details: 11 of 16 on")
        // so query-guided search matches controls by their setting title even when the button shows a value.
        if !deepRawControls.isEmpty && !deepStaticLabels.isEmpty {
            let enriched = Self.enrichControlLabelsWithRowHeadings(
                elements: deepRawControls.map(\.0),
                staticLabels: deepStaticLabels
            )
            for (idx, el) in enriched.enumerated() where el.label != deepRawControls[idx].0.label {
                recordCandidate(
                    el.kind,
                    el.label,
                    el.menuPath,
                    el.frame,
                    el.isSensitive,
                    el.isFocused,
                    deepRawControls[idx].1
                )
            }
        }

        // Also check the focused editable input if it wasn't visited during BFS (never secure fields)
        if let focused = focusedElement, !foundFocused {
            let role = copyString(focused, attribute: kAXRoleAttribute) ?? ""
            let subrole = copyString(focused, attribute: kAXSubroleAttribute) ?? ""
            let isSecure = subrole == (kAXSecureTextFieldSubrole as String) || role == "AXSecureTextField"
            if !isSecure && isEditableInputElement(focused, role: role),
               let label = extractInputLabel(of: focused, role: role, isFocused: true),
               !label.isEmpty {
                recordCandidate(.textField, label, [], readFrame(of: focused), false, true, focused)
            }
        }

        guard !bestByKey.isEmpty else {
            return UIInspectionSnapshot(
                appName: appName,
                appBundleId: bundleId,
                windowTitle: windowTitle
            )
        }

        var sorted = Array(bestByKey.values)
        sorted.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
            if abs(lhs.score - rhs.score) > 0.0001 { return lhs.score > rhs.score }
            if lhs.element.label.count != rhs.element.label.count {
                return lhs.element.label.count < rhs.element.label.count
            }
            return lhs.order < rhs.order
        }

        var finalElements: [InspectableUIElement] = []
        var liveMap: [Int: AXUIElement] = [:]
        finalElements.reserveCapacity(min(maxMatches, sorted.count))

        for (idx, candidate) in sorted.prefix(maxMatches).enumerated() {
            let id = idx + 1
            let el = InspectableUIElement(
                id: id,
                kind: candidate.element.kind,
                label: candidate.element.label,
                menuPath: candidate.element.menuPath,
                frame: candidate.element.frame,
                isSensitive: candidate.element.isSensitive,
                isFocused: candidate.element.isFocused
            )
            finalElements.append(el)
            liveMap[id] = candidate.axElement
        }

        return UIInspectionSnapshot(
            appName: appName,
            appBundleId: bundleId,
            windowTitle: windowTitle,
            elements: finalElements,
            liveElements: liveMap
        )
    }

    /// Pure testable ranking helper that scores and ranks candidate UI elements against `query`
    /// using `PartialMatchResolver.queryVariants` and `PartialMatchResolver.scoreMatch`.
    public static func rankElementsForQuery(
        _ elements: [InspectableUIElement],
        query: String,
        preferTab: Bool = false,
        preferMenu: Bool = false,
        maxMatches: Int = 6
    ) -> [InspectableUIElement] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !elements.isEmpty, maxMatches > 0 else { return [] }

        let variants = PartialMatchResolver.queryVariants(for: trimmed, includeUISynonyms: true)
        guard !variants.isEmpty else { return [] }

        var scored: [RankedElementEntry] = []
        scored.reserveCapacity(min(elements.count, maxMatches * 4))

        for (index, el) in elements.enumerated() {
            guard let match = scoreCandidate(
                kind: el.kind,
                label: el.label,
                menuPath: el.menuPath,
                variants: variants,
                preferTab: preferTab,
                preferMenu: preferMenu
            ) else { continue }
            scored.append(RankedElementEntry(
                element: el,
                tier: match.tier,
                score: match.score,
                index: index
            ))
        }

        guard !scored.isEmpty else { return [] }

        scored.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
            if abs(lhs.score - rhs.score) > 0.0001 { return lhs.score > rhs.score }
            if lhs.element.label.count != rhs.element.label.count {
                return lhs.element.label.count < rhs.element.label.count
            }
            if lhs.element.id != rhs.element.id {
                return lhs.element.id < rhs.element.id
            }
            return lhs.index < rhs.index
        }

        return Array(scored.prefix(maxMatches).map(\.element))
    }

    /// Pure helper that extracts concise, clean labels (tabs, buttons, links, menu leaf names;
    /// 2...28 chars; deduplicated case-insensitively; no pure numbers/punctuation) suitable for
    /// `tinyasr` context biasing.
    public static func extractTopBiasingLabels(
        from snapshot: UIInspectionSnapshot,
        limit: Int = 25
    ) -> [String] {
        guard limit > 0, !snapshot.elements.isEmpty else { return [] }

        let priorityKinds: [UIElementKind] = [.tab, .button, .link, .menuItem]
        var results: [String] = []
        results.reserveCapacity(min(limit, snapshot.elements.count))
        var seen = Set<String>()

        for targetKind in priorityKinds {
            if results.count >= limit { break }
            for el in snapshot.elements where el.kind == targetKind {
                if results.count >= limit { break }
                let rawLabel = (targetKind == .menuItem) ? menuLeafLabel(for: el) : el.label
                guard let cleaned = cleanBiasingLabel(rawLabel) else { continue }
                let dedupKey = cleaned.lowercased()
                if seen.insert(dedupKey).inserted {
                    results.append(cleaned)
                }
            }
        }

        return results
    }

    private static func menuLeafLabel(for element: InspectableUIElement) -> String {
        if let last = element.menuPath.last?.trimmingCharacters(in: .whitespacesAndNewlines), !last.isEmpty {
            return last
        }
        if element.kind == .menuItem, element.label.contains("→") {
            if let last = element.label.split(separator: "→").last {
                let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return element.label
    }

    private static func cleanBiasingLabel(_ raw: String) -> String? {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }

        let trimSet = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(.symbols)
        let cleaned = collapsed.trimmingCharacters(in: trimSet)
        guard cleaned.count >= 2 && cleaned.count <= 28 else { return nil }

        guard cleaned.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else {
            return nil
        }

        return cleaned
    }

    private static func scoreCandidate(
        kind: UIElementKind,
        label: String,
        menuPath: [String],
        variants: [String],
        preferTab: Bool,
        preferMenu: Bool
    ) -> (tier: PartialMatchTier, score: Double)? {
        let leafLabel: String
        if let last = menuPath.last?.trimmingCharacters(in: .whitespacesAndNewlines), !last.isEmpty {
            leafLabel = last
        } else if kind == .menuItem, label.contains("→"),
                  let last = label.split(separator: "→").last {
            let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines)
            leafLabel = trimmed.isEmpty ? label : trimmed
        } else {
            leafLabel = label
        }

        let leafMatch = PartialMatchResolver.scoreMatch(queryVariants: variants, target: leafLabel)
        let fullMatch = (leafLabel == label)
            ? nil
            : PartialMatchResolver.scoreMatch(queryVariants: variants, target: label)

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

        guard var match = best else { return nil }
        if preferTab && kind == .tab {
            match.score += 0.04
        } else if preferMenu && kind == .menuItem {
            match.score += 0.04
        }
        return match
    }

    /// Formats a snapshot compactly for LLM prompt injection.
    public static func formatForPrompt(_ snapshot: UIInspectionSnapshot, maxItems: Int = 75) -> String {
        guard !snapshot.elements.isEmpty else { return "" }
        var header = "=== ACTIVE WINDOW UI ELEMENTS (\(snapshot.appName)"
        if !snapshot.windowTitle.isEmpty {
            header += " — \(snapshot.windowTitle.prefix(60))"
        }
        header += ") ==="
        var lines = [header]
        for el in snapshot.elements.prefix(maxItems) {
            let cleanLabel = el.label.replacingOccurrences(of: "\n", with: " ")
            let tag = el.isFocused ? "\(el.kind.promptTag), focused" : el.kind.promptTag
            lines.append("#\(el.id) [\(tag)] \(cleanLabel)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Perform Press / Focus / Click Actions

    /// Focuses a captured UI element via `kAXFocusedAttribute = true`, falling back to a safe click at its center frame.
    public static func focus(elementId: Int, in snapshot: UIInspectionSnapshot) -> Bool {
        guard let meta = snapshot.element(withId: elementId),
              let axElement = snapshot.liveAXElement(for: elementId) else {
            return false
        }

        let setErr = AXUIElementSetAttributeValue(axElement, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if setErr == .success {
            var focusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axElement, kAXFocusedAttribute as CFString, &focusedRef) == .success,
               let isNowFocused = focusedRef as? Bool,
               isNowFocused {
                return true
            }
            let systemWide = AXUIElementCreateSystemWide()
            if let sysFocused = copyAXElement(systemWide, attribute: kAXFocusedUIElementAttribute),
               CFEqual(axElement, sysFocused) {
                return true
            }
        }

        let liveFrame = readFrame(of: axElement) ?? meta.frame
        if let frame = liveFrame, frame.width >= 2, frame.height >= 2 {
            let clickPoint = CGPoint(x: frame.midX, y: frame.midY)
            if performSafeClick(at: clickPoint) {
                return true
            }
        }

        return setErr == .success
    }

    // MARK: - Stateful Mouse Hold / Release Support

    public struct HeldUIElementState: Equatable, Sendable {
        public let label: String
        public let point: CGPoint
        public let originalCursorPos: CGPoint?
        public let startedAt: Date
    }

    private final class ActiveHoldBox: @unchecked Sendable {
        let lock = NSLock()
        var state: HeldUIElementState?
    }

    private static let activeHoldBox = ActiveHoldBox()

    /// Label of the currently held UI element, if a mouse hold is active.
    public static var activeHeldLabel: String? {
        activeHoldBox.lock.lock()
        defer { activeHoldBox.lock.unlock() }
        return activeHoldBox.state?.label
    }

    /// Presses and holds the left mouse button on the center of `elementId` until `releaseActiveHold()` is called.
    /// Uses `CGEvent(.leftMouseDown)` because `kAXPressAction` is atomic and cannot remain held.
    public static func beginHold(
        elementId: Int,
        in snapshot: UIInspectionSnapshot
    ) throws -> InspectableUIElement {
        guard let meta = snapshot.element(withId: elementId),
              let axElement = snapshot.liveAXElement(for: elementId) else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "UI element #\(elementId) is no longer available",
                ru: "Элемент интерфейса #\(elementId) больше недоступен"
            ))
        }

        guard SmartContextReader.isAccessibilityTrusted(prompt: false) else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Accessibility permission required to hold UI elements",
                ru: "Требуется разрешение Универсального доступа для удержания элемента"
            ))
        }

        let liveFrame = readFrame(of: axElement) ?? meta.frame
        guard let frame = liveFrame, frame.width >= 2, frame.height >= 2 else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Could not determine screen position of \"\(meta.label)\"",
                ru: "Не удалось определить координаты элемента «\(meta.label)»"
            ))
        }

        // Release any previous hold cleanly before starting a new one.
        _ = releaseActiveHold()

        // Ensure the target application is frontmost so the first leftMouseDown isn't swallowed
        // merely to activate an inactive window (AppKit views with acceptsFirstMouse == false).
        var targetPid: pid_t = 0
        if AXUIElementGetPid(axElement, &targetPid) == .success,
           targetPid != 0,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != targetPid,
           let runningApp = NSRunningApplication(processIdentifier: targetPid) {
            runningApp.activate(options: [])
            usleep(35_000)
        }

        let point = CGPoint(x: frame.midX, y: frame.midY)
        let originalPos = CGEvent(source: nil)?.location
        let source = CGEventSource(stateID: .hidSystemState)

        guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left) else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Failed to synthesize mouse hold on \"\(meta.label)\"",
                ru: "Не удалось зажать элемент «\(meta.label)»"
            ))
        }

        move.setIntegerValueField(.eventSourceUserData, value: InputPrimitivesEngine.syntheticEventUserDataMarker)
        down.setIntegerValueField(.eventSourceUserData, value: InputPrimitivesEngine.syntheticEventUserDataMarker)
        down.setIntegerValueField(.mouseEventClickState, value: 1)

        // Physically warp the WindowServer cursor first: posting only CGEvent(.mouseMoved)
        // does not relocate the real cursor on modern macOS, causing leftMouseDown to miss the control.
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
        move.post(tap: .cghidEventTap)
        usleep(25_000)
        down.post(tap: .cghidEventTap)

        let holdState = HeldUIElementState(
            label: meta.label,
            point: point,
            originalCursorPos: originalPos,
            startedAt: Date()
        )
        activeHoldBox.lock.lock()
        activeHoldBox.state = holdState
        activeHoldBox.lock.unlock()

        return meta
    }

    /// Releases the currently held left mouse button (if any) and restores the cursor if it wasn't moved manually.
    /// Safe and idempotent to call from anywhere (voice release, Esc, timeout, Live Mode exit, app termination).
    @discardableResult
    public static func releaseActiveHold() -> String? {
        activeHoldBox.lock.lock()
        guard let state = activeHoldBox.state else {
            activeHoldBox.lock.unlock()
            return nil
        }
        activeHoldBox.state = nil
        activeHoldBox.lock.unlock()

        let source = CGEventSource(stateID: .hidSystemState)
        if let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: state.point, mouseButton: .left) {
            up.setIntegerValueField(.eventSourceUserData, value: InputPrimitivesEngine.syntheticEventUserDataMarker)
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            up.post(tap: .cghidEventTap)
        }

        // Only move cursor back if the user did not manually move it away from the held button.
        if let originalPos = state.originalCursorPos {
            let currentPos = CGEvent(source: nil)?.location
            let nearHeldPoint: Bool = {
                guard let currentPos else { return true }
                let dx = currentPos.x - state.point.x
                let dy = currentPos.y - state.point.y
                return (dx * dx + dy * dy) <= (24.0 * 24.0)
            }()
            if nearHeldPoint {
                usleep(20_000)
                CGWarpMouseCursorPosition(originalPos)
                CGAssociateMouseAndMouseCursorPosition(1)
                if let moveBack = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: originalPos, mouseButton: .left) {
                    moveBack.setIntegerValueField(.eventSourceUserData, value: InputPrimitivesEngine.syntheticEventUserDataMarker)
                    moveBack.post(tap: .cghidEventTap)
                }
            }
        }

        return state.label
    }

    /// Holds a UI element for a fixed duration (for one-shot Voice Command or explicit `"на N секунд"` commands),
    /// always releasing cleanly on completion or task cancellation.
    public static func holdTemporarily(
        elementId: Int,
        in snapshot: UIInspectionSnapshot,
        durationMs: Int
    ) async throws -> InspectableUIElement {
        let clampedMs = max(250, min(10_000, durationMs))
        let held = try await MainActor.run {
            try beginHold(elementId: elementId, in: snapshot)
        }
        defer {
            _ = releaseActiveHold()
        }
        try await Task.sleep(nanoseconds: UInt64(clampedMs) * 1_000_000)
        return held
    }

    /// Presses a captured UI element via `kAXPressAction` (with `kAXConfirmAction` and cursor-restoring
    /// `CGEvent` click fallback for custom web buttons in Chrome/Electron).
    public static func press(
        elementId: Int,
        in snapshot: UIInspectionSnapshot
    ) throws -> InspectableUIElement {
        guard let meta = snapshot.element(withId: elementId),
              let axElement = snapshot.liveAXElement(for: elementId) else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "UI element #\(elementId) is no longer available",
                ru: "Элемент интерфейса #\(elementId) больше недоступен"
            ))
        }

        // 1. Native Accessibility press (works instantaneously for menus, native buttons, most Chrome links/buttons)
        let pressErr = AXUIElementPerformAction(axElement, kAXPressAction as CFString)
        if pressErr == .success {
            return meta
        }

        // 2. Fallback: AXConfirm (used by some combo/tab controls)
        let confirmErr = AXUIElementPerformAction(axElement, kAXConfirmAction as CFString)
        if confirmErr == .success {
            return meta
        }

        // 3. Fallback: direct CGEvent click at exact center of the element's screen frame (for custom Chrome DOM elements)
        let liveFrame = readFrame(of: axElement) ?? meta.frame
        if let frame = liveFrame, frame.width >= 2, frame.height >= 2 {
            let clickPoint = CGPoint(x: frame.midX, y: frame.midY)
            if performSafeClick(at: clickPoint) {
                return meta
            }
        }

        throw VoiceActionError.executionFailed(L10n.tr(
            "Could not press \"\(meta.label)\" (AX error \(pressErr.rawValue))",
            ru: "Не удалось нажать «\(meta.label)» (ошибка AX \(pressErr.rawValue))"
        ))
    }

    /// Finds a menu item by ID or fuzzy path match in the snapshot and triggers it via `AXPress`.
    public static func triggerMenuItem(
        id: Int?,
        path: String?,
        in snapshot: UIInspectionSnapshot
    ) throws -> InspectableUIElement {
        if let id, let el = snapshot.element(withId: id), el.kind == .menuItem {
            return try press(elementId: id, in: snapshot)
        }
        if let path = path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            let normQuery = normalizeForMatch(path)
            let menuItems = snapshot.elements.filter { $0.kind == .menuItem }
            if let exact = menuItems.first(where: { normalizeForMatch($0.label) == normQuery }) {
                return try press(elementId: exact.id, in: snapshot)
            }
            if let partial = menuItems.first(where: {
                let normLabel = normalizeForMatch($0.label)
                let normLeaf = normalizeForMatch($0.menuPath.last ?? $0.label)
                return normLeaf == normQuery || normLabel.contains(normQuery) || normQuery.contains(normLeaf)
            }) {
                return try press(elementId: partial.id, in: snapshot)
            }
        }
        throw VoiceActionError.executionFailed(L10n.tr(
            "Menu item not found in \(snapshot.appName)",
            ru: "Пункт меню не найден в \(snapshot.appName)"
        ))
    }

    // MARK: - BFS Window Tree Traversal

    private static func enableAccessibilityForWebApps(_ appElement: AXUIElement) {
        _ = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    private static func collectWindowElementsBFS(
        root: AXUIElement,
        windowFrame: CGRect?,
        focusedElement: AXUIElement?,
        maxElements: Int,
        maxVisitedNodes: Int,
        deadline: CFAbsoluteTime,
        collected: inout [InspectableUIElement],
        liveMap: inout [Int: AXUIElement],
        staticLabels: inout [StaticTextAnchor],
        nextId: inout Int,
        seenKeys: inout Set<String>,
        foundFocused: inout Bool
    ) {
        var queue: [(element: AXUIElement, depth: Int, inTabGroup: Bool)] = [(root, 0, false)]
        var head = 0
        var visited = 0
        var rowCount = 0
        let maxRows = 20
        let maxDepth = 24

        while head < queue.count && visited < maxVisitedNodes && collected.count < maxElements {
            if visited % 24 == 0 && CFAbsoluteTimeGetCurrent() > deadline {
                break
            }
            let current = queue[head]
            head += 1
            visited += 1

            let role = copyString(current.element, attribute: kAXRoleAttribute) ?? ""
            let subrole = copyString(current.element, attribute: kAXSubroleAttribute) ?? ""

            // Never inspect or collect secure password fields
            if subrole == (kAXSecureTextFieldSubrole as String) || role == "AXSecureTextField" {
                continue
            }

            // Skip menus/scrollbars/splitters to stay focused on interactive controls
            if role == (kAXMenuBarRole as String) || role == (kAXScrollBarRole as String) || role == (kAXSplitterRole as String) {
                continue
            }

            let isTabGroup = current.inTabGroup || role == (kAXTabGroupRole as String)
            let frame = readFrame(of: current.element)

            // Prune containers completely outside the visible window bounds (massive speedup on tall Chrome pages!)
            if current.depth >= 2, let winFrame = windowFrame, let elFrame = frame,
               elFrame.width > 0, elFrame.height > 0,
               !winFrame.insetBy(dx: -8, dy: -8).intersects(elFrame) {
                continue
            }

            let isFocused = isSameAXElement(current.element, focusedElement)

            if let kind = mapInteractiveKind(element: current.element, role: role, subrole: subrole, inTabGroup: isTabGroup) {
                if kind == .row {
                    // Cap visible rows so chat/mail/file lists appear clearly without crowding out buttons
                    if rowCount >= maxRows {
                        if role == (kAXRowRole as String) || role == "AXOutlineRow" {
                            continue
                        }
                    } else if frame == nil || (frame?.height ?? 0) <= 220 {
                        let isVisibleSize = (frame == nil) || ((frame?.width ?? 0) >= 2 && (frame?.height ?? 0) >= 2)
                        if isVisibleSize, let label = collectRowStaticText(of: current.element), !label.isEmpty {
                            let dedupKey = isFocused ? "row|\(label.lowercased())|focused" : "row|\(label.lowercased())"
                            if seenKeys.insert(dedupKey).inserted {
                                let id = nextId
                                nextId += 1
                                if isFocused { foundFocused = true }
                                collected.append(InspectableUIElement(
                                    id: id,
                                    kind: .row,
                                    label: label,
                                    frame: frame,
                                    isSensitive: false,
                                    isFocused: isFocused
                                ))
                                liveMap[id] = current.element
                                rowCount += 1
                            }
                            continue
                        }
                    }
                } else {
                    let extractedLabel: String?
                    if kind == .textField {
                        extractedLabel = extractInputLabel(of: current.element, role: role, isFocused: isFocused)
                    } else {
                        extractedLabel = extractBestLabel(of: current.element, kind: kind)
                    }

                    if isEnabled(current.element),
                       let label = extractedLabel,
                       !label.isEmpty {
                        let isVisibleSize = (frame == nil) || ((frame?.width ?? 0) >= 2 && (frame?.height ?? 0) >= 2)
                        if isVisibleSize {
                            let dedupKey = isFocused
                                ? "\(kind.rawValue)|\(label.lowercased())|focused"
                                : "\(kind.rawValue)|\(label.lowercased())"
                            if seenKeys.insert(dedupKey).inserted {
                                let id = nextId
                                nextId += 1
                                if isFocused { foundFocused = true }
                                collected.append(InspectableUIElement(
                                    id: id,
                                    kind: kind,
                                    label: label,
                                    frame: frame,
                                    isSensitive: kind == .textField ? false : isSensitiveLabel(label),
                                    isFocused: isFocused
                                ))
                                liveMap[id] = current.element
                            }
                        }
                    }
                    // Don't descend into leaf controls (saves huge time on web buttons/inputs with nested spans)
                    if kind == .button || kind == .link || kind == .checkbox || kind == .tab || kind == .textField || kind == .popup {
                        continue
                    }
                }
            } else if role == (kAXStaticTextRole as String) || role == "AXHeading",
                      let elFrame = frame,
                      elFrame.width >= 8, elFrame.height >= 6, elFrame.height <= 52 {
                if staticLabels.count < 160,
                   let text = extractDirectCompactLabel(of: current.element),
                   text.count >= 2 && text.count <= 70 {
                    staticLabels.append(StaticTextAnchor(text: text, frame: elFrame))
                }
                if elFrame.width <= 520,
                   isEnabled(current.element),
                   let label = extractDirectCompactLabel(of: current.element),
                   supportsPressAction(current.element) {
                    let dedupKey = isFocused
                        ? "button|\(label.lowercased())|focused"
                        : "button|\(label.lowercased())"
                    if seenKeys.insert(dedupKey).inserted {
                        let id = nextId
                        nextId += 1
                        if isFocused { foundFocused = true }
                        collected.append(InspectableUIElement(
                            id: id,
                            kind: .button,
                            label: label,
                            frame: elFrame,
                            isSensitive: isSensitiveLabel(label),
                            isFocused: isFocused
                        ))
                        liveMap[id] = current.element
                    }
                }
            } else if (role == "AXGroup" || role == "AXImage"),
                      let elFrame = frame,
                      elFrame.width >= 8, elFrame.width <= 560,
                      elFrame.height >= 8, elFrame.height <= 120,
                      isEnabled(current.element),
                      supportsPressAction(current.element),
                      let label = extractClickableContainerLabel(of: current.element, role: role) {
                // Electron / CEF apps (e.g. T3 Code settings search results, Spotify, Discord, Slack)
                // expose clickable rows/cards as AXGroup with text inside child AXStaticText nodes.
                let dedupKey = isFocused
                    ? "button|\(label.lowercased())|focused"
                    : "button|\(label.lowercased())"
                if seenKeys.insert(dedupKey).inserted {
                    let id = nextId
                    nextId += 1
                    if isFocused { foundFocused = true }
                    collected.append(InspectableUIElement(
                        id: id,
                        kind: .button,
                        label: label,
                        frame: elFrame,
                        isSensitive: isSensitiveLabel(label),
                        isFocused: isFocused
                    ))
                    liveMap[id] = current.element
                }
            }

            guard current.depth < maxDepth else { continue }
            if let children = copyChildren(of: current.element) {
                let cap = role == "AXWebArea" ? 160 : 80
                let isModalDialog = role == "AXSheet"
                    || subrole == "AXApplicationDialog"
                    || subrole == "AXDialog"
                if isModalDialog {
                    // Prioritize modal/dialog children ahead of background page elements so React portals
                    // (e.g., Settings dialogs appended to document.body) are captured before the time budget expires.
                    let prioritized = children.prefix(cap).map { ($0, current.depth + 1, isTabGroup) }
                    queue.insert(contentsOf: prioritized, at: head)
                } else {
                    for child in children.prefix(cap) {
                        queue.append((child, current.depth + 1, isTabGroup))
                    }
                }
            }
        }
    }

    private static func mapInteractiveKind(
        element: AXUIElement,
        role: String,
        subrole: String,
        inTabGroup: Bool
    ) -> UIElementKind? {
        if subrole == (kAXSecureTextFieldSubrole as String) || role == "AXSecureTextField" {
            return nil
        }
        switch role {
        case kAXButtonRole:
            if subrole == "AXTabButton" { return .tab }
            if subrole == "AXPopUpButton" { return .popup }
            return .button
        case "AXLink":
            return .link
        case kAXRadioButtonRole:
            return inTabGroup || subrole == "AXTabButton" ? .tab : .checkbox
        case "AXTab", "AXTabButton":
            return .tab
        case kAXCheckBoxRole:
            return .checkbox
        case kAXPopUpButtonRole, kAXMenuButtonRole:
            return .popup
        case kAXComboBoxRole:
            // React/Radix/Base UI <Select> triggers use role="combobox" (non-editable dropdowns!)
            // Classify non-editable AXComboBox as .popup so child span text ("11 of 16 on") is extracted cleanly.
            var editableRef: CFTypeRef?
            let isWebEditable = (AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &editableRef) == .success)
                && ((editableRef as? Bool) == true)
            var valueSettable = DarwinBoolean(false)
            let canSetValue = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &valueSettable) == .success
                && valueSettable.boolValue
            return (isWebEditable || canSetValue) ? .textField : .popup
        case kAXTextFieldRole, "AXSearchField", kAXTextAreaRole:
            return .textField
        case kAXRowRole, "AXCell", "AXOutlineRow":
            return .row
        default:
            return nil
        }
    }

    /// Boilerplate macOS system/debug menu submenus & items that waste LLM prompt tokens
    /// and cause accidental partial matches (e.g. Services → Activity Monitor, Window → Move & Resize → Right).
    private static let noisyMenuItemTitles: Set<String> = [
        "services",
        "hide others",
        "show all",
        "start dictation",
        "start dictation…",
        "emoji & symbols",
        "move & resize",
        "speech",
        "substitutions",
        "transformations",
        "spelling and grammar",
        "autofill",
        "activity monitor",
        "allocations & leaks",
        "file activity",
        "system trace"
    ]

    private static func collectMenuBarItems(
        appElement: AXUIElement,
        maxItems: Int,
        deadline: CFAbsoluteTime,
        collected: inout [InspectableUIElement],
        liveMap: inout [Int: AXUIElement],
        nextId: inout Int,
        seenKeys: inout Set<String>
    ) {
        guard let menuBar = copyAXElement(appElement, attribute: kAXMenuBarAttribute),
              let topItems = copyChildren(of: menuBar), topItems.count > 1 else {
            return
        }

        var menuCount = 0
        let topMenus = Array(topItems.dropFirst().prefix(10))
        // Fair per-menu cap so File/Edit never starve Playback, View, Controls, Window, or Bookmarks
        let perMenuLimit = max(8, min(14, maxItems / max(1, min(topMenus.count, 6))))

        // Skip index 0 (Apple logo menu) and scan app menus
        for barItem in topMenus {
            if CFAbsoluteTimeGetCurrent() > deadline || menuCount >= maxItems { break }
            let topTitle = (copyString(barItem, attribute: kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !topTitle.isEmpty else { continue }
            guard let subMenus = copyChildren(of: barItem) else { continue }
            var addedForThisMenu = 0

            for menu in subMenus {
                guard let items = copyChildren(of: menu) else { continue }
                for item in items.prefix(28) {
                    if menuCount >= maxItems || addedForThisMenu >= perMenuLimit || CFAbsoluteTimeGetCurrent() > deadline { break }
                    guard isEnabled(item) else { continue }
                    let itemTitle = (copyString(item, attribute: kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !itemTitle.isEmpty, itemTitle != "—" else { continue }
                    let lowerItemTitle = itemTitle.lowercased()
                    if Self.noisyMenuItemTitles.contains(lowerItemTitle) || lowerItemTitle.hasPrefix("about ") || lowerItemTitle.hasPrefix("hide ") {
                        continue
                    }

                    // If this item opens a submenu, inspect 1 level deep (e.g. Playback → Repeat → Track)
                    if let subContainers = copyChildren(of: item), !subContainers.isEmpty {
                        var subAdded = 0
                        for subMenu in subContainers {
                            guard let subItems = copyChildren(of: subMenu) else { continue }
                            for subItem in subItems.prefix(8) {
                                if menuCount >= maxItems || addedForThisMenu >= perMenuLimit || subAdded >= 4 || CFAbsoluteTimeGetCurrent() > deadline { break }
                                guard isEnabled(subItem) else { continue }
                                if let deeper = copyChildren(of: subItem), !deeper.isEmpty { continue }
                                let subTitle = (copyString(subItem, attribute: kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !subTitle.isEmpty, subTitle != "—" else { continue }
                                let path = [topTitle, itemTitle, subTitle]
                                let fullLabel = "\(topTitle) → \(itemTitle) → \(subTitle)"
                                let dedupKey = "menu|\(fullLabel.lowercased())"
                                if seenKeys.insert(dedupKey).inserted {
                                    let id = nextId
                                    nextId += 1
                                    collected.append(InspectableUIElement(
                                        id: id,
                                        kind: .menuItem,
                                        label: fullLabel,
                                        menuPath: path,
                                        frame: nil,
                                        isSensitive: isSensitiveLabel(subTitle)
                                    ))
                                    liveMap[id] = subItem
                                    menuCount += 1
                                    addedForThisMenu += 1
                                    subAdded += 1
                                }
                            }
                        }
                        continue
                    }

                    let path = [topTitle, itemTitle]
                    let fullLabel = "\(topTitle) → \(itemTitle)"
                    let dedupKey = "menu|\(fullLabel.lowercased())"
                    if seenKeys.insert(dedupKey).inserted {
                        let id = nextId
                        nextId += 1
                        collected.append(InspectableUIElement(
                            id: id,
                            kind: .menuItem,
                            label: fullLabel,
                            menuPath: path,
                            frame: nil,
                            isSensitive: isSensitiveLabel(itemTitle)
                        ))
                        liveMap[id] = item
                        menuCount += 1
                        addedForThisMenu += 1
                    }
                }
            }
        }
    }

    private static func searchWindowElementsBFS(
        root: AXUIElement,
        windowFrame: CGRect?,
        focusedElement: AXUIElement?,
        maxVisitedNodes: Int,
        deadline: CFAbsoluteTime,
        foundFocused: inout Bool,
        rawControls: inout [(InspectableUIElement, AXUIElement)],
        staticLabels: inout [StaticTextAnchor],
        onCandidate: (UIElementKind, String, [String], CGRect?, Bool, Bool, AXUIElement) -> Void
    ) {
        var queue: [(element: AXUIElement, depth: Int, inTabGroup: Bool)] = [(root, 0, false)]
        var head = 0
        var visited = 0
        let maxDepth = 24

        while head < queue.count && visited < maxVisitedNodes {
            if visited % 24 == 0 && CFAbsoluteTimeGetCurrent() > deadline {
                break
            }
            let current = queue[head]
            head += 1
            visited += 1

            let role = copyString(current.element, attribute: kAXRoleAttribute) ?? ""
            let subrole = copyString(current.element, attribute: kAXSubroleAttribute) ?? ""

            // Never inspect or descend into secure password fields
            if subrole == (kAXSecureTextFieldSubrole as String) || role == "AXSecureTextField" {
                continue
            }

            // Skip menu bar (scanned separately), scrollbars, and splitters
            if role == (kAXMenuBarRole as String) || role == (kAXScrollBarRole as String) || role == (kAXSplitterRole as String) {
                continue
            }

            let isTabGroup = current.inTabGroup || role == (kAXTabGroupRole as String)
            let frame = readFrame(of: current.element)

            // Prune containers completely outside visible window bounds (keep tab groups and toolbars unpruned)
            if current.depth >= 2, !isTabGroup, role != "AXToolbar",
               let winFrame = windowFrame, let elFrame = frame,
               elFrame.width > 0, elFrame.height > 0,
               !winFrame.insetBy(dx: -40, dy: -40).intersects(elFrame) {
                continue
            }

            let isFocused = isSameAXElement(current.element, focusedElement)

            if let kind = mapInteractiveKind(element: current.element, role: role, subrole: subrole, inTabGroup: isTabGroup) {
                if kind == .row {
                    if frame == nil || (frame?.height ?? 0) <= 260 {
                        let isVisibleSize = (frame == nil) || ((frame?.width ?? 0) >= 2 && (frame?.height ?? 0) >= 2)
                        if isVisibleSize, let label = collectRowStaticText(of: current.element), !label.isEmpty {
                            if isFocused { foundFocused = true }
                            onCandidate(.row, label, [], frame, false, isFocused, current.element)
                        }
                    }
                    // Continue descending into rows so nested buttons/links inside rows can also be matched
                } else {
                    let extractedLabel: String?
                    if kind == .textField {
                        extractedLabel = extractInputLabel(of: current.element, role: role, isFocused: isFocused)
                    } else {
                        extractedLabel = extractBestLabel(of: current.element, kind: kind)
                    }

                    if isEnabled(current.element),
                       let label = extractedLabel,
                       !label.isEmpty {
                        let isVisibleSize = (frame == nil) || ((frame?.width ?? 0) >= 2 && (frame?.height ?? 0) >= 2)
                        if isVisibleSize {
                            if isFocused { foundFocused = true }
                            let sensitive = kind == .textField ? false : isSensitiveLabel(label)
                            onCandidate(kind, label, [], frame, sensitive, isFocused, current.element)
                            if rawControls.count < 180 {
                                rawControls.append((
                                    InspectableUIElement(
                                        id: 0,
                                        kind: kind,
                                        label: label,
                                        frame: frame,
                                        isSensitive: sensitive,
                                        isFocused: isFocused
                                    ),
                                    current.element
                                ))
                            }
                        }
                    }

                    // Don't descend into leaf controls
                    if kind == .button || kind == .link || kind == .checkbox || kind == .tab || kind == .textField || kind == .popup {
                        continue
                    }
                }
            } else if role == (kAXStaticTextRole as String) || role == "AXHeading" {
                if let elFrame = frame,
                   elFrame.width >= 8, elFrame.height >= 6, elFrame.height <= 52,
                   staticLabels.count < 220,
                   let text = extractDirectCompactLabel(of: current.element),
                   text.count >= 2 && text.count <= 70 {
                    staticLabels.append(StaticTextAnchor(text: text, frame: elFrame))
                }
                let isCompactVisible: Bool
                if let elFrame = frame {
                    isCompactVisible = elFrame.width >= 8 && elFrame.width <= 560
                        && elFrame.height >= 8 && elFrame.height <= 120
                } else {
                    isCompactVisible = false
                }
                if isCompactVisible,
                   isEnabled(current.element),
                   supportsPressAction(current.element),
                   let label = extractClickableContainerLabel(of: current.element, role: role) {
                    if isFocused { foundFocused = true }
                    onCandidate(.button, label, [], frame, isSensitiveLabel(label), isFocused, current.element)
                }
            } else if role == "AXGroup" || role == "AXImage" {
                let isCompactVisible: Bool
                if let elFrame = frame {
                    isCompactVisible = elFrame.width >= 8 && elFrame.width <= 560
                        && elFrame.height >= 8 && elFrame.height <= 120
                } else {
                    isCompactVisible = false
                }
                if isCompactVisible,
                   isEnabled(current.element),
                   supportsPressAction(current.element),
                   let label = extractClickableContainerLabel(of: current.element, role: role) {
                    if isFocused { foundFocused = true }
                    onCandidate(.button, label, [], frame, isSensitiveLabel(label), isFocused, current.element)
                }
            }

            guard current.depth < maxDepth else { continue }
            if let children = copyChildren(of: current.element) {
                let cap: Int
                if role == "AXWebArea" || role == "AXTable" || role == "AXOutline" || role == "AXList" || role == "AXScrollArea" {
                    cap = 240
                } else {
                    cap = 120
                }
                for child in children.prefix(cap) {
                    queue.append((child, current.depth + 1, isTabGroup))
                }
            }
        }
    }

    private static func searchMenuBarItems(
        appElement: AXUIElement,
        deadline: CFAbsoluteTime,
        onCandidate: (UIElementKind, String, [String], CGRect?, Bool, Bool, AXUIElement) -> Void
    ) {
        guard let menuBar = copyAXElement(appElement, attribute: kAXMenuBarAttribute),
              let topItems = copyChildren(of: menuBar), topItems.count > 1 else {
            return
        }

        // Skip index 0 (Apple menu) and scan full app menu bar including 1-level submenus
        for barItem in topItems.dropFirst().prefix(20) {
            if CFAbsoluteTimeGetCurrent() > deadline { break }
            let topTitle = (copyString(barItem, attribute: kAXTitleAttribute) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !topTitle.isEmpty else { continue }
            guard let subMenus = copyChildren(of: barItem) else { continue }

            for menu in subMenus {
                guard let items = copyChildren(of: menu) else { continue }
                for item in items.prefix(120) {
                    if CFAbsoluteTimeGetCurrent() > deadline { break }
                    guard isEnabled(item) else { continue }
                    let itemTitle = (copyString(item, attribute: kAXTitleAttribute) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !itemTitle.isEmpty, itemTitle != "—" else { continue }

                    // Inspect 1-level submenus (e.g. Playback → Repeat → Track)
                    if let subContainers = copyChildren(of: item), !subContainers.isEmpty {
                        for subMenu in subContainers {
                            guard let subItems = copyChildren(of: subMenu) else { continue }
                            for subItem in subItems.prefix(60) {
                                if CFAbsoluteTimeGetCurrent() > deadline { break }
                                guard isEnabled(subItem) else { continue }
                                if let deeper = copyChildren(of: subItem), !deeper.isEmpty { continue }
                                let subTitle = (copyString(subItem, attribute: kAXTitleAttribute) ?? "")
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !subTitle.isEmpty, subTitle != "—" else { continue }
                                let path = [topTitle, itemTitle, subTitle]
                                let fullLabel = "\(topTitle) → \(itemTitle) → \(subTitle)"
                                onCandidate(.menuItem, fullLabel, path, nil, isSensitiveLabel(subTitle), false, subItem)
                            }
                        }
                        continue
                    }

                    let path = [topTitle, itemTitle]
                    let fullLabel = "\(topTitle) → \(itemTitle)"
                    onCandidate(.menuItem, fullLabel, path, nil, isSensitiveLabel(itemTitle), false, item)
                }
            }
        }
    }

    private static func extractClickableContainerLabel(of element: AXUIElement, role: String) -> String? {
        if let direct = extractDirectCompactLabel(of: element) {
            return direct
        }
        if role == (kAXStaticTextRole as String),
           let val = copyString(element, attribute: kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !val.isEmpty, val.count <= 80 {
            return clampLabel(val)
        }
        if role == "AXGroup",
           let childText = firstChildStaticText(of: element, depth: 0),
           !childText.isEmpty, childText.count <= 80 {
            return clampLabel(childText)
        }
        return nil
    }

    private static func extractDirectCompactLabel(of element: AXUIElement) -> String? {
        for attr in [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute] {
            if let s = copyString(element, attribute: attr)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !s.isEmpty, s.count <= 80 {
                return clampLabel(s)
            }
        }
        return nil
    }

    private static func supportsPressAction(_ element: AXUIElement) -> Bool {
        var namesRef: CFArray?
        guard AXUIElementCopyActionNames(element, &namesRef) == .success,
              let names = namesRef as? [String] else {
            return false
        }
        return names.contains(kAXPressAction as String) || names.contains(kAXConfirmAction as String)
    }

    // MARK: - AX Attribute Helpers

    private static func isSameAXElement(_ lhs: AXUIElement, _ rhs: AXUIElement?) -> Bool {
        guard let rhs else { return false }
        return CFEqual(lhs, rhs)
    }

    private static func isEditableInputElement(_ element: AXUIElement, role: String) -> Bool {
        if role == (kAXTextFieldRole as String)
            || role == "AXSearchField"
            || role == (kAXTextAreaRole as String)
            || role == (kAXComboBoxRole as String) {
            return true
        }
        guard role != "AXWebArea" else { return false }
        var editableRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &editableRef) == .success,
           let editable = editableRef as? Bool,
           editable {
            return true
        }
        return false
    }

    private static func extractInputLabel(of element: AXUIElement, role: String, isFocused: Bool) -> String? {
        var baseName: String?
        for attr in ["AXPlaceholderValue", kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
            if let s = copyString(element, attribute: attr)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !s.isEmpty {
                baseName = s
                break
            }
        }
        if baseName == nil, let titleEl = copyAXElement(element, attribute: kAXTitleUIElementAttribute) {
            if let s = copyString(titleEl, attribute: kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !s.isEmpty {
                baseName = s
            } else if let s = copyString(titleEl, attribute: kAXTitleAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !s.isEmpty {
                baseName = s
            }
        }

        let rawValue = copyString(element, attribute: kAXValueAttribute)?
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let valuePreview: String?
        if let rawValue, !rawValue.isEmpty, rawValue != baseName {
            if rawValue.count > 24 {
                valuePreview = String(rawValue.prefix(24)) + "…"
            } else {
                valuePreview = rawValue
            }
        } else {
            valuePreview = nil
        }

        if let base = baseName, !base.isEmpty {
            if let preview = valuePreview {
                return clampLabel("\(base) (typing: \(preview))")
            }
            return clampLabel(base)
        }

        if let preview = valuePreview {
            let fallbackBase = role == "AXSearchField" ? "Search" : "Input"
            return clampLabel("\(fallbackBase) (typing: \(preview))")
        }

        if role == "AXSearchField" {
            return "Search"
        }
        if isFocused {
            return "Focused input"
        }
        return nil
    }

    private static func collectRowStaticText(of element: AXUIElement) -> String? {
        var parts: [String] = []
        var seen = Set<String>()
        collectStaticTextFragments(of: element, depth: 0, maxDepth: 4, limit: 3, into: &parts, seen: &seen)
        guard !parts.isEmpty else { return nil }
        return clampLabel(parts.joined(separator: " — "))
    }

    private static func collectStaticTextFragments(
        of element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        limit: Int,
        into parts: inout [String],
        seen: inout Set<String>
    ) {
        guard depth < maxDepth, parts.count < limit, let children = copyChildren(of: element) else { return }
        for child in children.prefix(12) {
            if parts.count >= limit { break }
            let role = copyString(child, attribute: kAXRoleAttribute) ?? ""
            if role == (kAXStaticTextRole as String) {
                let candidate = (copyString(child, attribute: kAXValueAttribute) ?? copyString(child, attribute: kAXTitleAttribute))?
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let text = candidate, !text.isEmpty, seen.insert(text.lowercased()).inserted {
                    parts.append(text)
                }
            } else {
                collectStaticTextFragments(of: child, depth: depth + 1, maxDepth: maxDepth, limit: limit, into: &parts, seen: &seen)
            }
        }
    }

    private static func extractBestLabel(of element: AXUIElement, kind: UIElementKind) -> String? {
        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
            if let s = copyString(element, attribute: attr)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !s.isEmpty {
                return clampLabel(s)
            }
        }
        if kind != .checkbox,
           let val = copyString(element, attribute: kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !val.isEmpty, val.count <= 90 {
            return clampLabel(val)
        }
        // Chrome / Electron web buttons often place visible text inside a child AXStaticText node
        if let childText = firstChildStaticText(of: element, depth: 0) {
            return clampLabel(childText)
        }
        return nil
    }

    private static func firstChildStaticText(of element: AXUIElement, depth: Int) -> String? {
        guard depth < 3, let children = copyChildren(of: element) else { return nil }
        for child in children.prefix(8) {
            let role = copyString(child, attribute: kAXRoleAttribute) ?? ""
            if role == (kAXStaticTextRole as String) {
                if let val = copyString(child, attribute: kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !val.isEmpty {
                    return val
                }
                if let title = copyString(child, attribute: kAXTitleAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !title.isEmpty {
                    return title
                }
            } else if let nested = firstChildStaticText(of: child, depth: depth + 1) {
                return nested
            }
        }
        return nil
    }

    private static func clampLabel(_ raw: String) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > 80 else { return singleLine }
        return String(singleLine.prefix(80)) + "…"
    }

    private static func copyAXElement(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let ref else { return nil }
        return (ref as! AXUIElement)
    }

    private static func copyChildren(of element: AXUIElement) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref) == .success,
              let children = ref as? [AXUIElement] else { return nil }
        return children
    }

    private static func copyString(_ element: AXUIElement, attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private static func isEnabled(_ element: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &ref) == .success,
           let enabled = ref as? Bool {
            return enabled
        }
        return true
    }

    private static func readFrame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    /// Posts a left-click at screen coordinates `point` and restores the user's cursor position immediately after.
    private static func performSafeClick(at point: CGPoint) -> Bool {
        let originalPos = CGEvent(source: nil)?.location
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else {
            return false
        }
        down.setIntegerValueField(.eventSourceUserData, value: InputPrimitivesEngine.syntheticEventUserDataMarker)
        up.setIntegerValueField(.eventSourceUserData, value: InputPrimitivesEngine.syntheticEventUserDataMarker)
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        up.setIntegerValueField(.mouseEventClickState, value: 1)

        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
        usleep(15_000)
        down.post(tap: .cghidEventTap)
        usleep(25_000)
        up.post(tap: .cghidEventTap)

        if let originalPos {
            usleep(15_000)
            CGWarpMouseCursorPosition(originalPos)
            CGAssociateMouseAndMouseCursorPosition(1)
            if let moveBack = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: originalPos, mouseButton: .left) {
                moveBack.setIntegerValueField(.eventSourceUserData, value: InputPrimitivesEngine.syntheticEventUserDataMarker)
                moveBack.post(tap: .cghidEventTap)
            }
        }
        return true
    }

    private static func normalizeForMatch(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "→", with: " ")
            .replacingOccurrences(of: ">", with: " ")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
