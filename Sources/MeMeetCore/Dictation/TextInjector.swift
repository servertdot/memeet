import Foundation
import AppKit
import Carbon

public enum TextInjectionOutcome: Sendable {
    case pasted
    case copiedOnly
}

public enum TextInjector {
    /// Pastes text into the frontmost app via clipboard + Cmd+V, restoring the user's previous clipboard afterwards.
    @MainActor
    public static func inject(_ text: String, restoreClipboard: Bool = true) -> TextInjectionOutcome {
        guard !text.isEmpty else { return .copiedOnly }

        let pasteboard = NSPasteboard.general
        let savedItems: [[NSPasteboard.PasteboardType: Data]] = restoreClipboard ? snapshotPasteboard(pasteboard) : []

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        guard SmartContextReader.isAccessibilityTrusted(prompt: false) else {
            return .copiedOnly
        }

        sendCommandV()

        if restoreClipboard && !savedItems.isEmpty {
            let changeCountAfterSet = pasteboard.changeCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                // Only restore if nothing else wrote to clipboard in the meantime
                if pasteboard.changeCount == changeCountAfterSet {
                    restorePasteboard(pasteboard, items: savedItems)
                }
            }
        }

        return .pasted
    }

    private static func sendCommandV() {
        let source = CGEventSource(stateID: .hidSystemState)
        let keyCodeV: CGKeyCode = CGKeyCode(kVK_ANSI_V)

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: false) else {
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    private static func snapshotPasteboard(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        guard let items = pb.pasteboardItems else { return [] }
        return items.map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }
    }

    private static func restorePasteboard(_ pb: NSPasteboard, items: [[NSPasteboard.PasteboardType: Data]]) {
        pb.clearContents()
        let newItems: [NSPasteboardItem] = items.map { dict in
            let item = NSPasteboardItem()
            for (type, data) in dict {
                item.setData(data, forType: type)
            }
            return item
        }
        pb.writeObjects(newItems)
    }
}
