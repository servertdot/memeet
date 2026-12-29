import Foundation

/// Outcome of classifying a spoken utterance while a medium-risk confirmation card is active.
public enum LiveVoiceConfirmationDecision: Equatable, Sendable {
    case approve
    case reject
    case none
}

/// Deterministic RU + EN voice command classifier for Live Action Mode
/// (noise/filler filtering, hybrid voice confirmation, barge-in stop, and live exit phrases).
public enum LiveVoiceClassifier {

    // MARK: - Lexicons (all entries stored in normalized form)

    private static let fillerWords: Set<String> = [
        // Russian
        "эм", "ээ", "эээ", "мм", "ммм", "ну", "хм", "а", "о", "и", "у", "э", "м",
        // English
        "um", "uh", "uhh", "umm", "hmm", "hm", "ah", "er", "oh", "mhm"
    ]

    /// Base deduplicated forms of elongated filler sounds (e.g. "ээээ" -> "э", "hmmm" -> "hm").
    private static let elongatedFillerRoots: Set<String> = [
        "э", "м", "а", "о", "и", "у", "эм", "ну", "хм",
        "um", "uh", "hm", "ah", "er", "oh", "mhm"
    ]

    private static let politeWords: Set<String> = [
        "пожалуйста", "please"
    ]

    private static let negationTokens: Set<String> = [
        "не", "нет", "not", "no", "dont", "never"
    ]

    private static let approvePhrases: Set<String> = [
        // Russian
        "да", "давай", "выполняй", "выполни", "выполнить",
        "подтверждаю", "подтверди", "ок", "окей", "хорошо",
        "делай", "запускай", "поехали", "можно", "ага", "угу",
        // English
        "yes", "yeah", "yep", "confirm", "confirmed",
        "run", "run it", "run action", "do it", "execute",
        "proceed", "go ahead", "ok", "okay", "approve", "approved", "sure"
    ]

    private static let rejectPhrases: Set<String> = [
        // Russian
        "нет", "не надо", "отмена", "отмени", "отменяй", "отменить",
        "стоп", "хватит", "стой", "не выполняй", "не делай",
        "не запускай", "не подтверждаю", "забудь",
        // English
        "no", "nope", "cancel", "stop", "abort",
        "dont", "do not", "never mind", "nevermind", "decline", "reject"
    ]

    private static let bargeInStopPhrases: Set<String> = [
        // Russian
        "стоп", "отмена", "отмени", "отменяй", "отменить",
        "останови", "остановись", "остановить", "стой",
        "хватит", "прекрати", "прерви", "останови это", "отмени это",
        // English
        "stop", "cancel", "abort", "halt", "stop agent",
        "never mind", "nevermind", "stop it", "cancel it", "stop that", "cancel that"
    ]

    private static let releaseHoldPhrases: Set<String> = [
        // Russian
        "отпусти", "отпустить", "отпускай", "отпусти кнопку", "отпусти элемент",
        "отпусти мышку", "хватит держать", "перестань держать", "не держи", "брось",
        // English
        "release", "release it", "release button", "release mouse",
        "let go", "stop holding", "unhold"
    ]

    private static let explicitLiveExitPhrases: [[String]] = [
        // Russian
        ["выключи", "лайв"],
        ["выключи", "live"],
        ["отключи", "лайв"],
        ["отключи", "live"],
        ["выйти", "из", "лайв"],
        ["выйти", "из", "лайва"],
        ["выйти", "из", "live"],
        ["выйди", "из", "лайв"],
        ["выйди", "из", "лайва"],
        ["выйди", "из", "live"],
        ["закончи", "лайв"],
        ["закончи", "live"],
        ["заверши", "лайв"],
        ["заверши", "live"],
        ["стоп", "лайв"],
        ["стоп", "live"],
        ["хватит", "лайв"],
        ["хватит", "live"],
        ["закрой", "лайв"],
        ["закрой", "live"],
        ["выключи", "режим", "лайв"],
        ["выключи", "live", "режим"],
        ["выключи", "лайв", "режим"],
        ["отключи", "режим", "лайв"],
        ["отключи", "live", "режим"],
        ["отключи", "лайв", "режим"],
        ["перестань", "слушать"],
        // English
        ["stop", "live"],
        ["exit", "live"],
        ["turn", "off", "live"],
        ["disable", "live"],
        ["close", "live"],
        ["end", "live"],
        ["stop", "live", "mode"],
        ["exit", "live", "mode"],
        ["turn", "off", "live", "mode"],
        ["disable", "live", "mode"],
        ["close", "live", "mode"],
        ["end", "live", "mode"],
        ["stop", "listening"]
    ]

    private static let listeningExitWords: Set<String> = [
        // Russian
        "стоп", "выход", "выключись", "хватит", "пока",
        // English
        "stop", "exit", "quit", "goodbye", "bye"
    ]

    // MARK: - Public Classifiers

    /// Normalizes spoken text: lowercases, maps `ё` -> `е`, removes apostrophes inside contractions,
    /// strips punctuation/symbols, and collapses whitespace.
    public static func normalize(_ text: String) -> String {
        guard !text.isEmpty else { return "" }

        let lowered = text.lowercased().replacingOccurrences(of: "ё", with: "е")
        var cleaned = String()
        cleaned.reserveCapacity(lowered.count)

        var previousWasSpace = true
        for scalar in lowered.unicodeScalars {
            // Drop apostrophes without introducing spaces so "don't" -> "dont".
            if scalar == "'" || scalar == "\u{2019}" || scalar == "\u{2018}" {
                continue
            }
            if CharacterSet.alphanumerics.contains(scalar) {
                cleaned.unicodeScalars.append(scalar)
                previousWasSpace = false
            } else if !previousWasSpace {
                cleaned.append(" ")
                previousWasSpace = true
            }
        }

        if cleaned.last == " " {
            cleaned.removeLast()
        }
        return cleaned
    }

    /// Returns `true` for empty strings, < 2 non-whitespace alphanumeric chars, or pure RU/EN filler utterances.
    public static func isNoiseOrFiller(_ text: String) -> Bool {
        let normalized = normalize(text)
        if normalized.isEmpty {
            return true
        }

        let nonSpaceCount = normalized.reduce(into: 0) { count, ch in
            if ch != " " { count += 1 }
        }
        if nonSpaceCount < 2 {
            return true
        }

        let words = splitWords(normalized)
        guard !words.isEmpty else { return true }
        return words.allSatisfy(isFillerWord)
    }

    private static let optionIndexMap: [String: Int] = [
        // 1st option (index 0)
        "1": 0, "первый": 0, "первое": 0, "первая": 0, "первую": 0, "один": 0, "вариант 1": 0, "вариант один": 0, "номер один": 0,
        "first": 0, "one": 0, "option 1": 0, "option one": 0, "number one": 0,
        // 2nd option (index 1)
        "2": 1, "второй": 1, "второе": 1, "вторая": 1, "вторую": 1, "два": 1, "вариант 2": 1, "вариант два": 1, "номер два": 1,
        "second": 1, "two": 1, "option 2": 1, "option two": 1, "number two": 1,
        // 3rd option (index 2)
        "3": 2, "третий": 2, "третье": 2, "третья": 2, "третью": 2, "три": 2, "вариант 3": 2, "вариант три": 2, "номер три": 2,
        "third": 2, "three": 2, "option 3": 2, "option three": 2, "number three": 2,
        // 4th option (index 3)
        "4": 3, "четвертый": 3, "четвертое": 3, "четвертая": 3, "четвертую": 3, "четыре": 3, "вариант 4": 3, "вариант четыре": 3, "номер четыре": 3,
        "fourth": 3, "four": 3, "option 4": 3, "option four": 3, "number four": 3
    ]

    private static let optionLeadWords: Set<String> = [
        "вариант", "номер", "выбери", "выбрать", "открой", "открыть",
        "нажми", "нажать", "кликни", "давай", "ну", "включи", "запусти",
        "переключи", "переключись", "пункт",
        "option", "number", "pick", "choose", "open", "select", "click", "run", "use", "the"
    ]

    /// Recognizes spoken option selection (RU + EN, e.g. "второй", "second", "вариант 2", or a
    /// distinguishing word from candidate titles like "олд" / "nightly" / "любимые") when a confirmation
    /// card presents multiple partial-match candidates. Returns a 0-based index in `0..<optionCount`.
    public static func classifyConfirmationOption(
        _ text: String,
        optionCount: Int,
        candidateTitles: [String] = []
    ) -> Int? {
        guard optionCount > 1 else { return nil }
        let normalized = normalize(text)
        guard !normalized.isEmpty else { return nil }

        let words = splitWords(normalized)
        guard !words.isEmpty, words.count <= 4 else { return nil }
        if words.contains(where: { negationTokens.contains($0) }) {
            return nil
        }

        let trimmedWords = stripTrailingPoliteWords(words)
        let trimmedJoined = trimmedWords.joined(separator: " ")

        if let idx = optionIndexMap[normalized], idx < optionCount {
            return idx
        }
        if let idx = optionIndexMap[trimmedJoined], idx < optionCount {
            return idx
        }
        if trimmedWords.count >= 2 {
            let tailBigram = "\(trimmedWords[trimmedWords.count - 2]) \(trimmedWords[trimmedWords.count - 1])"
            if let idx = optionIndexMap[tailBigram], idx < optionCount {
                return idx
            }
        }
        if let last = trimmedWords.last, let idx = optionIndexMap[last], idx < optionCount {
            // Only accept trailing single-word match when preceding words are filler/lead-in words
            let leadWords = trimmedWords.dropLast()
            if leadWords.allSatisfy({ optionLeadWords.contains($0) || isFillerWord($0) }) {
                return idx
            }
        }

        // Candidate title matching by distinguishing word/substring when no ordinal matched.
        let usableCount = min(optionCount, candidateTitles.count)
        guard usableCount > 1 else { return nil }
        guard !isNoiseOrFiller(trimmedJoined) else { return nil }

        let usableTitles = Array(candidateTitles.prefix(usableCount))

        // First score the full (polite-stripped) utterance; if nothing matches, strip leading
        // filler/verb words (e.g. "открой олд" -> "олд", "pick nightly" -> "nightly") and retry.
        if let matchedIndex = matchCandidateTitle(query: trimmedJoined, candidateTitles: usableTitles) {
            return matchedIndex
        }

        let strippedLeadWords = stripLeadingOptionWords(trimmedWords)
        if !strippedLeadWords.isEmpty && strippedLeadWords != trimmedWords {
            let strippedQuery = strippedLeadWords.joined(separator: " ")
            if !isNoiseOrFiller(strippedQuery) {
                return matchCandidateTitle(query: strippedQuery, candidateTitles: usableTitles)
            }
        }

        return nil
    }

    private static func stripLeadingOptionWords(_ words: [String]) -> [String] {
        var idx = 0
        while idx < words.count && (optionLeadWords.contains(words[idx]) || isFillerWord(words[idx])) {
            idx += 1
        }
        return idx < words.count ? Array(words[idx...]) : []
    }

    private static func matchCandidateTitle(
        query: String,
        candidateTitles: [String]
    ) -> Int? {
        let variants = PartialMatchResolver.queryVariants(for: query, includeUISynonyms: true)
        guard !variants.isEmpty else { return nil }

        var scored: [(index: Int, tier: PartialMatchTier, score: Double)] = []
        scored.reserveCapacity(candidateTitles.count)

        for (index, title) in candidateTitles.enumerated() {
            if let match = PartialMatchResolver.scoreMatch(queryVariants: variants, target: title) {
                scored.append((index: index, tier: match.tier, score: match.score))
            }
        }

        guard !scored.isEmpty else { return nil }

        scored.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
            if abs(lhs.score - rhs.score) > 0.0001 { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }

        let best = scored[0]
        guard best.score >= 0.72 else { return nil }

        if scored.count == 1 {
            return best.index
        }

        let second = scored[1]
        if best.tier > second.tier || (best.score - second.score) >= 0.08 {
            return best.index
        }

        return nil
    }

    /// Classifies a spoken confirmation/rejection while a medium-risk confirmation card is shown.
    /// Rejects are always checked before approvals so phrases like "не выполняй" or "do not run"
    /// never accidentally approve. Unrelated ambient sentences (> 4 words or non-matching) return `.none`.
    public static func classifyConfirmation(_ text: String) -> LiveVoiceConfirmationDecision {
        let normalized = normalize(text)
        guard !normalized.isEmpty else { return .none }

        let words = splitWords(normalized)
        guard !words.isEmpty, words.count <= 4 else { return .none }

        let trimmedWords = stripTrailingPoliteWords(words)
        let trimmedJoined = trimmedWords.joined(separator: " ")

        // 1. Exact full-utterance reject match (highest priority).
        if rejectPhrases.contains(normalized) || rejectPhrases.contains(trimmedJoined) {
            return .reject
        }

        // 2. Multi-word reject / negation check BEFORE any approval check.
        if containsAnyPhrase(rejectPhrases, in: trimmedWords) {
            return .reject
        }
        if containsNegatedApproval(in: trimmedWords) {
            return .reject
        }

        // Never approve if a standalone negation word appears anywhere in the utterance.
        if words.contains(where: { negationTokens.contains($0) }) {
            return .none
        }

        // 3. Exact full-utterance approve match.
        if approvePhrases.contains(normalized) || approvePhrases.contains(trimmedJoined) {
            return .approve
        }

        // 4. Short trailing match (e.g. "да выполняй", "yes confirm", "ok go ahead", "ну да").
        if matchesTrailingPhrase(approvePhrases, in: trimmedWords) {
            return .approve
        }

        // 5. All tokens are approve/filler/polite words with at least one approve token (e.g. "да ну").
        let nonFillerNonPolite = trimmedWords.filter { !isFillerWord($0) && !politeWords.contains($0) }
        if !nonFillerNonPolite.isEmpty && nonFillerNonPolite.allSatisfy({ approvePhrases.contains($0) }) {
            return .approve
        }

        return .none
    }

    /// Returns `true` if the spoken utterance is a RU/EN barge-in stop/cancel command during `.processing` or `.acting`.
    public static func isBargeInStop(_ text: String) -> Bool {
        let normalized = normalize(text)
        guard !normalized.isEmpty else { return false }

        let words = splitWords(normalized)
        guard !words.isEmpty, words.count <= 4 else { return false }

        // Guard against negated stop phrases like "не останавливай" / "don't stop".
        if isNegatedStop(words) {
            return false
        }

        let trimmedWords = stripTrailingPoliteWords(words)
        let trimmedJoined = trimmedWords.joined(separator: " ")

        if bargeInStopPhrases.contains(normalized) || bargeInStopPhrases.contains(trimmedJoined) {
            return true
        }

        if matchesTrailingPhrase(bargeInStopPhrases, in: trimmedWords) {
            return true
        }

        return false
    }

    /// Returns `true` if the spoken utterance asks to release a currently held UI element in Live Action Mode.
    public static func isReleaseHold(_ text: String) -> Bool {
        let normalized = normalize(text)
        guard !normalized.isEmpty else { return false }

        let words = splitWords(normalized)
        guard !words.isEmpty, words.count <= 4 else { return false }

        // Guard against negated release phrases ("не отпускай", "don't release", "do not let go")
        // while still allowing the explicit Russian release phrase "не держи".
        if normalized != "не держи" && isNegatedStop(words) {
            return false
        }

        let trimmedWords = stripTrailingPoliteWords(words)
        let trimmedJoined = trimmedWords.joined(separator: " ")

        if releaseHoldPhrases.contains(normalized) || releaseHoldPhrases.contains(trimmedJoined) {
            return true
        }

        if matchesTrailingPhrase(releaseHoldPhrases, in: trimmedWords) {
            return true
        }

        return false
    }

    /// Returns `true` if the spoken utterance explicitly requests exiting Live Action Mode from any active phase.
    public static func isExplicitLiveExit(_ text: String) -> Bool {
        let normalized = normalize(text)
        guard !normalized.isEmpty else { return false }

        let words = splitWords(normalized)
        guard !words.isEmpty, words.count <= 6 else { return false }

        for phrase in explicitLiveExitPhrases {
            if containsTokenSequence(phrase, in: words) {
                return true
            }
        }
        return false
    }

    /// Returns `true` if the finalized `.listening` utterance should exit Live Action Mode
    /// (either an explicit live exit phrase OR a concise listening-only exit word like "стоп" / "exit").
    public static func isListeningExit(_ text: String) -> Bool {
        if isExplicitLiveExit(text) {
            return true
        }

        let normalized = normalize(text)
        guard !normalized.isEmpty else { return false }

        let words = splitWords(normalized)
        let trimmedWords = stripTrailingPoliteWords(words)
        if trimmedWords.count == 1, let only = trimmedWords.first {
            return listeningExitWords.contains(only)
        }
        if trimmedWords == ["bye", "bye"] || trimmedWords == ["до", "свидания"] || trimmedWords == ["пока", "пока"] {
            return true
        }
        return false
    }

    // MARK: - Internal Helpers

    fileprivate static func containsNegation(_ text: String) -> Bool {
        let words = splitWords(normalize(text))
        return words.contains(where: { negationTokens.contains($0) })
    }

    private static func splitWords(_ normalized: String) -> [String] {
        normalized.split(separator: " ").map(String.init)
    }

    private static func stripTrailingPoliteWords(_ words: [String]) -> [String] {
        var result = words
        while result.count > 1, let last = result.last, politeWords.contains(last) {
            result.removeLast()
        }
        return result
    }

    private static func isFillerWord(_ word: String) -> Bool {
        if fillerWords.contains(word) {
            return true
        }
        let collapsed = collapseConsecutiveCharacters(word)
        return elongatedFillerRoots.contains(collapsed)
    }

    private static func collapseConsecutiveCharacters(_ word: String) -> String {
        var out = String()
        out.reserveCapacity(word.count)
        var last: Character?
        for ch in word {
            if ch != last {
                out.append(ch)
                last = ch
            }
        }
        return out
    }

    private static func containsAnyPhrase(_ phrases: Set<String>, in words: [String]) -> Bool {
        for i in words.indices {
            if phrases.contains(words[i]) {
                return true
            }
            if i + 1 < words.count {
                let bigram = "\(words[i]) \(words[i + 1])"
                if phrases.contains(bigram) {
                    return true
                }
            }
        }
        return false
    }

    private static func matchesTrailingPhrase(_ phrases: Set<String>, in words: [String]) -> Bool {
        guard !words.isEmpty else { return false }
        if words.count >= 2 {
            let trailingBigram = "\(words[words.count - 2]) \(words[words.count - 1])"
            if phrases.contains(trailingBigram) {
                return true
            }
        }
        if let last = words.last, phrases.contains(last) {
            return true
        }
        return false
    }

    private static func containsNegatedApproval(in words: [String]) -> Bool {
        for i in words.indices {
            guard negationTokens.contains(words[i]) else { continue }
            let remainingStart = i + 1
            if remainingStart < words.count {
                let tail = Array(words[remainingStart...])
                if containsAnyPhrase(approvePhrases, in: tail) {
                    return true
                }
            }
        }
        return false
    }

    private static func isNegatedStop(_ words: [String]) -> Bool {
        guard let first = words.first else { return false }
        if first == "не" || first == "dont" {
            return true
        }
        if words.count >= 2 && first == "do" && words[1] == "not" {
            return true
        }
        return false
    }

    private static func containsTokenSequence(_ sequence: [String], in words: [String]) -> Bool {
        guard !sequence.isEmpty, words.count >= sequence.count else { return false }
        let maxStart = words.count - sequence.count
        for start in 0...maxStart {
            var matched = true
            for offset in 0..<sequence.count {
                if words[start + offset] != sequence[offset] {
                    matched = false
                    break
                }
            }
            if matched {
                return true
            }
        }
        return false
    }
}

// MARK: - Controller Events

/// Events emitted by `LiveActionController` to drive ASR resets, command dispatch,
/// hybrid confirmation resolution, barge-in cancellation, history updates, and HUD state.
public enum LiveActionControllerEvent: Equatable, Sendable {
    case phaseChanged(LiveActionPhase)
    case dispatchCommand(String)
    case confirmationResolved(approved: Bool, viaVoice: Bool)
    case confirmationOptionSelected(index: Int, viaVoice: Bool)
    case bargeInCancelled
    case releaseHeldUI(label: String, viaVoice: Bool, timedOut: Bool)
    case resetASRSession
    case historyUpdated([LiveActionHistoryEntry])
    case stopped(reason: LiveActionStopReason)
}

// MARK: - LiveActionController

/// Thread-safe, deterministic state machine coordinating Live Action Mode.
/// Uses an injectable monotonic clock and event sink so both production `AppState`
/// and deterministic scenario unit tests execute the exact same logic.
public final class LiveActionController: @unchecked Sendable {

    public struct Configuration: Equatable, Sendable {
        public var silenceFallbackSeconds: TimeInterval
        public var inactivityTimeoutSeconds: TimeInterval
        public var postTransitionCooldownSeconds: TimeInterval
        public var maxHistoryEntries: Int
        public var eouProbabilityThreshold: Double
        public var maxHoldDurationSeconds: TimeInterval

        public init(
            silenceFallbackSeconds: TimeInterval = 1.1,
            inactivityTimeoutSeconds: TimeInterval = 240.0,
            postTransitionCooldownSeconds: TimeInterval = 0.45,
            maxHistoryEntries: Int = 5,
            eouProbabilityThreshold: Double = 0.5,
            maxHoldDurationSeconds: TimeInterval = 30.0
        ) {
            self.silenceFallbackSeconds = silenceFallbackSeconds
            self.inactivityTimeoutSeconds = inactivityTimeoutSeconds
            self.postTransitionCooldownSeconds = postTransitionCooldownSeconds
            self.maxHistoryEntries = max(1, maxHistoryEntries)
            self.eouProbabilityThreshold = eouProbabilityThreshold
            self.maxHoldDurationSeconds = max(0, maxHoldDurationSeconds)
        }
    }

    private static let timeEpsilon: TimeInterval = 1e-9

    private let lock = NSLock()
    private let now: @Sendable () -> TimeInterval
    private let onEvent: @Sendable (LiveActionControllerEvent) -> Void

    private var _configuration: Configuration
    private var _phase: LiveActionPhase = .inactive
    private var _history: [LiveActionHistoryEntry] = []

    private var _lastTranscriptText: String = ""
    private var _lastSpeechActivityTime: TimeInterval?
    private var _lastInactivityResetTime: TimeInterval = 0
    private var _postTransitionCooldownUntil: TimeInterval = 0
    private var _holdStartedAt: TimeInterval?

    public init(
        configuration: Configuration = Configuration(),
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        onEvent: @escaping @Sendable (LiveActionControllerEvent) -> Void = { _ in }
    ) {
        self._configuration = configuration
        self.now = now
        self.onEvent = onEvent
    }

    // MARK: - Thread-Safe State Getters

    public var phase: LiveActionPhase {
        lock.lock()
        defer { lock.unlock() }
        return _phase
    }

    public var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _phase.isActive
    }

    public var history: [LiveActionHistoryEntry] {
        lock.lock()
        defer { lock.unlock() }
        return _history
    }

    public var pendingPlan: VoiceActionPlan? {
        lock.lock()
        defer { lock.unlock() }
        if case .awaitingConfirmation(let plan) = _phase {
            return plan
        }
        return nil
    }

    public var configuration: Configuration {
        lock.lock()
        defer { lock.unlock() }
        return _configuration
    }

    // MARK: - Lifecycle & Configuration

    /// Starts a new Live Action Mode session, clearing history and resetting timers.
    public func start() {
        let events: [LiveActionControllerEvent] = withLock {
            let currentTime = now()
            _phase = .listening
            _history = []
            _lastTranscriptText = ""
            _lastSpeechActivityTime = nil
            _lastInactivityResetTime = currentTime
            _postTransitionCooldownUntil = 0
            _holdStartedAt = nil
            return [.phaseChanged(.listening), .resetASRSession]
        }
        emit(events)
    }

    /// Stops Live Action Mode if currently active.
    public func stop(reason: LiveActionStopReason) {
        let events: [LiveActionControllerEvent] = withLock {
            var out: [LiveActionControllerEvent] = []
            stopLocked(reason: reason, events: &out)
            return out
        }
        emit(events)
    }

    /// Updates controller configuration dynamically (e.g. inactivity timeout changed in Settings).
    public func updateConfiguration(_ configuration: Configuration) {
        let events: [LiveActionControllerEvent] = withLock {
            let previousTimeout = _configuration.inactivityTimeoutSeconds
            _configuration = configuration

            // If inactivity timeout was just enabled while active, start counting from now.
            if previousTimeout <= 0 && configuration.inactivityTimeoutSeconds > 0 && _phase.isActive {
                _lastInactivityResetTime = now()
            }

            if _history.count > configuration.maxHistoryEntries {
                _history.removeFirst(_history.count - configuration.maxHistoryEntries)
                return [.historyUpdated(_history)]
            }
            return []
        }
        emit(events)
    }

    // MARK: - Streaming Transcript & Timer Handling

    /// Processes a streaming `TranscriptUpdate` from `TinyASRSession` across all active phases.
    public func handleTranscriptUpdate(_ update: TranscriptUpdate) {
        let events: [LiveActionControllerEvent] = withLock {
            guard _phase.isActive else { return [] }

            let currentTime = now()
            guard currentTime + Self.timeEpsilon >= _postTransitionCooldownUntil else {
                return []
            }

            let fullTrimmed = update.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
            let partialTrimmed = update.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
            let committedTrimmed = update.committedText.trimmingCharacters(in: .whitespacesAndNewlines)
            let primaryText = !fullTrimmed.isEmpty
                ? fullTrimmed
                : (!partialTrimmed.isEmpty ? partialTrimmed : committedTrimmed)

            var out: [LiveActionControllerEvent] = []

            // Explicit exit phrases work in ANY active phase.
            if (!fullTrimmed.isEmpty && LiveVoiceClassifier.isExplicitLiveExit(fullTrimmed)) ||
                (!partialTrimmed.isEmpty && LiveVoiceClassifier.isExplicitLiveExit(partialTrimmed)) {
                stopLocked(reason: .voiceCommand, events: &out)
                return out
            }

            switch _phase {
            case .inactive:
                return []

            case .awaitingConfirmation(let plan):
                if !primaryText.isEmpty {
                    _lastInactivityResetTime = currentTime
                }

                let decision = resolveConfirmationDecision(
                    fullTrimmed: fullTrimmed,
                    partialTrimmed: partialTrimmed,
                    committedTrimmed: committedTrimmed
                )
                switch decision {
                case .approve:
                    let commandLabel = plan.commandText.isEmpty ? plan.summary : plan.commandText
                    _phase = .processing(command: commandLabel)
                    _lastTranscriptText = ""
                    _lastSpeechActivityTime = nil
                    _lastInactivityResetTime = currentTime
                    _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds
                    out.append(.confirmationResolved(approved: true, viaVoice: true))
                    out.append(.resetASRSession)
                    out.append(.phaseChanged(_phase))

                case .reject:
                    _phase = .listening
                    _lastTranscriptText = ""
                    _lastSpeechActivityTime = nil
                    _lastInactivityResetTime = currentTime
                    _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds
                    out.append(.confirmationResolved(approved: false, viaVoice: true))
                    out.append(.resetASRSession)
                    out.append(.phaseChanged(.listening))

                case .none:
                    let candidateTitles = plan.partialMatch?.alternatives.map(\.title) ?? []
                    let optionCount = candidateTitles.count
                    if optionCount > 1 {
                        let chosenIndex = LiveVoiceClassifier.classifyConfirmationOption(
                            fullTrimmed,
                            optionCount: optionCount,
                            candidateTitles: candidateTitles
                        ) ?? (!partialTrimmed.isEmpty && !LiveVoiceClassifier.containsNegation(fullTrimmed)
                            ? LiveVoiceClassifier.classifyConfirmationOption(
                                partialTrimmed,
                                optionCount: optionCount,
                                candidateTitles: candidateTitles
                            )
                            : nil) ?? (fullTrimmed.isEmpty && !committedTrimmed.isEmpty
                            ? LiveVoiceClassifier.classifyConfirmationOption(
                                committedTrimmed,
                                optionCount: optionCount,
                                candidateTitles: candidateTitles
                            )
                            : nil)
                        if let idx = chosenIndex {
                            let chosenTitle = plan.partialMatch?.alternatives[idx].summary ?? plan.summary
                            _phase = .processing(command: chosenTitle)
                            _lastTranscriptText = ""
                            _lastSpeechActivityTime = nil
                            _lastInactivityResetTime = currentTime
                            _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds
                            out.append(.confirmationOptionSelected(index: idx, viaVoice: true))
                            out.append(.resetASRSession)
                            out.append(.phaseChanged(_phase))
                        }
                    }
                }

            case .processing, .acting:
                if !primaryText.isEmpty {
                    _lastInactivityResetTime = currentTime
                }

                let fullBargeIn = !fullTrimmed.isEmpty && LiveVoiceClassifier.isBargeInStop(fullTrimmed)
                let partialBargeIn = !fullBargeIn
                    && !partialTrimmed.isEmpty
                    && !LiveVoiceClassifier.containsNegation(fullTrimmed)
                    && LiveVoiceClassifier.isBargeInStop(partialTrimmed)

                if fullBargeIn || partialBargeIn {
                    _phase = .listening
                    _lastTranscriptText = ""
                    _lastSpeechActivityTime = nil
                    _lastInactivityResetTime = currentTime
                    _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds
                    out.append(.bargeInCancelled)
                    out.append(.resetASRSession)
                    out.append(.phaseChanged(.listening))
                }

            case .holding(let label):
                if !primaryText.isEmpty {
                    _lastInactivityResetTime = currentTime
                }

                let fullRelease = !fullTrimmed.isEmpty && (
                    LiveVoiceClassifier.isReleaseHold(fullTrimmed)
                        || LiveVoiceClassifier.isBargeInStop(fullTrimmed)
                )
                let partialRelease = !fullRelease
                    && !partialTrimmed.isEmpty
                    && !LiveVoiceClassifier.containsNegation(fullTrimmed)
                    && (LiveVoiceClassifier.isReleaseHold(partialTrimmed)
                        || LiveVoiceClassifier.isBargeInStop(partialTrimmed))

                if fullRelease || partialRelease {
                    _phase = .listening
                    _holdStartedAt = nil
                    _lastTranscriptText = ""
                    _lastSpeechActivityTime = nil
                    _lastInactivityResetTime = currentTime
                    _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds
                    out.append(.releaseHeldUI(label: label, viaVoice: true, timedOut: false))
                    out.append(.resetASRSession)
                    out.append(.phaseChanged(.listening))
                }

            case .listening:
                if !primaryText.isEmpty {
                    _lastInactivityResetTime = currentTime
                    if primaryText != _lastTranscriptText {
                        _lastTranscriptText = primaryText
                        _lastSpeechActivityTime = currentTime
                    }
                }

                if let eou = update.eouEvent, eou.probability > _configuration.eouProbabilityThreshold {
                    let candidate = !primaryText.isEmpty ? primaryText : _lastTranscriptText
                    if !candidate.isEmpty {
                        finalizeUtteranceLocked(candidate, at: currentTime, events: &out)
                    }
                }
            }

            return out
        }
        emit(events)
    }

    /// Periodic timer hook checking silence-fallback utterance finalization, inactivity auto-stop,
    /// and safety auto-release timeout for stateful UI holds.
    public func tick() {
        let events: [LiveActionControllerEvent] = withLock {
            let currentTime = now()
            var out: [LiveActionControllerEvent] = []

            switch _phase {
            case .listening:
                if !_lastTranscriptText.isEmpty, let lastSpeech = _lastSpeechActivityTime {
                    if currentTime - lastSpeech + Self.timeEpsilon >= _configuration.silenceFallbackSeconds {
                        finalizeUtteranceLocked(_lastTranscriptText, at: currentTime, events: &out)
                    }
                } else if _configuration.inactivityTimeoutSeconds > 0 {
                    if currentTime - _lastInactivityResetTime + Self.timeEpsilon >= _configuration.inactivityTimeoutSeconds {
                        stopLocked(reason: .inactivityTimeout, events: &out)
                    }
                }

            case .holding(let label):
                if _configuration.maxHoldDurationSeconds > 0,
                   let startedAt = _holdStartedAt,
                   currentTime - startedAt + Self.timeEpsilon >= _configuration.maxHoldDurationSeconds {
                    _phase = .listening
                    _holdStartedAt = nil
                    _lastTranscriptText = ""
                    _lastSpeechActivityTime = nil
                    _lastInactivityResetTime = currentTime
                    _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds
                    out.append(.releaseHeldUI(label: label, viaVoice: false, timedOut: true))
                    out.append(.resetASRSession)
                    out.append(.phaseChanged(.listening))
                }

            case .inactive, .processing, .acting, .awaitingConfirmation:
                break
            }

            return out
        }
        emit(events)
    }

    /// Finalizes a spoken utterance while in `.listening` (called by EOU, silence fallback, or explicit flush).
    public func finalizeUtterance(_ rawText: String) {
        let events: [LiveActionControllerEvent] = withLock {
            guard _phase.isActive else { return [] }
            var out: [LiveActionControllerEvent] = []
            finalizeUtteranceLocked(rawText, at: now(), events: &out)
            return out
        }
        emit(events)
    }

    // MARK: - Execution & Confirmation Transitions

    public func beginProcessing(command: String) {
        let events: [LiveActionControllerEvent] = withLock {
            guard _phase.isActive else { return [] }
            let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
            let nextPhase = LiveActionPhase.processing(command: trimmed)
            _lastTranscriptText = ""
            _lastSpeechActivityTime = nil
            _lastInactivityResetTime = now()
            guard _phase != nextPhase else { return [] }
            _phase = nextPhase
            return [.phaseChanged(nextPhase)]
        }
        emit(events)
    }

    public func beginActing(summary: String, step: Int? = nil, maxSteps: Int? = nil) {
        let events: [LiveActionControllerEvent] = withLock {
            guard _phase.isActive else { return [] }
            let nextPhase = LiveActionPhase.acting(summary: summary, step: step, maxSteps: maxSteps)
            _lastInactivityResetTime = now()
            guard _phase != nextPhase else { return [] }
            _phase = nextPhase
            return [.phaseChanged(nextPhase)]
        }
        emit(events)
    }

    /// Enters `.holding(label:)` phase while a UI element is held down in Live Action Mode.
    /// Resets the ASR session immediately so the user can say `"отпусти"` / `"release"` at any moment.
    public func beginHolding(label: String) {
        let events: [LiveActionControllerEvent] = withLock {
            guard _phase.isActive else { return [] }
            let currentTime = now()
            let nextPhase = LiveActionPhase.holding(label: label)
            _phase = nextPhase
            _holdStartedAt = currentTime
            _lastTranscriptText = ""
            _lastSpeechActivityTime = nil
            _lastInactivityResetTime = currentTime
            _postTransitionCooldownUntil = currentTime + min(0.25, _configuration.postTransitionCooldownSeconds)
            return [.resetASRSession, .phaseChanged(nextPhase)]
        }
        emit(events)
    }

    /// Releases an active UI hold triggered via a UI button (HUD Release button).
    public func releaseHoldFromUI() {
        let events: [LiveActionControllerEvent] = withLock {
            guard case .holding(let label) = _phase else { return [] }
            let currentTime = now()
            _phase = .listening
            _holdStartedAt = nil
            _lastTranscriptText = ""
            _lastSpeechActivityTime = nil
            _lastInactivityResetTime = currentTime
            _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds
            return [
                .releaseHeldUI(label: label, viaVoice: false, timedOut: false),
                .resetASRSession,
                .phaseChanged(.listening)
            ]
        }
        emit(events)
    }

    public func enterConfirmation(plan: VoiceActionPlan) {
        let events: [LiveActionControllerEvent] = withLock {
            guard _phase.isActive else { return [] }
            let currentTime = now()
            let nextPhase = LiveActionPhase.awaitingConfirmation(plan: plan)
            _phase = nextPhase
            _lastTranscriptText = ""
            _lastSpeechActivityTime = nil
            _lastInactivityResetTime = currentTime
            // Brief guard so words spoken right before the card appeared are not misread as confirmation.
            _postTransitionCooldownUntil = currentTime + min(0.25, _configuration.postTransitionCooldownSeconds)
            return [.resetASRSession, .phaseChanged(nextPhase)]
        }
        emit(events)
    }

    public func resolveConfirmationFromUI(approved: Bool) {
        let events: [LiveActionControllerEvent] = withLock {
            guard case .awaitingConfirmation(let plan) = _phase else { return [] }
            let currentTime = now()
            _lastTranscriptText = ""
            _lastSpeechActivityTime = nil
            _lastInactivityResetTime = currentTime
            _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds

            if approved {
                _phase = .acting(summary: plan.summary, step: nil, maxSteps: nil)
            } else {
                _phase = .listening
            }

            return [
                .confirmationResolved(approved: approved, viaVoice: false),
                .resetASRSession,
                .phaseChanged(_phase)
            ]
        }
        emit(events)
    }

    public func selectConfirmationOptionFromUI(index: Int) {
        let events: [LiveActionControllerEvent] = withLock {
            guard case .awaitingConfirmation(let plan) = _phase else { return [] }
            let alternatives = plan.partialMatch?.alternatives ?? []
            guard alternatives.indices.contains(index) else { return [] }
            let currentTime = now()
            _lastTranscriptText = ""
            _lastSpeechActivityTime = nil
            _lastInactivityResetTime = currentTime
            _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds
            _phase = .acting(summary: alternatives[index].summary, step: nil, maxSteps: nil)
            return [
                .confirmationOptionSelected(index: index, viaVoice: false),
                .resetASRSession,
                .phaseChanged(_phase)
            ]
        }
        emit(events)
    }

    public func completeCommand(
        command: String,
        tool: String,
        summary: String,
        outcome: String,
        succeeded: Bool
    ) {
        let events: [LiveActionControllerEvent] = withLock {
            var out: [LiveActionControllerEvent] = []
            let entry = LiveActionHistoryEntry(
                command: command,
                tool: tool,
                summary: summary,
                outcome: outcome,
                succeeded: succeeded
            )
            _history.append(entry)
            if _history.count > _configuration.maxHistoryEntries {
                _history.removeFirst(_history.count - _configuration.maxHistoryEntries)
            }
            out.append(.historyUpdated(_history))

            if _phase.isActive {
                let currentTime = now()
                _phase = .listening
                _lastTranscriptText = ""
                _lastSpeechActivityTime = nil
                _lastInactivityResetTime = currentTime
                _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds
                out.append(.resetASRSession)
                out.append(.phaseChanged(.listening))
            }
            return out
        }
        emit(events)
    }

    public func returnToListening() {
        let events: [LiveActionControllerEvent] = withLock {
            guard _phase.isActive else { return [] }
            let currentTime = now()
            _phase = .listening
            _lastTranscriptText = ""
            _lastSpeechActivityTime = nil
            _lastInactivityResetTime = currentTime
            _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds
            return [.resetASRSession, .phaseChanged(.listening)]
        }
        emit(events)
    }

    /// Handles smart Escape key behavior while Live Action Mode is active:
    /// - `.processing` / `.acting` -> barge-in cancel and return to `.listening`
    /// - `.awaitingConfirmation` -> reject confirmation and return to `.listening`
    /// - `.listening` -> stop Live Action Mode with `.userHotkey`
    /// - `.inactive` -> returns `false` (not handled)
    public func handleEscapeKey() -> Bool {
        let result: (handled: Bool, events: [LiveActionControllerEvent]) = withLock {
            var out: [LiveActionControllerEvent] = []
            let currentTime = now()

            switch _phase {
            case .inactive:
                return (false, [])

            case .processing, .acting:
                _phase = .listening
                _lastTranscriptText = ""
                _lastSpeechActivityTime = nil
                _lastInactivityResetTime = currentTime
                _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds
                out.append(.bargeInCancelled)
                out.append(.resetASRSession)
                out.append(.phaseChanged(.listening))
                return (true, out)

            case .holding(let label):
                _phase = .listening
                _holdStartedAt = nil
                _lastTranscriptText = ""
                _lastSpeechActivityTime = nil
                _lastInactivityResetTime = currentTime
                _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds
                out.append(.releaseHeldUI(label: label, viaVoice: false, timedOut: false))
                out.append(.resetASRSession)
                out.append(.phaseChanged(.listening))
                return (true, out)

            case .awaitingConfirmation:
                _phase = .listening
                _lastTranscriptText = ""
                _lastSpeechActivityTime = nil
                _lastInactivityResetTime = currentTime
                _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds
                out.append(.confirmationResolved(approved: false, viaVoice: false))
                out.append(.resetASRSession)
                out.append(.phaseChanged(.listening))
                return (true, out)

            case .listening:
                stopLocked(reason: .userHotkey, events: &out)
                return (true, out)
            }
        }
        emit(result.events)
        return result.handled
    }

    // MARK: - Private Locked Helpers

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func emit(_ events: [LiveActionControllerEvent]) {
        for event in events {
            onEvent(event)
        }
    }

    private func stopLocked(reason: LiveActionStopReason, events: inout [LiveActionControllerEvent]) {
        guard _phase.isActive else { return }
        if case .holding(let label) = _phase {
            events.append(.releaseHeldUI(label: label, viaVoice: reason == .voiceCommand, timedOut: false))
        }
        _phase = .inactive
        _holdStartedAt = nil
        _lastTranscriptText = ""
        _lastSpeechActivityTime = nil
        _postTransitionCooldownUntil = 0
        events.append(.phaseChanged(.inactive))
        events.append(.stopped(reason: reason))
    }

    private func finalizeUtteranceLocked(
        _ rawText: String,
        at currentTime: TimeInterval,
        events: inout [LiveActionControllerEvent]
    ) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        _lastTranscriptText = ""
        _lastSpeechActivityTime = nil
        _lastInactivityResetTime = currentTime
        _postTransitionCooldownUntil = currentTime + _configuration.postTransitionCooldownSeconds

        events.append(.resetASRSession)

        if LiveVoiceClassifier.isListeningExit(trimmed) {
            stopLocked(reason: .voiceCommand, events: &events)
            return
        }

        if LiveVoiceClassifier.isNoiseOrFiller(trimmed) {
            return
        }

        _phase = .processing(command: trimmed)
        events.append(.phaseChanged(.processing(command: trimmed)))
        events.append(.dispatchCommand(trimmed))
    }

    private func resolveConfirmationDecision(
        fullTrimmed: String,
        partialTrimmed: String,
        committedTrimmed: String
    ) -> LiveVoiceConfirmationDecision {
        let fullDecision = LiveVoiceClassifier.classifyConfirmation(fullTrimmed)
        if fullDecision != .none {
            return fullDecision
        }

        let fullNormalized = LiveVoiceClassifier.normalize(fullTrimmed)
        let fullWordCount = fullNormalized.isEmpty ? 0 : fullNormalized.split(separator: " ").count
        let fullHasNegation = LiveVoiceClassifier.containsNegation(fullTrimmed)

        if !partialTrimmed.isEmpty && partialTrimmed != fullTrimmed {
            let partialDecision = LiveVoiceClassifier.classifyConfirmation(partialTrimmed)
            switch partialDecision {
            case .reject:
                return .reject
            case .approve:
                if fullTrimmed.isEmpty || (fullWordCount <= 4 && !fullHasNegation) {
                    return .approve
                }
            case .none:
                break
            }
        }

        if fullTrimmed.isEmpty && !committedTrimmed.isEmpty {
            return LiveVoiceClassifier.classifyConfirmation(committedTrimmed)
        }

        return .none
    }
}
