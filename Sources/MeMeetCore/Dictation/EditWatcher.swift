import Foundation
import ApplicationServices

/// Watches the focused text field (native macOS OR Electron/browser chat inputs) for ~25 seconds
/// after MeMeet pastes a dictation. Captures user corrections even if the user hits Enter right after
/// fixing a typo (by preserving the last non-empty edited snapshot before the chat box clears).
public final class EditWatcher: @unchecked Sendable {
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.memeet.editwatcher")

    private var watchedElement: AXUIElement?
    private var baselineFieldText: String = ""
    private var insertedText: String = ""
    private var insertedRangeInBaseline: Range<String.Index>?
    private var lastObservedText: String = ""
    private var lastNonEmptyEditedText: String?
    private var lastChangeAt: Date?
    private var startedAt: Date = Date()
    private var appBundleId: String?
    private var dictationId: Int64?

    public var onEditCaptured: ((Int64?, String, String, String?) -> Void)?

    public init() {}

    public func beginWatching(
        dictationId: Int64?,
        insertedText: String,
        appBundleId: String?
    ) {
        stop()
        let trimmed = insertedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, SmartContextReader.isAccessibilityTrusted(prompt: false) else {
            return
        }

        // Wait briefly for Cmd+V paste to settle in target app (including Electron/web inputs)
        queue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.tryAttachBaseline(dictationId: dictationId, trimmed: trimmed, appBundleId: appBundleId, attempt: 1)
        }
    }

    private func tryAttachBaseline(dictationId: Int64?, trimmed: String, appBundleId: String?, attempt: Int) {
        guard let (element, fieldText) = SmartContextReader.readFocusedElementAndValue() else {
            if attempt < 3 {
                queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.tryAttachBaseline(dictationId: dictationId, trimmed: trimmed, appBundleId: appBundleId, attempt: attempt + 1)
                }
            }
            return
        }

        let foundRange: Range<String.Index>?
        if let exact = fieldText.range(of: trimmed, options: .backwards) {
            foundRange = exact
        } else if trimmed.count >= 12 {
            // Fallback: match the first 16 chars if Electron normalized newlines/spaces on paste
            let head = String(trimmed.prefix(16))
            if let headRange = fieldText.range(of: head, options: .backwards) {
                foundRange = headRange.lowerBound..<fieldText.endIndex
            } else {
                foundRange = nil
            }
        } else {
            foundRange = nil
        }

        guard let range = foundRange else {
            if attempt < 3 {
                queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.tryAttachBaseline(dictationId: dictationId, trimmed: trimmed, appBundleId: appBundleId, attempt: attempt + 1)
                }
            }
            return
        }

        self.watchedElement = element
        self.baselineFieldText = fieldText
        self.lastObservedText = fieldText
        self.lastNonEmptyEditedText = nil
        self.insertedText = trimmed
        self.insertedRangeInBaseline = range
        self.appBundleId = appBundleId
        self.dictationId = dictationId
        self.startedAt = Date()
        self.lastChangeAt = nil

        // Poll at 350ms so even fast chat edits followed immediately by Enter are captured!
        let t = DispatchSource.makeTimerSource(queue: self.queue)
        t.schedule(deadline: .now() + 0.35, repeating: 0.35)
        t.setEventHandler { [weak self] in
            self?.poll()
        }
        self.timer = t
        t.resume()
    }

    public func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            watchedElement = nil
            baselineFieldText = ""
            insertedText = ""
            insertedRangeInBaseline = nil
            lastObservedText = ""
            lastNonEmptyEditedText = nil
            lastChangeAt = nil
        }
    }

    private func poll() {
        let now = Date()
        if now.timeIntervalSince(startedAt) > 25.0 {
            finalizeIfChanged()
            stopInternal()
            return
        }

        guard let element = watchedElement,
              let currentText = SmartContextReader.readValue(of: element) else {
            // Element lost focus or disappeared -> commit whatever valid edit we captured before!
            finalizeIfChanged()
            stopInternal()
            return
        }

        let trimmedCurrent = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedCurrent.isEmpty && !baselineFieldText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Chat message was just sent (Enter cleared the input box) -> commit last captured edit immediately!
            finalizeIfChanged()
            stopInternal()
            return
        }

        if currentText != lastObservedText {
            lastObservedText = currentText
            if currentText != baselineFieldText && !trimmedCurrent.isEmpty {
                lastNonEmptyEditedText = currentText
            }
            lastChangeAt = now
        } else if let changedAt = lastChangeAt, now.timeIntervalSince(changedAt) >= 1.4 {
            // User paused typing after editing — commit learning!
            finalizeIfChanged()
            stopInternal()
        }
    }

    private func finalizeIfChanged() {
        guard let candidateFullText = lastNonEmptyEditedText,
              candidateFullText != baselineFieldText,
              let baseRange = insertedRangeInBaseline else {
            return
        }
        let prefix = String(baselineFieldText[..<baseRange.lowerBound])
        let suffix = String(baselineFieldText[baseRange.upperBound...])

        guard let editedSegment = extractEditedSegment(
            currentText: candidateFullText,
            prefix: prefix,
            suffix: suffix
        ) else {
            return
        }

        let cleaned = editedSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != insertedText else { return }
        guard cleaned.count <= max(insertedText.count * 2 + 50, 140) else { return }

        let id = dictationId
        let orig = insertedText
        let bundle = appBundleId
        lastNonEmptyEditedText = nil
        onEditCaptured?(id, orig, cleaned, bundle)
    }

    private func extractEditedSegment(currentText: String, prefix: String, suffix: String) -> String? {
        var startIdx = currentText.startIndex
        if !prefix.isEmpty {
            let prefixAnchor = String(prefix.suffix(min(prefix.count, 40)))
            if let found = currentText.range(of: prefixAnchor) {
                startIdx = found.upperBound
            } else if currentText.hasPrefix(prefix) {
                startIdx = currentText.index(currentText.startIndex, offsetBy: prefix.count)
            } else {
                return nil
            }
        }

        var endIdx = currentText.endIndex
        if !suffix.isEmpty {
            let suffixAnchor = String(suffix.prefix(min(suffix.count, 40)))
            if let found = currentText.range(of: suffixAnchor, options: .backwards, range: startIdx..<currentText.endIndex) {
                endIdx = found.lowerBound
            } else {
                return nil
            }
        }

        guard startIdx < endIdx else { return nil }
        return String(currentText[startIdx..<endIdx])
    }

    private func stopInternal() {
        timer?.cancel()
        timer = nil
        watchedElement = nil
    }
}
