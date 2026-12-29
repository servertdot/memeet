import Foundation

/// Lightweight snapshot of the focused editable text field around the current caret/selection.
/// Captured in a single fast Accessibility roundtrip right before pasting dictated text.
public struct FocusedCaretContext: Equatable, Sendable {
    public let isEditable: Bool
    public let textBeforeCaret: String
    public let charAfterCaret: Character?
    public let selectionLength: Int
    public let allowSmartFormatting: Bool

    public init(
        isEditable: Bool = false,
        textBeforeCaret: String = "",
        charAfterCaret: Character? = nil,
        selectionLength: Int = 0,
        allowSmartFormatting: Bool = true
    ) {
        self.isEditable = isEditable
        self.textBeforeCaret = textBeforeCaret
        self.charAfterCaret = charAfterCaret
        self.selectionLength = selectionLength
        self.allowSmartFormatting = allowSmartFormatting
    }
}

/// Deterministic plan describing what to paste (and whether to trim a stray trailing separator
/// before pasting when deduplicating a repeated phrase prefix).
public struct SmartInsertionPlan: Equatable, Sendable {
    public let textToInsert: String
    public let deleteCharsBeforeCaret: Int
    public let overlapRemovedWords: Int

    public var isNoOp: Bool {
        textToInsert.isEmpty && deleteCharsBeforeCaret == 0
    }

    public init(
        textToInsert: String,
        deleteCharsBeforeCaret: Int = 0,
        overlapRemovedWords: Int = 0
    ) {
        self.textToInsert = textToInsert
        self.deleteCharsBeforeCaret = max(0, deleteCharsBeforeCaret)
        self.overlapRemovedWords = max(0, overlapRemovedWords)
    }
}

/// Pure, zero-latency formatter that adapts dictated text to what is already in the focused input:
/// 1. **Overlap deduplication**: If the user paused mid-thought (e.g. field ends with `"мне нужно купить"`)
///    and restarts dictation repeating the lead-in (`"Мне нужно купить молоко и хлеб."`), trims the
///    overlapping prefix so words are never duplicated.
/// 2. **Smart sentence boundary (Granola-style)**: If the caret sits directly after a word with no
///    trailing space or punctuation (`"Я сейчас занят|"`), inserts `". "` before the new sentence so
///    sentences never glue together. If punctuation is already present (`"Привет.|"`), inserts only `" "`.
/// 3. **Mid-sentence continuation**: If the field already ends with a word + space (`"Мне нужно купить |"`),
///    treats the new dictation as continuing the same phrase and lowercases its first letter
///    (preserving acronyms like `API`, `iOS`, `SQL` and English `"I"` / `"I'm"`).
public enum SmartTextInsertionFormatter {
    private struct WordToken {
        let normalized: String
        let range: Range<String.Index>
    }

    private static let sentenceEndingChars: Set<Character> = [".", "!", "?", "…"]
    private static let nonSentencePunctChars: Set<Character> = [",", ";", ":", "—", "–", "-"]
    private static let openingOrPrefixChars: Set<Character> = [
        "(", "[", "{", "«", "„", "\"", "'", "“", "‘", "/", "@", "#", "$", "№", "`"
    ]
    private static let attachingLeadingPunctChars: Set<Character> = [
        ",", ".", "!", "?", "…", ";", ":", ")", "]", "}", "»"
    ]
    private static let englishFirstPersonExact: Set<String> = [
        "I", "I'm", "I'll", "I've", "I'd", "I’m", "I’ll", "I’ve", "I’d"
    ]

    public static func prepareInsertion(
        newText: String,
        context: FocusedCaretContext
    ) -> SmartInsertionPlan {
        let trimmedNew = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNew.isEmpty else {
            return SmartInsertionPlan(textToInsert: "")
        }

        guard context.allowSmartFormatting, !context.textBeforeCaret.isEmpty else {
            return SmartInsertionPlan(textToInsert: trimmedNew)
        }

        // Only inspect text on the current line before the caret.
        let beforeLine: String
        if let lastNewline = context.textBeforeCaret.lastIndex(where: { $0 == "\n" || $0 == "\r" }) {
            let afterIdx = context.textBeforeCaret.index(after: lastNewline)
            beforeLine = String(context.textBeforeCaret[afterIdx...])
        } else {
            beforeLine = context.textBeforeCaret
        }

        guard !beforeLine.isEmpty else {
            return SmartInsertionPlan(textToInsert: trimmedNew)
        }

        let needsTrailingSpace: Bool = {
            guard let after = context.charAfterCaret else { return false }
            if after.isWhitespace || after.isNewline { return false }
            if attachingLeadingPunctChars.contains(after) { return false }
            return after.isLetter || after.isNumber || openingOrPrefixChars.contains(after)
        }()

        func withTrailingSpaceIfNeeded(_ s: String) -> String {
            guard needsTrailingSpace, !s.isEmpty, s.last?.isWhitespace != true else { return s }
            return s + " "
        }

        // 1. High-precision overlap deduplication when not replacing a selection.
        if context.selectionLength == 0,
           let overlapPlan = tryDeduplicateOverlap(
               beforeLine: beforeLine,
               newText: trimmedNew,
               needsTrailingSpace: needsTrailingSpace
           ) {
            return overlapPlan
        }

        let endsWithWhitespace = beforeLine.last?.isWhitespace == true
        let lastNonSpace = beforeLine.last(where: { !$0.isWhitespace })

        guard let lastNonSpace else {
            // Line contains only leading indentation/spaces.
            return SmartInsertionPlan(textToInsert: withTrailingSpaceIfNeeded(trimmedNew))
        }

        // 2. Selection replacement: keep spacing natural without forcing a period mid-sentence.
        if context.selectionLength > 0 {
            if endsWithWhitespace {
                let isContinuationWord = isWordOrClosingChar(lastNonSpace)
                let adjusted = isContinuationWord ? lowercaseFirstWordIfAppropriate(trimmedNew) : trimmedNew
                return SmartInsertionPlan(textToInsert: withTrailingSpaceIfNeeded(adjusted))
            } else {
                let lastChar = beforeLine.last!
                if openingOrPrefixChars.contains(lastChar) || startsWithAttachingPunctuation(trimmedNew) {
                    return SmartInsertionPlan(textToInsert: withTrailingSpaceIfNeeded(trimmedNew))
                }
                let adjusted = isWordOrClosingChar(lastChar) ? lowercaseFirstWordIfAppropriate(trimmedNew) : trimmedNew
                return SmartInsertionPlan(textToInsert: withTrailingSpaceIfNeeded(" " + adjusted))
            }
        }

        // 3. Normal insertion (no overlap, no selection)
        if endsWithWhitespace {
            // Sentence already ended (e.g. "Привет. |") -> keep capitalized
            if sentenceEndingChars.contains(lastNonSpace) {
                return SmartInsertionPlan(textToInsert: withTrailingSpaceIfNeeded(trimmedNew))
            }
            // Comma / semicolon / colon / dash + space -> keep as-is (per preference)
            if nonSentencePunctChars.contains(lastNonSpace) || openingOrPrefixChars.contains(lastNonSpace) {
                return SmartInsertionPlan(textToInsert: withTrailingSpaceIfNeeded(trimmedNew))
            }
            // Word + space ("Мне нужно купить |") -> continuing the phrase -> lowercase first letter
            if isWordOrClosingChar(lastNonSpace) {
                let adjusted = lowercaseFirstWordIfAppropriate(trimmedNew)
                return SmartInsertionPlan(textToInsert: withTrailingSpaceIfNeeded(adjusted))
            }
            return SmartInsertionPlan(textToInsert: withTrailingSpaceIfNeeded(trimmedNew))
        } else {
            let lastChar = beforeLine.last!

            // Opening bracket, quote, slash, @, #, etc. -> attach directly
            if openingOrPrefixChars.contains(lastChar) {
                return SmartInsertionPlan(textToInsert: withTrailingSpaceIfNeeded(trimmedNew))
            }

            // If new text itself begins with punctuation (e.g. "," or "."), attach directly without extra space
            if startsWithAttachingPunctuation(trimmedNew) {
                return SmartInsertionPlan(textToInsert: withTrailingSpaceIfNeeded(trimmedNew))
            }

            // Punctuation already present without space ("Привет.|" or "Привет,|") -> add single space only
            if sentenceEndingChars.contains(lastChar) || nonSentencePunctChars.contains(lastChar) {
                return SmartInsertionPlan(textToInsert: withTrailingSpaceIfNeeded(" " + trimmedNew))
            }

            // Word directly before caret with no space and no punctuation ("Я сейчас занят|")
            if isWordOrClosingChar(lastChar) {
                // If caret is jammed right in front of another word's letters (mid-sentence), avoid injecting a period.
                if needsTrailingSpace {
                    let adjusted = lowercaseFirstWordIfAppropriate(trimmedNew)
                    return SmartInsertionPlan(textToInsert: " " + adjusted + " ")
                }
                // Granola-style: close the previous sentence with ". " and ensure new sentence starts capitalized.
                let capitalized = capitalizeFirstLetterIfNeeded(trimmedNew)
                return SmartInsertionPlan(textToInsert: ". " + capitalized)
            }

            return SmartInsertionPlan(textToInsert: withTrailingSpaceIfNeeded(" " + trimmedNew))
        }
    }

    // MARK: - Overlap Deduplication

    private static func tryDeduplicateOverlap(
        beforeLine: String,
        newText: String,
        needsTrailingSpace: Bool
    ) -> SmartInsertionPlan? {
        let beforeTokens = tokenizeWords(in: beforeLine)
        let newTokens = tokenizeWords(in: newText)
        guard !beforeTokens.isEmpty, !newTokens.isEmpty else { return nil }

        let trailingGap = String(beforeLine[beforeTokens.last!.range.upperBound...])
        let gapInfo = classifyTrailingGapForOverlap(trailingGap)
        guard gapInfo.allowed else { return nil }

        let maxK = min(beforeTokens.count, newTokens.count, 12)
        // Require >= 2 words normally to avoid accidental single-word collisions like
        // "У нас есть тест" + "Тест прошёл". Allow 1 word ONLY when the field has just
        // that single word so far (no sentence-ending punct) and newText extends it.
        let allowSingleWord = beforeTokens.count == 1 && newTokens.count >= 2 && !gapInfo.hasPunctuation
        let minK = allowSingleWord ? 1 : 2
        guard maxK >= minK else { return nil }

        var matchedK: Int? = nil
        for k in stride(from: maxK, through: minK, by: -1) {
            // Never delete a trailing period on a 1-word overlap.
            if k < 2 && gapInfo.hasPunctuation { continue }

            var allEqual = true
            let beforeStart = beforeTokens.count - k
            for i in 0..<k {
                if beforeTokens[beforeStart + i].normalized != newTokens[i].normalized {
                    allEqual = false
                    break
                }
            }
            if allEqual {
                matchedK = k
                break
            }
        }

        guard let k = matchedK else { return nil }

        let remainderStart = newTokens[k - 1].range.upperBound
        let rawRemainder = String(newText[remainderStart...])
        let trimmedRemainder = rawRemainder.trimmingCharacters(in: .whitespacesAndNewlines)

        // Entire new utterance was already typed at the end of the field.
        if trimmedRemainder.isEmpty {
            return SmartInsertionPlan(textToInsert: "", deleteCharsBeforeCaret: 0, overlapRemovedWords: k)
        }

        // Only trailing punctuation remained (e.g. field had "Мне нужно купить", new was "Мне нужно купить.").
        if trimmedRemainder.allSatisfy({ attachingLeadingPunctChars.contains($0) }) {
            if gapInfo.hasPunctuation {
                return SmartInsertionPlan(textToInsert: "", deleteCharsBeforeCaret: 0, overlapRemovedWords: k)
            }
            let deleteSpaces = trailingGap.allSatisfy(\.isWhitespace) ? trailingGap.count : 0
            return SmartInsertionPlan(
                textToInsert: trimmedRemainder,
                deleteCharsBeforeCaret: deleteSpaces,
                overlapRemovedWords: k
            )
        }

        var deleteCount = gapInfo.deleteCount
        var output: String

        if startsWithAttachingPunctuation(trimmedRemainder) {
            // e.g. "мне нужно купить " + "мне нужно купить, а ещё хлеб" -> delete trailing space if present
            if deleteCount == 0 && !trailingGap.isEmpty && trailingGap.allSatisfy(\.isWhitespace) {
                deleteCount = min(trailingGap.count, 2)
            }
            output = trimmedRemainder
        } else {
            let adjusted = lowercaseFirstWordIfAppropriate(trimmedRemainder)
            let alreadyHasSpace = deleteCount == 0 && (trailingGap.last?.isWhitespace == true)
            output = alreadyHasSpace ? adjusted : (" " + adjusted)
        }

        if needsTrailingSpace && !output.isEmpty && output.last?.isWhitespace != true {
            output += " "
        }

        return SmartInsertionPlan(
            textToInsert: output,
            deleteCharsBeforeCaret: deleteCount,
            overlapRemovedWords: k
        )
    }

    private struct TrailingGapInfo {
        let allowed: Bool
        let hasPunctuation: Bool
        let deleteCount: Int
    }

    /// Inspects characters between the last word in `beforeLine` and the caret.
    /// Allows empty/whitespace (no deletion) or a stray trailing `.` / `,` / `…` (+ optional single space)
    /// left by a previous finished dictation (deleted cleanly before inserting the continuation).
    private static func classifyTrailingGapForOverlap(_ gap: String) -> TrailingGapInfo {
        if gap.isEmpty {
            return TrailingGapInfo(allowed: true, hasPunctuation: false, deleteCount: 0)
        }
        if gap.allSatisfy(\.isWhitespace) {
            return TrailingGapInfo(allowed: gap.count <= 2, hasPunctuation: false, deleteCount: 0)
        }

        let chars = Array(gap)
        if chars.count == 1, (chars[0] == "." || chars[0] == "," || chars[0] == "…") {
            return TrailingGapInfo(allowed: true, hasPunctuation: true, deleteCount: 1)
        }
        if chars.count == 2,
           (chars[0] == "." || chars[0] == "," || chars[0] == "…"),
           chars[1] == " " {
            return TrailingGapInfo(allowed: true, hasPunctuation: true, deleteCount: 2)
        }
        return TrailingGapInfo(allowed: false, hasPunctuation: true, deleteCount: 0)
    }

    private static func tokenizeWords(in text: String) -> [WordToken] {
        var tokens: [WordToken] = []
        var idx = text.startIndex

        while idx < text.endIndex {
            while idx < text.endIndex && !isWordBodyChar(text[idx]) {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex else { break }

            let start = idx
            while idx < text.endIndex && isWordBodyChar(text[idx]) {
                idx = text.index(after: idx)
            }

            // Trim leading/trailing apostrophes or hyphens captured inside a token
            var wordStart = start
            var wordEnd = idx
            while wordStart < wordEnd && !text[wordStart].isLetter && !text[wordStart].isNumber {
                wordStart = text.index(after: wordStart)
            }
            while wordEnd > wordStart {
                let prev = text.index(before: wordEnd)
                if text[prev].isLetter || text[prev].isNumber {
                    break
                }
                wordEnd = prev
            }

            if wordStart < wordEnd {
                let raw = String(text[wordStart..<wordEnd])
                let norm = raw.lowercased().replacingOccurrences(of: "ё", with: "е")
                tokens.append(WordToken(normalized: norm, range: wordStart..<wordEnd))
            }
        }
        return tokens
    }

    private static func isWordBodyChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "'" || ch == "’" || ch == "-"
    }

    // MARK: - Casing & Character Helpers

    private static func isWordOrClosingChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == ")" || ch == "]" || ch == "}" || ch == "»" || ch == "\"" || ch == "”" || ch == "%"
    }

    private static func startsWithAttachingPunctuation(_ text: String) -> Bool {
        guard let first = text.first else { return false }
        return attachingLeadingPunctChars.contains(first)
    }

    /// Lowercases the first character of `text` when continuing mid-sentence,
    /// while preserving acronyms (`API`, `SQL`, `ТЗ`), camelCase brands (`iOS`, `macOS`, `TinyASR`),
    /// and the English first-person pronoun (`I`, `I'm`, `I'll`, `I've`, `I'd`).
    static func lowercaseFirstWordIfAppropriate(_ text: String) -> String {
        guard let firstChar = text.first, firstChar.isUppercase else {
            return text
        }

        // Extract leading word up to whitespace or punctuation (keeping apostrophes for "I'm").
        var endIdx = text.startIndex
        while endIdx < text.endIndex {
            let ch = text[endIdx]
            if ch.isLetter || ch.isNumber || ch == "'" || ch == "’" {
                endIdx = text.index(after: endIdx)
            } else {
                break
            }
        }
        let firstWord = String(text[text.startIndex..<endIdx])
        guard !firstWord.isEmpty else { return text }

        if englishFirstPersonExact.contains(firstWord) {
            return text
        }

        // Preserve acronyms (API, HTTP, КП) and mixed-case brands (MeMeet, TinyASR, OpenAI, MacBook).
        let afterFirst = firstWord.dropFirst()
        if afterFirst.contains(where: { $0.isUppercase }) {
            return text
        }

        let loweredFirst = String(firstChar).lowercased()
        return loweredFirst + text.dropFirst()
    }

    private static func capitalizeFirstLetterIfNeeded(_ text: String) -> String {
        guard let firstChar = text.first, firstChar.isLowercase else {
            return text
        }
        return String(firstChar).uppercased() + text.dropFirst()
    }
}
