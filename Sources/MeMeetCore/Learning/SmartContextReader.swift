import Foundation
import AppKit
import ApplicationServices
import Carbon

public enum SmartContextReader {
    /// Apps whose text fields must never be inspected for privacy/security.
    public static let privacyBlacklist: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.apple.keychainaccess",
        "com.apple.SecurityAgent",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.lastpass.LastPass"
    ]

    /// Terminal emulators where smart sentence punctuation (auto-inserting ". ") would corrupt shell commands.
    public static let smartFormattingExcludedBundleIds: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "org.alacritty",
        "io.alacritty",
        "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm"
    ]

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Captures active app metadata and (if Accessibility is granted & app is not sensitive) nearby text and optional selection.
    public static func capture(includeScreenText: Bool = true, includeSelection: Bool = false) -> SmartContextSnapshot {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return SmartContextSnapshot()
        }
        let appName = app.localizedName ?? ""
        let bundleId = app.bundleIdentifier ?? ""

        if privacyBlacklist.contains(bundleId) {
            return SmartContextSnapshot(appName: appName, appBundleId: bundleId)
        }
        guard (includeScreenText || includeSelection), isAccessibilityTrusted(prompt: false) else {
            return SmartContextSnapshot(appName: appName, appBundleId: bundleId)
        }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        enableEnhancedAccessibilityIfNeeded(for: appElement)
        let windowTitle = readWindowTitle(from: appElement) ?? ""
        let editable = includeSelection ? hasEditableFocusedInput() : false
        let nearbyText = includeScreenText ? (readFocusedTextSnippet(maxChars: 500) ?? "") : ""
        let selectedText = includeSelection ? readSelectedText(for: appElement, allowClipboardFallback: true) : ""

        return SmartContextSnapshot(
            appName: appName,
            appBundleId: bundleId,
            windowTitle: windowTitle,
            nearbyText: nearbyText,
            selectedText: selectedText,
            hasEditableInput: editable
        )
    }

    /// Enables Chromium/Electron Accessibility tree (`AXEnhancedUserInterface`) so web/chat inputs
    /// expose `AXValue` and `AXSelectedText` reliably to macOS Accessibility APIs.
    public static func enableEnhancedAccessibilityIfNeeded(for appElement: AXUIElement) {
        _ = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    /// Returns true if the frontmost macOS application currently has focus inside an editable text input
    /// (native text field/area, search box, or Chromium/Electron contenteditable/input).
    public static func hasEditableFocusedInput() -> Bool {
        guard isAccessibilityTrusted(prompt: false) else { return false }
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            enableEnhancedAccessibilityIfNeeded(for: AXUIElementCreateApplication(pid))
        }

        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef else {
            return false
        }
        return isEditableElement(focusedRef as! AXUIElement)
    }

    private static func isEditableElement(_ element: AXUIElement) -> Bool {
        // 1. Check standard editable roles
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String {
            let editableRoles: Set<String> = [
                kAXTextFieldRole as String,
                kAXTextAreaRole as String,
                kAXComboBoxRole as String,
                "AXSearchField"
            ]
            if editableRoles.contains(role) {
                return true
            }
        }

        // 2. Check Chromium/Electron/WebKit "AXEditable" attribute
        var editableRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &editableRef) == .success,
           let isEditable = editableRef as? Bool, isEditable {
            return true
        }

        // 3. Check if AXValue or AXSelectedText is directly settable on the focused element
        var valueSettable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &valueSettable) == .success,
           valueSettable.boolValue {
            return true
        }

        var selectedSettable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &selectedSettable) == .success,
           selectedSettable.boolValue {
            return true
        }

        return false
    }

    /// Reads editability and a small window of text immediately before/after the caret in a single fast
    /// Accessibility lookup (~2–5 ms) for smart dictation insertion (punctuation, spacing, overlap trimming).
    public static func readFocusedCaretContext(maxCharsBefore: Int = 160) -> FocusedCaretContext {
        guard isAccessibilityTrusted(prompt: false) else {
            return FocusedCaretContext(isEditable: false)
        }

        let frontApp = NSWorkspace.shared.frontmostApplication
        let bundleId = frontApp?.bundleIdentifier ?? ""
        if let pid = frontApp?.processIdentifier {
            enableEnhancedAccessibilityIfNeeded(for: AXUIElementCreateApplication(pid))
        }

        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef else {
            return FocusedCaretContext(isEditable: false)
        }
        let element = focusedRef as! AXUIElement

        guard isEditableElement(element) else {
            return FocusedCaretContext(isEditable: false)
        }

        // Skip smart formatting in blacklisted apps, terminals, password fields, search/address bars.
        if privacyBlacklist.contains(bundleId) || smartFormattingExcludedBundleIds.contains(bundleId) {
            return FocusedCaretContext(isEditable: true, allowSmartFormatting: false)
        }

        var roleRef: CFTypeRef?
        let role = (AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success)
            ? (roleRef as? String ?? "")
            : ""
        var subroleRef: CFTypeRef?
        let subrole = (AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success)
            ? (subroleRef as? String ?? "")
            : ""

        if subrole == (kAXSecureTextFieldSubrole as String)
            || role == "AXSecureTextField"
            || role == "AXSearchField"
            || subrole == "AXSearchField" {
            return FocusedCaretContext(isEditable: true, allowSmartFormatting: false)
        }

        // Skip browser URL / address bars
        var descRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXDescriptionAttribute as CFString, &descRef) == .success,
           let desc = (descRef as? String)?.lowercased(),
           (desc.contains("address and search") || desc.contains("smart search field") || desc.contains("url")) {
            return FocusedCaretContext(isEditable: true, allowSmartFormatting: false)
        }

        // Fast path 1: AXSelectedTextRange + parameterized slice (1–3 ms, works on native Cocoa + Chromium/Electron)
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeRef,
           CFGetTypeID(rangeRef) == AXValueGetTypeID() {
            let axRange = rangeRef as! AXValue
            var cfRange = CFRange(location: 0, length: 0)
            if AXValueGetValue(axRange, .cfRange, &cfRange), cfRange.location >= 0 {
                let caretLoc = cfRange.location
                let selLen = max(0, cfRange.length)

                if caretLoc == 0 {
                    let afterChar = readSingleChar(of: element, atUTF16Offset: selLen)
                    return FocusedCaretContext(
                        isEditable: true,
                        textBeforeCaret: "",
                        charAfterCaret: afterChar,
                        selectionLength: selLen,
                        allowSmartFormatting: true
                    )
                }

                let sliceStart = max(0, caretLoc - maxCharsBefore)
                let sliceLen = caretLoc - sliceStart
                if let before = readRangeString(of: element, location: sliceStart, length: sliceLen) {
                    let afterChar = readSingleChar(of: element, atUTF16Offset: caretLoc + selLen)
                    return FocusedCaretContext(
                        isEditable: true,
                        textBeforeCaret: before,
                        charAfterCaret: afterChar,
                        selectionLength: selLen,
                        allowSmartFormatting: true
                    )
                }

                // Parameterized string unsupported -> slice direct AXValue string (no deep child walk)
                var directValRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &directValRef) == .success,
                   let full = directValRef as? String {
                    let ns = full as NSString
                    let clampedLoc = min(caretLoc, ns.length)
                    let start = max(0, clampedLoc - maxCharsBefore)
                    let before = ns.substring(with: NSRange(location: start, length: clampedLoc - start))
                    let afterOffset = clampedLoc + selLen
                    let afterChar: Character? = afterOffset < ns.length
                        ? ns.substring(with: NSRange(location: afterOffset, length: 1)).first
                        : nil
                    return FocusedCaretContext(
                        isEditable: true,
                        textBeforeCaret: before,
                        charAfterCaret: afterChar,
                        selectionLength: selLen,
                        allowSmartFormatting: true
                    )
                }
            }
        }

        // Fast path 2: WebKit / Chromium AXSelectedTextMarkerRange (strict 6 ms budget)
        if let markerCtx = readCaretContextViaTextMarkers(of: element, maxCharsBefore: min(maxCharsBefore, 120)) {
            return markerCtx
        }

        // Fast path 3: Direct AXValue string (only when short single-field control without range attribute)
        var directValRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &directValRef) == .success,
           let directStr = directValRef as? String {
            let tail = directStr.count <= maxCharsBefore ? directStr : String(directStr.suffix(maxCharsBefore))
            return FocusedCaretContext(
                isEditable: true,
                textBeforeCaret: tail,
                charAfterCaret: nil,
                selectionLength: 0,
                allowSmartFormatting: true
            )
        }

        // Caret position could not be read reliably -> paste safely without modifying text
        return FocusedCaretContext(isEditable: true, allowSmartFormatting: false)
    }

    private static func readRangeString(of element: AXUIElement, location: Int, length: Int) -> String? {
        guard location >= 0, length > 0 else { return "" }
        var cfRange = CFRange(location: location, length: length)
        guard let axRange = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var strRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            axRange,
            &strRef
        ) == .success, let str = strRef as? String else {
            return nil
        }
        return str
    }

    private static func readSingleChar(of element: AXUIElement, atUTF16Offset offset: Int) -> Character? {
        guard offset >= 0 else { return nil }
        return readRangeString(of: element, location: offset, length: 1)?.first
    }

    /// Reads up to `maxCharsBefore` characters immediately before the caret using WebKit/Chromium
    /// `AXSelectedTextMarkerRange`, bounded by a strict 6 ms budget so pasting stays instant.
    private static func readCaretContextViaTextMarkers(
        of element: AXUIElement,
        maxCharsBefore: Int
    ) -> FocusedCaretContext? {
        var markerRangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXSelectedTextMarkerRange" as CFString, &markerRangeRef) == .success,
              let markerRangeRef else {
            return nil
        }

        var selectedStrRef: CFTypeRef?
        let selectedStr: String = (AXUIElementCopyParameterizedAttributeValue(
            element,
            "AXStringForTextMarkerRange" as CFString,
            markerRangeRef,
            &selectedStrRef
        ) == .success) ? ((selectedStrRef as? String) ?? "") : ""

        var startMarkerRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            "AXStartTextMarkerForTextMarkerRange" as CFString,
            markerRangeRef,
            &startMarkerRef
        ) == .success, let startMarker = startMarkerRef else {
            return nil
        }

        let deadline = CFAbsoluteTimeGetCurrent() + 0.006
        var cursorMarker: CFTypeRef = startMarker
        var stepped = 0
        while stepped < maxCharsBefore && CFAbsoluteTimeGetCurrent() < deadline {
            var prevMarkerRef: CFTypeRef?
            let err = AXUIElementCopyParameterizedAttributeValue(
                element,
                "AXPreviousTextMarkerForTextMarker" as CFString,
                cursorMarker,
                &prevMarkerRef
            )
            guard err == .success, let prevMarker = prevMarkerRef, !CFEqual(prevMarker, cursorMarker) else {
                break
            }
            cursorMarker = prevMarker
            stepped += 1
        }

        let beforeText: String
        if stepped > 0 {
            let pair = [cursorMarker, startMarker] as CFArray
            var beforeRangeRef: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                element,
                "AXTextMarkerRangeForUnorderedTextMarkers" as CFString,
                pair,
                &beforeRangeRef
            ) == .success, let beforeRange = beforeRangeRef {
                var textRef: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(
                    element,
                    "AXStringForTextMarkerRange" as CFString,
                    beforeRange,
                    &textRef
                ) == .success, let text = textRef as? String {
                    beforeText = text
                } else {
                    beforeText = ""
                }
            } else {
                beforeText = ""
            }
        } else {
            beforeText = ""
        }

        return FocusedCaretContext(
            isEditable: true,
            textBeforeCaret: beforeText,
            charAfterCaret: nil,
            selectionLength: selectedStr.count,
            allowSmartFormatting: true
        )
    }

    /// Returns the currently focused AXUIElement and its string value (skipping password fields).
    /// Supports both native macOS text controls and Chromium/Electron `contenteditable` inputs.
    public static func readFocusedElementAndValue() -> (element: AXUIElement, text: String)? {
        guard isAccessibilityTrusted(prompt: false) else { return nil }
        if let app = NSWorkspace.shared.frontmostApplication {
            if let bundleId = app.bundleIdentifier, privacyBlacklist.contains(bundleId) {
                return nil
            }
            enableEnhancedAccessibilityIfNeeded(for: AXUIElementCreateApplication(app.processIdentifier))
        }

        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef else {
            return nil
        }
        let element = focusedRef as! AXUIElement

        // Never inspect secure text fields (password inputs)
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String,
           subrole == (kAXSecureTextFieldSubrole as String) {
            return nil
        }

        guard let text = readValue(of: element) else {
            return nil
        }
        return (element, text)
    }

    public static func readValue(of element: AXUIElement) -> String? {
        var valueRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
           let text = valueRef as? String, !text.isEmpty {
            return text
        }

        // Chromium / Electron `contenteditable` divs often store text in child AXStaticText nodes
        if let combined = collectChildText(of: element, depth: 0), !combined.isEmpty {
            return combined
        }

        if let text = valueRef as? String {
            return text
        }
        return nil
    }

    private static func collectChildText(of element: AXUIElement, depth: Int) -> String? {
        guard depth < 4 else { return nil }
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement], !children.isEmpty else {
            return nil
        }

        var parts: [String] = []
        for child in children.prefix(40) {
            var roleRef: CFTypeRef?
            let role = (AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleRef) == .success)
                ? (roleRef as? String ?? "")
                : ""
            if role == (kAXStaticTextRole as String) {
                var valRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(child, kAXValueAttribute as CFString, &valRef) == .success,
                   let s = valRef as? String, !s.isEmpty {
                    parts.append(s)
                }
            } else if let nested = collectChildText(of: child, depth: depth + 1), !nested.isEmpty {
                parts.append(nested)
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private static func readWindowTitle(from appElement: AXUIElement) -> String? {
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef else {
            return nil
        }
        let win = winRef as! AXUIElement
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success,
              let title = titleRef as? String else {
            return nil
        }
        return title
    }

    private static func readFocusedTextSnippet(maxChars: Int) -> String? {
        guard let (_, fullText) = readFocusedElementAndValue(), !fullText.isEmpty else {
            return nil
        }
        if fullText.count <= maxChars {
            return fullText
        }
        return String(fullText.suffix(maxChars))
    }

    // MARK: - Reliable Selected Text Extraction (Native + Chromium/Electron/WebKit)

    /// Reads the currently selected text in the frontmost application without triggering macOS alert beeps.
    /// Order:
    /// 1. `kAXSelectedTextAttribute` (native Cocoa / AppKit / Xcode / Notes / many Chromium inputs)
    /// 2. `kAXSelectedTextRangeAttribute` + `kAXStringForRangeParameterizedAttribute` (or `AXValue` slice)
    /// 3. `AXSelectedTextMarkerRange` + `AXStringForTextMarkerRange` (Safari / Chrome / Electron content)
    /// 4. Safe non-destructive `⌘C` probe ONLY if AX could not determine selection state AND Edit → Copy is enabled.
    public static func readSelectedText(
        for appElement: AXUIElement? = nil,
        allowClipboardFallback: Bool = true,
        maxChars: Int = 12_000
    ) -> String {
        guard isAccessibilityTrusted(prompt: false) else { return "" }

        let targetAppElement: AXUIElement?
        if let appElement {
            targetAppElement = appElement
        } else if let app = NSWorkspace.shared.frontmostApplication {
            if let bundleId = app.bundleIdentifier, privacyBlacklist.contains(bundleId) {
                return ""
            }
            let el = AXUIElementCreateApplication(app.processIdentifier)
            enableEnhancedAccessibilityIfNeeded(for: el)
            targetAppElement = el
        } else {
            targetAppElement = nil
        }

        var axDefinitivelyEmpty = false

        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focusedRef {
            let element = focusedRef as! AXUIElement

            // Never read from password / secure fields
            var subroleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
               let subrole = subroleRef as? String,
               subrole == (kAXSecureTextFieldSubrole as String) {
                return ""
            }

            // 1. Direct AXSelectedText
            var selectedRef: CFTypeRef?
            let directErr = AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selectedRef)
            if directErr == .success, let str = selectedRef as? String {
                if !str.isEmpty {
                    return clampSelection(str, maxChars: maxChars)
                }
            }

            // 2. AXSelectedTextRange -> range length check + parameterized string or AXValue slice
            var rangeRef: CFTypeRef?
            let rangeErr = AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef)
            if rangeErr == .success, let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() {
                let axVal = rangeRef as! AXValue
                var cfRange = CFRange(location: 0, length: 0)
                if AXValueGetValue(axVal, .cfRange, &cfRange) {
                    if cfRange.length == 0 {
                        axDefinitivelyEmpty = true
                    } else {
                        var paramStrRef: CFTypeRef?
                        if AXUIElementCopyParameterizedAttributeValue(
                            element,
                            kAXStringForRangeParameterizedAttribute as CFString,
                            axVal,
                            &paramStrRef
                        ) == .success, let str = paramStrRef as? String, !str.isEmpty {
                            return clampSelection(str, maxChars: maxChars)
                        }
                        if let full = readValue(of: element) {
                            let ns = full as NSString
                            if cfRange.location >= 0 && cfRange.location + cfRange.length <= ns.length {
                                let slice = ns.substring(with: NSRange(location: cfRange.location, length: cfRange.length))
                                if !slice.isEmpty {
                                    return clampSelection(slice, maxChars: maxChars)
                                }
                            }
                        }
                    }
                }
            }

            // 3. WebKit / Chromium AXSelectedTextMarkerRange
            var markerRangeRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, "AXSelectedTextMarkerRange" as CFString, &markerRangeRef) == .success,
               let markerRangeRef {
                var markerStrRef: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(
                    element,
                    "AXStringForTextMarkerRange" as CFString,
                    markerRangeRef,
                    &markerStrRef
                ) == .success, let str = markerStrRef as? String {
                    if !str.isEmpty {
                        return clampSelection(str, maxChars: maxChars)
                    } else {
                        axDefinitivelyEmpty = true
                    }
                }
            }
        }

        // 4. Safe clipboard probe only when AX couldn't read selection AND Edit -> Copy is actually enabled (no beep!)
        if allowClipboardFallback, !axDefinitivelyEmpty, let appEl = targetAppElement, isCopyMenuItemEnabled(for: appEl) {
            if let probed = probeSelectionViaCopy(), !probed.isEmpty {
                return clampSelection(probed, maxChars: maxChars)
            }
        }

        return ""
    }

    private static func clampSelection(_ text: String, maxChars: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxChars else { return trimmed }
        return String(trimmed.prefix(maxChars))
    }

    /// Checks whether the frontmost application's menu bar has an enabled `⌘C` (Copy) menu item.
    /// Prevents sending `⌘C` when nothing is selected (which would otherwise play a macOS alert beep).
    private static func isCopyMenuItemEnabled(for appElement: AXUIElement) -> Bool {
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBarRef else {
            return false
        }
        let menuBar = menuBarRef as! AXUIElement
        var barItemsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &barItemsRef) == .success,
              let barItems = barItemsRef as? [AXUIElement] else {
            return false
        }

        // Usually "Edit" is index 2, scan top-level menus (max 8) looking for the Cmd+C item
        for barItem in barItems.prefix(8) {
            var menusRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(barItem, kAXChildrenAttribute as CFString, &menusRef) == .success,
                  let menus = menusRef as? [AXUIElement] else { continue }
            for menu in menus {
                var itemsRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute as CFString, &itemsRef) == .success,
                      let items = itemsRef as? [AXUIElement] else { continue }
                for item in items.prefix(30) {
                    var cmdCharRef: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(item, kAXMenuItemCmdCharAttribute as CFString, &cmdCharRef) == .success,
                          let cmdChar = cmdCharRef as? String,
                          cmdChar.uppercased() == "C" else { continue }

                    // Ensure modifiers are plain Command (0 = Cmd only in AXMenuItemCmdModifiers)
                    var cmdModRef: CFTypeRef?
                    let modVal = (AXUIElementCopyAttributeValue(item, kAXMenuItemCmdModifiersAttribute as CFString, &cmdModRef) == .success)
                        ? ((cmdModRef as? Int) ?? 0)
                        : 0
                    guard modVal == 0 else { continue }

                    var enabledRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &enabledRef) == .success,
                       let enabled = enabledRef as? Bool {
                        return enabled
                    }
                }
            }
        }
        return false
    }

    /// Snapshots NSPasteboard, sends `⌘C`, waits briefly for the app to populate the pasteboard,
    /// reads the copied string, and restores the user's previous clipboard contents.
    private static func probeSelectionViaCopy() -> String? {
        let pb = NSPasteboard.general
        let savedItems: [[NSPasteboard.PasteboardType: Data]] = (pb.pasteboardItems ?? []).map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }

        let initialChangeCount = pb.changeCount
        let source = CGEventSource(stateID: .hidSystemState)
        let keyCodeC: CGKeyCode = CGKeyCode(kVK_ANSI_C)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCodeC, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCodeC, keyDown: false) else {
            return nil
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)

        // Poll up to 80 ms in 10 ms increments so fast apps return almost immediately
        var copiedText: String?
        for _ in 0..<8 {
            usleep(10_000)
            if pb.changeCount != initialChangeCount {
                copiedText = pb.string(forType: .string)
                break
            }
        }

        // Restore previous clipboard cleanly if we altered it
        if pb.changeCount != initialChangeCount {
            pb.clearContents()
            if !savedItems.isEmpty {
                let restored: [NSPasteboardItem] = savedItems.map { dict in
                    let item = NSPasteboardItem()
                    for (type, data) in dict {
                        item.setData(data, forType: type)
                    }
                    return item
                }
                pb.writeObjects(restored)
            }
        }

        return copiedText
    }
}
