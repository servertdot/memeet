import Foundation

public struct AppliedCorrectionsOutput: Equatable, Sendable {
    public let text: String
    public let appliedCount: Int

    public init(text: String, appliedCount: Int) {
        self.text = text
        self.appliedCount = appliedCount
    }
}

public enum DiffLearningEngine {
    /// Extracts word-level replacement pairs and new dictionary terms from an edit (`original` -> `edited`).
    public static func analyzeEdit(original: String, edited: String) -> LearningResult {
        let origTokens = tokenizeWords(original)
        let editTokens = tokenizeWords(edited)
        guard !origTokens.isEmpty, !editTokens.isEmpty else {
            return LearningResult(learnedTerms: [], learnedPairs: [])
        }
        if origTokens.map({ $0.normalized }) == editTokens.map({ $0.normalized }) &&
            origTokens.map({ $0.clean }) == editTokens.map({ $0.clean }) {
            return LearningResult(learnedTerms: [], learnedPairs: [])
        }

        // LCS alignment on normalized words so case-only changes ("granola" -> "Granola") still show up if needed
        let anchors = computeLCSAnchors(
            a: origTokens.map(\.normalized),
            b: editTokens.map(\.normalized)
        )

        var learnedPairs: [(wrong: String, right: String)] = []
        var learnedTerms: [String] = []
        var seenPairKeys = Set<String>()
        var seenTerms = Set<String>()

        func addTerm(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2, trimmed.count <= 48 else { return }
            let key = trimmed.lowercased()
            guard !seenTerms.contains(key) else { return }
            seenTerms.insert(key)
            learnedTerms.append(trimmed)
        }

        func addPair(wrong: String, right: String) {
            let w = wrong.trimmingCharacters(in: .whitespacesAndNewlines)
            let r = right.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !w.isEmpty, !r.isEmpty else { return }
            guard w.lowercased() != r.lowercased() || w != r else { return }
            let key = "\(w.lowercased())=>\(r.lowercased())"
            guard !seenPairKeys.contains(key) else { return }
            seenPairKeys.insert(key)
            learnedPairs.append((wrong: w, right: r))
        }

        // Also check casing corrections on anchored tokens (e.g. "tinyasr" -> "TinyASR")
        for (ai, bi) in anchors {
            let aClean = origTokens[ai].clean
            let bClean = editTokens[bi].clean
            if aClean != bClean, aClean.lowercased() == bClean.lowercased(), isInterestingTerm(bClean) {
                addTerm(bClean)
                addPair(wrong: aClean, right: bClean)
            }
        }

        // Inspect mismatched spans between anchors
        let extendedAnchors = [(-1, -1)] + anchors + [(origTokens.count, editTokens.count)]
        for k in 0..<(extendedAnchors.count - 1) {
            let aStart = extendedAnchors[k].0 + 1
            let aEnd = extendedAnchors[k + 1].0
            let bStart = extendedAnchors[k].1 + 1
            let bEnd = extendedAnchors[k + 1].1

            let aSpan = aEnd > aStart ? Array(origTokens[aStart..<aEnd]) : []
            let bSpan = bEnd > bStart ? Array(editTokens[bStart..<bEnd]) : []

            // Skip pure deletions or huge rewrites (> 4 words on either side)
            guard !bSpan.isEmpty, aSpan.count <= 4, bSpan.count <= 4 else { continue }

            let rightPhrase = bSpan.map(\.clean).joined(separator: " ")
            if !aSpan.isEmpty {
                let wrongPhrase = aSpan.map(\.clean).joined(separator: " ")
                if wrongPhrase.lowercased() != rightPhrase.lowercased() || wrongPhrase != rightPhrase {
                    addPair(wrong: wrongPhrase, right: rightPhrase)
                    addTerm(rightPhrase)
                }
            } else if bSpan.count <= 2 && isInterestingTerm(rightPhrase) {
                // Pure insertion of a rare/proper/technical term
                addTerm(rightPhrase)
            }
        }

        return LearningResult(learnedTerms: learnedTerms, learnedPairs: learnedPairs)
    }

    /// Persists extracted terms and correction pairs into SQLite.
    @discardableResult
    public static func learnAndPersist(
        database: MeMeetDatabase,
        original: String,
        edited: String,
        appBundleId: String? = nil,
        source: TermSource = .autoEdit
    ) throws -> LearningResult {
        let result = analyzeEdit(original: original, edited: edited)
        for term in result.learnedTerms {
            try database.upsertTerm(phrase: term, appBundleId: appBundleId, source: source)
        }
        for pair in result.learnedPairs {
            try database.upsertCorrection(
                wrongText: pair.wrong,
                rightText: pair.right,
                appBundleId: appBundleId,
                autoApply: true
            )
        }
        return result
    }

    /// Applies saved correction pairs deterministically with Unicode word boundaries (longest match first).
    public static func applyCorrections(to text: String, pairs: [CorrectionPair]) -> AppliedCorrectionsOutput {
        guard !text.isEmpty, !pairs.isEmpty else {
            return AppliedCorrectionsOutput(text: text, appliedCount: 0)
        }

        let activePairs = pairs
            .filter { $0.autoApply && !$0.wrongText.isEmpty && $0.wrongText != $0.rightText }
            .sorted {
                if $0.wrongText.count != $1.wrongText.count {
                    return $0.wrongText.count > $1.wrongText.count
                }
                return $0.confirmCount > $1.confirmCount
            }

        var current = text
        var appliedCount = 0

        for pair in activePairs {
            let escaped = NSRegularExpression.escapedPattern(for: pair.wrongText)
            // Unicode-aware word boundaries that work identically for Cyrillic & Latin
            let pattern = "(?<![\\p{L}\\p{N}_])\(escaped)(?![\\p{L}\\p{N}_])"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                continue
            }

            let ns = current as NSString
            let matches = regex.matches(in: current, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }

            var mutable = current
            for match in matches.reversed() {
                guard let swiftRange = Range(match.range, in: mutable) else { continue }
                let matchedStr = String(mutable[swiftRange])
                // Don't re-replace if already identical
                if matchedStr == pair.rightText { continue }
                let replacement = matchCaseIfAppropriate(matched: matchedStr, target: pair.rightText)
                mutable.replaceSubrange(swiftRange, with: replacement)
                appliedCount += 1
            }
            current = mutable
        }

        return AppliedCorrectionsOutput(text: current, appliedCount: appliedCount)
    }

    /// Combines user dictionary terms (prioritizing current app) and salient tokens from Smart Context
    /// into a prioritized phrase list for `tinyasr_session_set_context_phrases`.
    public static func buildContextPhrases(
        terms: [DictionaryTerm],
        smartContext: SmartContextSnapshot?,
        maxPhrases: Int = 200
    ) -> [String] {
        var result: [String] = []
        var seen = Set<String>()

        func push(_ phrase: String) {
            let cleaned = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleaned.count >= 2, cleaned.count <= 64 else { return }
            let key = cleaned.lowercased()
            guard !seen.contains(key) else { return }
            seen.insert(key)
            result.append(cleaned)
        }

        // 1. Explicit user dictionary terms first (already ordered by app match + usage_count)
        for term in terms {
            if result.count >= maxPhrases { break }
            push(term.phrase)
        }

        // 2. Salient tokens from active window title & nearby text (CamelCase, Latin terms, Capitalized names)
        if let ctx = smartContext, !ctx.isEmpty, result.count < maxPhrases {
            let sources = [ctx.windowTitle, ctx.appName, ctx.nearbyText]
            for src in sources {
                for token in extractContextCandidates(from: src) {
                    if result.count >= maxPhrases { break }
                    push(token)
                }
            }
        }

        return result
    }

    // MARK: - Internal Helpers

    private struct WordToken {
        let clean: String
        let normalized: String
    }

    private static let trimCharset = CharacterSet.punctuationCharacters
        .union(.symbols)
        .subtracting(CharacterSet(charactersIn: "-'+#"))

    private static func tokenizeWords(_ text: String) -> [WordToken] {
        text.components(separatedBy: .whitespacesAndNewlines)
            .compactMap { raw -> WordToken? in
                let clean = raw.trimmingCharacters(in: trimCharset)
                guard !clean.isEmpty else { return nil }
                return WordToken(clean: clean, normalized: clean.lowercased())
            }
    }

    private static func computeLCSAnchors(a: [String], b: [String]) -> [(Int, Int)] {
        let n = a.count
        let m = b.count
        guard n > 0, m > 0 else { return [] }
        // Guard against huge documents
        guard n * m <= 250_000 else { return [] }

        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                if a[i] == b[j] {
                    dp[i][j] = dp[i + 1][j + 1] + 1
                } else {
                    dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }

        var anchors: [(Int, Int)] = []
        var i = 0, j = 0
        while i < n && j < m {
            if a[i] == b[j] {
                anchors.append((i, j))
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return anchors
    }

    private static func isInterestingTerm(_ word: String) -> Bool {
        guard word.count >= 2 else { return false }
        let hasUpper = word.contains { $0.isUppercase }
        let hasLatin = word.unicodeScalars.contains { ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122) }
        let hasDigit = word.contains { $0.isNumber }
        return hasUpper || hasLatin || hasDigit || word.count >= 6
    }

    private static func matchCaseIfAppropriate(matched: String, target: String) -> String {
        // If target already has intentional mixed casing / uppercase (e.g. "TinyASR", "Granola", "iOS"), preserve it verbatim.
        if target.contains(where: { $0.isUppercase }) {
            return target
        }
        // Otherwise, if matched started with uppercase (sentence start), capitalize target.
        if let first = matched.first, first.isUppercase, let tFirst = target.first {
            return String(tFirst).uppercased() + target.dropFirst()
        }
        return target
    }

    private static func extractContextCandidates(from text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let rawTokens = text.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "()[]{}<>\"'`,;:!?/|\\")))
        var candidates: [String] = []
        var seen = Set<String>()

        for raw in rawTokens {
            let token = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".-_"))
            guard token.count >= 3, token.count <= 40 else { continue }
            // Keep CamelCase, ALLCAPS acronyms, Latin identifiers, hyphenated terms, or Capitalized proper nouns
            let hasUpper = token.contains(where: \.isUppercase)
            let hasInternalUpper = token.dropFirst().contains(where: \.isUppercase)
            let hasLatin = token.unicodeScalars.contains { ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122) }
            let isLikelyURL = token.contains("http") || token.contains("www.")
            guard !isLikelyURL, (hasInternalUpper || hasUpper || hasLatin) else { continue }

            let key = token.lowercased()
            if !seen.contains(key) {
                seen.insert(key)
                candidates.append(token)
            }
        }
        return candidates
    }
}
