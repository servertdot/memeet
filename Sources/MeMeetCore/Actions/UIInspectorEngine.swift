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

    public var promptTag: String {
        switch self {
        case .button: return "button"
        case .link: return "link"
        case .tab: return "tab"
        case .checkbox: return "checkbox"
        case .popup: return "popup"
        case .menuItem: return "menu"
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

    public init(
        id: Int,
        kind: UIElementKind,
        label: String,
        menuPath: [String] = [],
        frame: CGRect? = nil,
        isSensitive: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.menuPath = menuPath
        self.frame = frame
        self.isSensitive = isSensitive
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
        "нажми", "нажать", "кликни", "кликнуть", "кнопк", "вкладк", "таб",
        "меню", "переключи", "перейди на", "перейди в", "закрой", "открой вкладк",
        "обнови страниц", "перезагрузи", "экспортир", "сохрани как", "печать",
        "распечат", "ссылк", "чекбокс", "галочк", "выбери", "поставь галочк",
        "назад", "вперёд", "вперед", "новая вкладка", "новое окно",
        // English
        "click", "press", "tap", "button", "link", "tab", "menu", "checkbox",
        "toggle", "switch to", "close tab", "new tab", "reload", "refresh",
        "export", "print", "go back", "go forward", "select", "submit", "open menu"
    ]

    /// Fast heuristic check for whether a voice command likely targets active window UI / menus.
    public static func looksLikeUICommand(_ command: String) -> Bool {
        let lower = command.lowercased()
        return uiCommandCues.contains { lower.contains($0) }
    }

    public static func isSensitiveLabel(_ label: String) -> Bool {
        let lower = label.lowercased()
        return sensitiveKeywords.contains { lower.contains($0) }
    }

    // MARK: - Capture Active Window & Menu Bar

    /// Inspects the frontmost application's visible window controls + menu bar items within a strict time budget (~45 ms).
    public static func captureFrontmostWindow(
        maxWindowElements: Int = 55,
        maxMenuItems: Int = 35,
        timeBudgetMs: Double = 55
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

        var collected: [InspectableUIElement] = []
        var liveMap: [Int: AXUIElement] = [:]
        var nextId = 1
        var seenKeys = Set<String>()

        var windowTitle = ""
        if let focusedWindow = copyAXElement(appElement, attribute: kAXFocusedWindowAttribute) {
            windowTitle = copyString(focusedWindow, attribute: kAXTitleAttribute) ?? ""
            let windowFrame = readFrame(of: focusedWindow)

            collectWindowElementsBFS(
                root: focusedWindow,
                windowFrame: windowFrame,
                maxElements: maxWindowElements,
                maxVisitedNodes: 550,
                deadline: deadline,
                collected: &collected,
                liveMap: &liveMap,
                nextId: &nextId,
                seenKeys: &seenKeys
            )
        }

        collectMenuBarItems(
            appElement: appElement,
            maxItems: maxMenuItems,
            deadline: deadline + 0.025, // small extra allowance for menu bar scan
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
            lines.append("#\(el.id) [\(el.kind.promptTag)] \(cleanLabel)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Perform Press / Click Action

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
        maxElements: Int,
        maxVisitedNodes: Int,
        deadline: CFAbsoluteTime,
        collected: inout [InspectableUIElement],
        liveMap: inout [Int: AXUIElement],
        nextId: inout Int,
        seenKeys: inout Set<String>
    ) {
        var queue: [(element: AXUIElement, depth: Int, inTabGroup: Bool)] = [(root, 0, false)]
        var head = 0
        var visited = 0
        let maxDepth = 14

        while head < queue.count && visited < maxVisitedNodes && collected.count < maxElements {
            if visited % 24 == 0 && CFAbsoluteTimeGetCurrent() > deadline {
                break
            }
            let current = queue[head]
            head += 1
            visited += 1

            let role = copyString(current.element, attribute: kAXRoleAttribute) ?? ""
            let subrole = copyString(current.element, attribute: kAXSubroleAttribute) ?? ""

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

            if let kind = mapInteractiveKind(role: role, subrole: subrole, inTabGroup: isTabGroup) {
                if isEnabled(current.element),
                   let label = extractBestLabel(of: current.element, kind: kind),
                   !label.isEmpty {
                    let isVisibleSize = (frame == nil) || ((frame?.width ?? 0) >= 2 && (frame?.height ?? 0) >= 2)
                    if isVisibleSize {
                        let dedupKey = "\(kind.rawValue)|\(label.lowercased())"
                        if seenKeys.insert(dedupKey).inserted {
                            let id = nextId
                            nextId += 1
                            collected.append(InspectableUIElement(
                                id: id,
                                kind: kind,
                                label: label,
                                frame: frame,
                                isSensitive: isSensitiveLabel(label)
                            ))
                            liveMap[id] = current.element
                        }
                    }
                }
                // Don't descend into leaf buttons/links/checkboxes (saves huge time on web buttons with nested spans)
                if kind == .button || kind == .link || kind == .checkbox || kind == .tab {
                    continue
                }
            }

            guard current.depth < maxDepth else { continue }
            if let children = copyChildren(of: current.element) {
                let cap = role == "AXWebArea" ? 120 : 60
                for child in children.prefix(cap) {
                    queue.append((child, current.depth + 1, isTabGroup))
                }
            }
        }
    }

    private static func mapInteractiveKind(role: String, subrole: String, inTabGroup: Bool) -> UIElementKind? {
        switch role {
        case kAXButtonRole:
            if subrole == "AXTabButton" { return .tab }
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
        default:
            return nil
        }
    }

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
        // Skip index 0 (Apple logo menu) and scan app menus
        for barItem in topItems.dropFirst().prefix(9) {
            if CFAbsoluteTimeGetCurrent() > deadline || menuCount >= maxItems { break }
            let topTitle = (copyString(barItem, attribute: kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !topTitle.isEmpty else { continue }
            // Skip Edit menu basic clipboard items & Help menu clutter unless small
            guard let subMenus = copyChildren(of: barItem) else { continue }
            for menu in subMenus {
                guard let items = copyChildren(of: menu) else { continue }
                for item in items.prefix(24) {
                    if menuCount >= maxItems || CFAbsoluteTimeGetCurrent() > deadline { break }
                    guard isEnabled(item) else { continue }
                    let itemTitle = (copyString(item, attribute: kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !itemTitle.isEmpty, itemTitle != "—" else { continue }

                    // Skip submenus that only open another container without direct action
                    if let sub = copyChildren(of: item), !sub.isEmpty { continue }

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
                    }
                }
            }
        }
    }

    // MARK: - AX Attribute Helpers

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
        down.post(tap: .cghidEventTap)
        usleep(25_000)
        up.post(tap: .cghidEventTap)

        if let originalPos {
            usleep(15_000)
            if let moveBack = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: originalPos, mouseButton: .left) {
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
