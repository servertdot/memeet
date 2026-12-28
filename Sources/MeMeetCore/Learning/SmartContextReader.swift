import Foundation
import AppKit
import ApplicationServices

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

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Captures active app metadata and (if Accessibility is granted & app is not sensitive) nearby text.
    public static func capture(includeScreenText: Bool = true) -> SmartContextSnapshot {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return SmartContextSnapshot()
        }
        let appName = app.localizedName ?? ""
        let bundleId = app.bundleIdentifier ?? ""

        if privacyBlacklist.contains(bundleId) {
            return SmartContextSnapshot(appName: appName, appBundleId: bundleId)
        }
        guard includeScreenText, isAccessibilityTrusted(prompt: false) else {
            return SmartContextSnapshot(appName: appName, appBundleId: bundleId)
        }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        let windowTitle = readWindowTitle(from: appElement) ?? ""
        let nearbyText = readFocusedTextSnippet(maxChars: 500) ?? ""

        return SmartContextSnapshot(
            appName: appName,
            appBundleId: bundleId,
            windowTitle: windowTitle,
            nearbyText: nearbyText
        )
    }

    /// Returns true if the frontmost macOS application currently has focus inside an editable text input
    /// (native text field/area, search box, or Chromium/Electron contenteditable/input).
    public static func hasEditableFocusedInput() -> Bool {
        guard isAccessibilityTrusted(prompt: false) else { return false }

        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef else {
            return false
        }
        let element = focusedRef as! AXUIElement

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

    /// Returns the currently focused AXUIElement and its string value (skipping password fields).
    public static func readFocusedElementAndValue() -> (element: AXUIElement, text: String)? {
        guard isAccessibilityTrusted(prompt: false) else { return nil }
        if let bundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
           privacyBlacklist.contains(bundleId) {
            return nil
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

        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
              let text = valueRef as? String else {
            return nil
        }
        return (element, text)
    }

    public static func readValue(of element: AXUIElement) -> String? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
              let text = valueRef as? String else {
            return nil
        }
        return text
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
}
