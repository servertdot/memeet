import Foundation
import ApplicationServices

/// Watches the focused text field for ~25 seconds after MeMeet pastes a dictation.
/// If the user fixes a misrecognized word right after dictating, extracts the edited region
/// and triggers Auto-Learn via `DiffLearningEngine`.
public final class EditWatcher: @unchecked Sendable {
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.memeet.editwatcher")

    private var watchedElement: AXUIElement?
    private var baselineFieldText: String = ""
    private var insertedText: String = ""
    private var insertedRangeInBaseline: Range<String.Index>?
    private var lastObservedText: String = ""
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

        // Wait briefly for Cmd+V paste to settle in target app before taking baseline snapshot.
        queue.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self else { return }
            guard let (element, fieldText) = SmartContextReader.readFocusedElementAndValue(),
                  let range = fieldText.range(of: trimmed, options: .backwards) else {
                return
            }

            self.watchedElement = element
            self.baselineFieldText = fieldText
            self.lastObservedText = fieldText
            self.insertedText = trimmed
            self.insertedRangeInBaseline = range
            self.appBundleId = appBundleId
            self.dictationId = dictationId
            self.startedAt = Date()
            self.lastChangeAt = nil

            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 1.5, repeating: 1.5)
            t.setEventHandler { [weak self] in
                self?.poll()
            }
            self.timer = t
            t.resume()
        }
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
            finalizeIfChanged()
            stopInternal()
            return
        }

        if currentText != lastObservedText {
            lastObservedText = currentText
            lastChangeAt = now
        } else if let changedAt = lastChangeAt, now.timeIntervalSince(changedAt) >= 2.5 {
            // User paused typing after editing — commit learning!
            finalizeIfChanged()
            stopInternal()
        }
    }

    private func finalizeIfChanged() {
        guard lastObservedText != baselineFieldText,
              let baseRange = insertedRangeInBaseline else {
            return
        }
        let prefix = String(baselineFieldText[..<baseRange.lowerBound])
        let suffix = String(baselineFieldText[baseRange.upperBound...])

        guard let editedSegment = extractEditedSegment(
            currentText: lastObservedText,
            prefix: prefix,
            suffix: suffix
        ) else {
            return
        }

        let cleaned = editedSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != insertedText else { return }
        // Ignore if user erased everything or pasted a massive unrelated document
        guard cleaned.count <= max(insertedText.count * 2 + 40, 120) else { return }

        let id = dictationId
        let orig = insertedText
        let bundle = appBundleId
        onEditCaptured?(id, orig, cleaned, bundle)
    }

    private func extractEditedSegment(currentText: String, prefix: String, suffix: String) -> String? {
        // Match the unchanged prefix & suffix around the originally pasted dictation.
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
