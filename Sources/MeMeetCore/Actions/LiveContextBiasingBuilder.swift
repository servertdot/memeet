import Foundation

/// Builds a prioritized, case-insensitively deduplicated phrase list for `tinyasr`
/// context biasing during Live Action Mode.
public enum LiveContextBiasingBuilder {

    /// Combines context phrases in strict priority order:
    /// 1. User dictionary terms + Smart Context phrases (`DiffLearningEngine.buildContextPhrases`)
    /// 2. Known speaker names
    /// 3. Apple Shortcuts names
    /// 4. Installed macOS app names (including base names stripped of parenthetical suffixes such as `"Spotify (old)"` -> `"Spotify"`)
    /// 5. Concise active-window UI labels (2...28 chars, stripped of punctuation noise)
    public static func buildPhrases(
        dictionaryTerms: [DictionaryTerm],
        smartContext: SmartContextSnapshot?,
        speakerNames: [String],
        shortcuts: [String],
        installedApps: [InstalledAppInfo],
        uiLabels: [String],
        maxPhrases: Int = 185
    ) -> [String] {
        guard maxPhrases > 0 else { return [] }

        var result: [String] = []
        result.reserveCapacity(min(maxPhrases, 256))
        var seen = Set<String>()

        func push(_ raw: String, minLength: Int = 2, maxLength: Int = 64) {
            guard result.count < maxPhrases else { return }
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleaned.count >= minLength, cleaned.count <= maxLength else { return }
            let key = cleaned.lowercased()
            guard seen.insert(key).inserted else { return }
            result.append(cleaned)
        }

        // 1. Dictionary terms + Smart Context salient phrases
        let basePhrases = DiffLearningEngine.buildContextPhrases(
            terms: dictionaryTerms,
            smartContext: smartContext,
            maxPhrases: maxPhrases
        )
        for phrase in basePhrases {
            if result.count >= maxPhrases { return result }
            push(phrase)
        }

        // 2. Speaker names
        for name in speakerNames {
            if result.count >= maxPhrases { return result }
            push(name)
        }

        // 3. Shortcuts
        for shortcut in shortcuts {
            if result.count >= maxPhrases { return result }
            push(shortcut)
        }

        // 4. Installed app names + base names before '('
        for app in installedApps {
            if result.count >= maxPhrases { return result }
            for variant in appNameVariants(for: app.name) {
                if result.count >= maxPhrases { return result }
                push(variant)
            }
        }

        // 5. Concise active-window UI labels (2...28 chars, stripped of punctuation noise)
        for label in uiLabels {
            if result.count >= maxPhrases { return result }
            if let cleaned = cleanUILabel(label) {
                push(cleaned, minLength: 2, maxLength: 28)
            }
        }

        return result
    }

    // MARK: - Helpers

    private static let baseNameTrimCharset = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "-–—.,:"))

    private static let uiEdgeNoiseCharset = CharacterSet.whitespacesAndNewlines
        .union(.punctuationCharacters)
        .union(.symbols)

    private static func appNameVariants(for rawName: String) -> [String] {
        var cleanName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanName.lowercased().hasSuffix(".app") {
            cleanName = String(cleanName.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !cleanName.isEmpty else { return [] }

        var variants: [String] = []
        if let parenIndex = cleanName.firstIndex(of: "(") {
            let base = cleanName[..<parenIndex].trimmingCharacters(in: baseNameTrimCharset)
            if base.count >= 2 {
                variants.append(base)
            }
        }
        variants.append(cleanName)
        return variants
    }

    private static func cleanUILabel(_ raw: String) -> String? {
        let collapsed = raw
            .replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "•", with: " ")
            .replacingOccurrences(of: "·", with: " ")
            .replacingOccurrences(of: "→", with: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: uiEdgeNoiseCharset)

        guard collapsed.count >= 2, collapsed.count <= 28 else { return nil }
        guard collapsed.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else {
            return nil
        }
        return collapsed
    }
}
