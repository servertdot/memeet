import Foundation
import AppKit
import Carbon

/// Low-level macOS input primitives (hotkeys, text injection, and wheel scrolling)
/// for deterministic multi-step voice agent execution.
public enum InputPrimitivesEngine {
    /// Marker stamped onto `CGEventField.eventSourceUserData` for synthetic keystrokes
    /// sent by MeMeet so `GlobalHotkeyManager`'s head-of-stream event tap ignores them
    /// (preventing e.g. `press_hotkey("escape")` in Live Mode from triggering MeMeet's own Cancel/Esc handler).
    public static let syntheticEventUserDataMarker: Int64 = 0x4D45_4D54_5359_4E54

    private static let sensitiveNormalizedHotkeys: Set<String> = [
        "return",
        "cmd+return",
        "ctrl+return",
        "cmd+q",
        "cmd+backspace",
        "cmd+shift+backspace",
        "cmd+opt+escape",
        "cmd+ctrl+q"
    ]

    private static let blockedNormalizedHotkeys: Set<String> = [
        "cmd+opt+escape",
        "cmd+ctrl+q"
    ]

    /// Returns `true` for keyboard shortcuts that can submit, send, quit, or delete content.
    /// Navigation/search shortcuts (e.g. `cmd+k`, `cmd+l`, `cmd+f`, `tab`, arrows, `escape`, `shift+return`) return `false`.
    public static func isSensitiveHotkey(_ spec: String, appBundleId: String = "") -> Bool {
        _ = appBundleId
        guard let normalized = normalizeHotkeySpec(spec) else { return false }
        return sensitiveNormalizedHotkeys.contains(normalized)
    }

    /// Parses a human-readable hotkey spec (e.g. `"cmd+k"`, `"cmd+shift+t"`, `"return"`, `"down"`, `"⌘K"`)
    /// into a Carbon virtual key code and `CGEventFlags`.
    public static func parseHotkeySpec(_ spec: String) -> (keyCode: UInt16, flags: CGEventFlags)? {
        guard let parts = tokenizeHotkeySpec(spec), let keyToken = parts.key else {
            return nil
        }
        guard let keyCode = keyCodeMap[keyToken] else {
            return nil
        }

        var flags: CGEventFlags = []
        for mod in parts.modifiers {
            switch mod {
            case "cmd": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt": flags.insert(.maskAlternate)
            case "ctrl": flags.insert(.maskControl)
            default: return nil
            }
        }
        return (keyCode, flags)
    }

    /// Presses a keyboard shortcut via `CGEvent` on `.cghidEventTap` and returns a human-readable label (e.g. `"⌘K"`, `"↩"`).
    public static func pressHotkey(_ spec: String) throws -> String {
        guard let parts = tokenizeHotkeySpec(spec),
              let parsed = parseHotkeySpec(spec),
              let normalized = normalizeHotkeySpec(spec) else {
            throw VoiceActionError.invalidArguments("keys: \(spec)")
        }

        if blockedNormalizedHotkeys.contains(normalized) {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Blocked restricted system shortcut: \(spec)",
                ru: "Системное сочетание клавиш заблокировано: \(spec)"
            ))
        }

        guard SmartContextReader.isAccessibilityTrusted(prompt: false) else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Accessibility permission required to press shortcuts",
                ru: "Требуется разрешение Универсального доступа для нажатия клавиш"
            ))
        }

        let source = CGEventSource(stateID: .hidSystemState)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(parsed.keyCode), keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(parsed.keyCode), keyDown: false) else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Failed to synthesize keyboard shortcut \(spec)",
                ru: "Не удалось отправить сочетание клавиш \(spec)"
            ))
        }

        keyDown.flags = parsed.flags
        keyUp.flags = parsed.flags
        keyDown.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventUserDataMarker)
        keyUp.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventUserDataMarker)
        keyDown.post(tap: .cghidEventTap)
        usleep(12_000)
        keyUp.post(tap: .cghidEventTap)

        return formatHotkeyDisplay(modifiers: parts.modifiers, key: parts.key ?? spec)
    }

    /// Injects text into the currently focused field via clipboard + Cmd+V (restoring the user's clipboard afterwards),
    /// and optionally presses Return to submit.
    @MainActor
    public static func typeText(_ text: String, submit: Bool = false) async throws {
        guard !text.isEmpty else {
            throw VoiceActionError.invalidArguments("text")
        }

        let outcome = TextInjector.inject(text, restoreClipboard: true)
        guard outcome == .pasted else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Accessibility permission required to type text",
                ru: "Требуется разрешение Универсального доступа для ввода текста"
            ))
        }

        if submit {
            try? await Task.sleep(nanoseconds: 90_000_000)
            _ = try pressHotkey("return")
        }
    }

    /// Scrolls the active view in `"down"`, `"up"`, `"left"`, or `"right"` direction by `amount` lines (clamped to 1...20).
    public static func scroll(direction: String, amount: Int = 5) throws {
        let dir = direction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lines = Int32(max(1, min(20, amount)))

        let dy: Int32
        let dx: Int32
        switch dir {
        case "down":
            dy = -lines
            dx = 0
        case "up":
            dy = lines
            dx = 0
        case "left":
            dy = 0
            dx = lines
        case "right":
            dy = 0
            dx = -lines
        default:
            throw VoiceActionError.invalidArguments("direction: \(direction)")
        }

        guard SmartContextReader.isAccessibilityTrusted(prompt: false) else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Accessibility permission required to scroll",
                ru: "Требуется разрешение Универсального доступа для прокрутки"
            ))
        }

        let source = CGEventSource(stateID: .hidSystemState)
        guard let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .line,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0
        ) else {
            throw VoiceActionError.executionFailed(L10n.tr(
                "Failed to synthesize scroll event",
                ru: "Не удалось выполнить прокрутку"
            ))
        }
        event.post(tap: .cghidEventTap)
    }

    /// Clicks at absolute Quartz screen coordinates `point` using synthetic mouse `CGEvent`s.
    /// Supports left-click, right-click, and double-click (`clickState = 2`), stamping every
    /// synthetic event with `syntheticEventUserDataMarker` and restoring the user's cursor afterward.
    @discardableResult
    public static func clickAtScreenPoint(
        _ point: CGPoint,
        doubleClick: Bool = false,
        rightClick: Bool = false
    ) -> Bool {
        guard point.x.isFinite, point.y.isFinite else { return false }
        guard SmartContextReader.isAccessibilityTrusted(prompt: false) else { return false }

        let originalPos = CGEvent(source: nil)?.location
        let source = CGEventSource(stateID: .hidSystemState)
        let downType: CGEventType = rightClick ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = rightClick ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = rightClick ? .right : .left

        guard let down1 = CGEvent(
            mouseEventSource: source,
            mouseType: downType,
            mouseCursorPosition: point,
            mouseButton: button
        ),
        let up1 = CGEvent(
            mouseEventSource: source,
            mouseType: upType,
            mouseCursorPosition: point,
            mouseButton: button
        ) else {
            return false
        }

        down1.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventUserDataMarker)
        up1.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventUserDataMarker)
        down1.setIntegerValueField(.mouseEventClickState, value: 1)
        up1.setIntegerValueField(.mouseEventClickState, value: 1)

        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
        usleep(15_000)
        down1.post(tap: .cghidEventTap)
        usleep(22_000)
        up1.post(tap: .cghidEventTap)

        if doubleClick {
            usleep(35_000)
            if let down2 = CGEvent(
                mouseEventSource: source,
                mouseType: downType,
                mouseCursorPosition: point,
                mouseButton: button
            ),
            let up2 = CGEvent(
                mouseEventSource: source,
                mouseType: upType,
                mouseCursorPosition: point,
                mouseButton: button
            ) {
                down2.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventUserDataMarker)
                up2.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventUserDataMarker)
                down2.setIntegerValueField(.mouseEventClickState, value: 2)
                up2.setIntegerValueField(.mouseEventClickState, value: 2)
                down2.post(tap: .cghidEventTap)
                usleep(22_000)
                up2.post(tap: .cghidEventTap)
            }
        }

        if let originalPos {
            usleep(15_000)
            CGWarpMouseCursorPosition(originalPos)
            CGAssociateMouseAndMouseCursorPosition(1)
            if let moveBack = CGEvent(
                mouseEventSource: source,
                mouseType: .mouseMoved,
                mouseCursorPosition: originalPos,
                mouseButton: .left
            ) {
                moveBack.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventUserDataMarker)
                moveBack.post(tap: .cghidEventTap)
            }
        }
        return true
    }

    // MARK: - Hotkey Normalization & Key Map

    private struct HotkeyParts {
        let modifiers: Set<String>
        let key: String?
    }

    private static func normalizeHotkeySpec(_ spec: String) -> String? {
        guard let parts = tokenizeHotkeySpec(spec), let key = parts.key else {
            return nil
        }
        let orderedMods = ["cmd", "ctrl", "opt", "shift"].filter { parts.modifiers.contains($0) }
        return (orderedMods + [key]).joined(separator: "+")
    }

    private static func tokenizeHotkeySpec(_ spec: String) -> HotkeyParts? {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        // Expand Unicode modifier glyphs so forms like "⌘k" or "⌘⇧t" parse cleanly
        let expanded = trimmed
            .replacingOccurrences(of: "⌘", with: " cmd ")
            .replacingOccurrences(of: "⇧", with: " shift ")
            .replacingOccurrences(of: "⌥", with: " opt ")
            .replacingOccurrences(of: "⌃", with: " ctrl ")

        let rawTokens = expanded
            .split { $0 == "+" || $0.isWhitespace }
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !rawTokens.isEmpty else { return nil }

        var modifiers = Set<String>()
        for token in rawTokens.dropLast() {
            guard let canonicalMod = canonicalModifier(token) else {
                return nil
            }
            modifiers.insert(canonicalMod)
        }

        guard let lastRaw = rawTokens.last else { return nil }
        // Reject specs consisting solely of modifiers (e.g. "cmd")
        if canonicalModifier(lastRaw) != nil {
            return nil
        }

        let canonicalKey = canonicalKeyName(lastRaw)
        guard keyCodeMap[canonicalKey] != nil else { return nil }
        return HotkeyParts(modifiers: modifiers, key: canonicalKey)
    }

    private static func canonicalModifier(_ token: String) -> String? {
        switch token {
        case "cmd", "command", "⌘": return "cmd"
        case "shift", "⇧": return "shift"
        case "opt", "option", "alt", "⌥": return "opt"
        case "ctrl", "control", "⌃": return "ctrl"
        default: return nil
        }
    }

    private static func canonicalKeyName(_ token: String) -> String {
        switch token {
        case "enter", "return", "↩", "⏎": return "return"
        case "esc", "escape", "⎋": return "escape"
        case "tab", "⇥": return "tab"
        case "space", "spacebar": return "space"
        case "backspace", "delete", "del", "⌫": return "backspace"
        case "forwarddelete", "fwddelete", "⌦": return "forwarddelete"
        case "up", "uparrow", "arrowup", "↑": return "up"
        case "down", "downarrow", "arrowdown", "↓": return "down"
        case "left", "leftarrow", "arrowleft", "←": return "left"
        case "right", "rightarrow", "arrowright", "→": return "right"
        case "slash": return "/"
        case "period": return "."
        case "comma": return ","
        case "minus": return "-"
        case "equal", "equals": return "="
        case "leftbracket": return "["
        case "rightbracket": return "]"
        default: return token
        }
    }

    private static func formatHotkeyDisplay(modifiers: Set<String>, key: String) -> String {
        var prefix = ""
        if modifiers.contains("ctrl") { prefix += "⌃" }
        if modifiers.contains("opt") { prefix += "⌥" }
        if modifiers.contains("shift") { prefix += "⇧" }
        if modifiers.contains("cmd") { prefix += "⌘" }

        let keyDisplay: String
        switch key {
        case "return": keyDisplay = "↩"
        case "escape": keyDisplay = "⎋"
        case "tab": keyDisplay = "⇥"
        case "space": keyDisplay = "Space"
        case "backspace": keyDisplay = "⌫"
        case "forwarddelete": keyDisplay = "⌦"
        case "up": keyDisplay = "↑"
        case "down": keyDisplay = "↓"
        case "left": keyDisplay = "←"
        case "right": keyDisplay = "→"
        default: keyDisplay = key.uppercased()
        }
        return prefix + keyDisplay
    }

    private static let keyCodeMap: [String: UInt16] = [
        // Letters
        "a": UInt16(kVK_ANSI_A),
        "b": UInt16(kVK_ANSI_B),
        "c": UInt16(kVK_ANSI_C),
        "d": UInt16(kVK_ANSI_D),
        "e": UInt16(kVK_ANSI_E),
        "f": UInt16(kVK_ANSI_F),
        "g": UInt16(kVK_ANSI_G),
        "h": UInt16(kVK_ANSI_H),
        "i": UInt16(kVK_ANSI_I),
        "j": UInt16(kVK_ANSI_J),
        "k": UInt16(kVK_ANSI_K),
        "l": UInt16(kVK_ANSI_L),
        "m": UInt16(kVK_ANSI_M),
        "n": UInt16(kVK_ANSI_N),
        "o": UInt16(kVK_ANSI_O),
        "p": UInt16(kVK_ANSI_P),
        "q": UInt16(kVK_ANSI_Q),
        "r": UInt16(kVK_ANSI_R),
        "s": UInt16(kVK_ANSI_S),
        "t": UInt16(kVK_ANSI_T),
        "u": UInt16(kVK_ANSI_U),
        "v": UInt16(kVK_ANSI_V),
        "w": UInt16(kVK_ANSI_W),
        "x": UInt16(kVK_ANSI_X),
        "y": UInt16(kVK_ANSI_Y),
        "z": UInt16(kVK_ANSI_Z),

        // Digits
        "0": UInt16(kVK_ANSI_0),
        "1": UInt16(kVK_ANSI_1),
        "2": UInt16(kVK_ANSI_2),
        "3": UInt16(kVK_ANSI_3),
        "4": UInt16(kVK_ANSI_4),
        "5": UInt16(kVK_ANSI_5),
        "6": UInt16(kVK_ANSI_6),
        "7": UInt16(kVK_ANSI_7),
        "8": UInt16(kVK_ANSI_8),
        "9": UInt16(kVK_ANSI_9),

        // Navigation & editing
        "return": UInt16(kVK_Return),
        "escape": UInt16(kVK_Escape),
        "tab": UInt16(kVK_Tab),
        "space": UInt16(kVK_Space),
        "backspace": UInt16(kVK_Delete),
        "forwarddelete": UInt16(kVK_ForwardDelete),
        "up": UInt16(kVK_UpArrow),
        "down": UInt16(kVK_DownArrow),
        "left": UInt16(kVK_LeftArrow),
        "right": UInt16(kVK_RightArrow),
        "home": UInt16(kVK_Home),
        "end": UInt16(kVK_End),
        "pageup": UInt16(kVK_PageUp),
        "pagedown": UInt16(kVK_PageDown),

        // Function keys
        "f1": UInt16(kVK_F1),
        "f2": UInt16(kVK_F2),
        "f3": UInt16(kVK_F3),
        "f4": UInt16(kVK_F4),
        "f5": UInt16(kVK_F5),
        "f6": UInt16(kVK_F6),
        "f7": UInt16(kVK_F7),
        "f8": UInt16(kVK_F8),
        "f9": UInt16(kVK_F9),
        "f10": UInt16(kVK_F10),
        "f11": UInt16(kVK_F11),
        "f12": UInt16(kVK_F12),

        // Punctuation
        "/": UInt16(kVK_ANSI_Slash),
        ".": UInt16(kVK_ANSI_Period),
        ",": UInt16(kVK_ANSI_Comma),
        "-": UInt16(kVK_ANSI_Minus),
        "=": UInt16(kVK_ANSI_Equal),
        "[": UInt16(kVK_ANSI_LeftBracket),
        "]": UInt16(kVK_ANSI_RightBracket)
    ]
}
