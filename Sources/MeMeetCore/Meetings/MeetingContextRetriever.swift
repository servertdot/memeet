import Foundation

public struct RetrievedMeetingContext: Equatable, Sendable {
    public let meetingId: Int64
    public let title: String
    public let startedAt: Date
    public let speakers: [String]
    public let summaryMarkdown: String
    public let excerpts: [String]
    public let relevanceScore: Double

    public init(
        meetingId: Int64,
        title: String,
        startedAt: Date,
        speakers: [String],
        summaryMarkdown: String,
        excerpts: [String],
        relevanceScore: Double
    ) {
        self.meetingId = meetingId
        self.title = title
        self.startedAt = startedAt
        self.speakers = speakers
        self.summaryMarkdown = summaryMarkdown
        self.excerpts = excerpts
        self.relevanceScore = relevanceScore
    }
}

public struct MeetingCatalogItem: Equatable, Sendable {
    public let id: Int64
    public let title: String
    public let dateLabel: String
    public let speakers: [String]

    public init(id: Int64, title: String, dateLabel: String, speakers: [String]) {
        self.id = id
        self.title = title
        self.dateLabel = dateLabel
        self.speakers = speakers
    }
}

/// Fast local SQLite retriever that turns a spoken voice command (RU/EN/mixed) into relevant
/// meeting summaries, speaker excerpts, and a compact catalog of recent calls in <5 ms.
public enum MeetingContextRetriever {
    private static let meetingCuePrefixes: [String] = [
        // Russian cues
        "созвон", "встреч", "синк", "митинг", "колл", "звонк", "договор", "обсужд",
        "обсудил", "решил", "решени", "сказал", "говорил", "конспект", "транскрипт",
        "саммар", "итог", "экшн", "задач", "вчерашн", "позавчера", "последн",
        // English cues
        "meeting", "call", "sync", "standup", "retro", "discussed", "discuss",
        "decided", "decision", "agreed", "action item", "summary", "transcript",
        "yesterday", "last call", "last meeting", "earlier today", "we talked"
    ]

    private static let stopwords: Set<String> = [
        // Russian
        "и", "в", "во", "на", "с", "со", "по", "о", "об", "обо", "к", "ко", "у", "от", "до",
        "из", "за", "для", "про", "при", "как", "что", "это", "этот", "эта", "эти", "того",
        "том", "мы", "вы", "он", "она", "они", "я", "ты", "мне", "ему", "ей", "им", "нам",
        "его", "ее", "её", "их", "мой", "наш", "там", "тут", "где", "когда", "или", "но", "а",
        "же", "бы", "ли", "не", "ни", "да", "нет", "все", "всё", "еще", "ещё", "уже", "очень",
        "ответь", "ответить", "напиши", "перепиши", "скажи", "расскажи", "сделай", "добавь",
        "пожалуйста", "короче", "кратко", "вежливо", "текст", "сообщение", "письмо",
        // English
        "the", "a", "an", "and", "or", "but", "in", "on", "at", "to", "for", "of", "with",
        "about", "from", "by", "as", "is", "are", "was", "were", "be", "been", "being",
        "have", "has", "had", "do", "does", "did", "we", "you", "they", "he", "she", "it",
        "me", "him", "her", "us", "them", "my", "our", "your", "this", "that", "these",
        "those", "what", "when", "where", "who", "how", "why", "reply", "answer", "write",
        "rewrite", "tell", "make", "please", "message", "email", "text"
    ]

    /// Detects whether the user's voice command likely references their recorded meetings.
    public static func shouldPreloadMeetings(
        command: String,
        selectedText: String = "",
        knownSpeakers: [String] = [],
        recentMeetingTitles: [String] = []
    ) -> Bool {
        let lowerCmd = command.lowercased()
        for cue in meetingCuePrefixes {
            if lowerCmd.contains(cue) {
                return true
            }
        }

        let cmdTokens = meaningfulTokens(from: command)
        guard !cmdTokens.isEmpty else { return false }

        // Check if user mentioned a saved colleague / speaker name (handling Russian oblique cases)
        for speaker in knownSpeakers {
            let speakerTokens = meaningfulTokens(from: speaker)
            for sTok in speakerTokens where sTok.count >= 3 {
                if cmdTokens.contains(where: { stemsMatch($0, sTok) }) {
                    return true
                }
            }
        }

        // Check if user mentioned a distinctive title word from a recent meeting
        for title in recentMeetingTitles {
            let titleTokens = meaningfulTokens(from: title).filter { $0.count >= 4 }
            for tTok in titleTokens {
                if cmdTokens.contains(where: { stemsMatch($0, tTok) }) {
                    return true
                }
            }
        }

        // If user asked to reply/answer to a selected message that itself mentions a meeting/decision/colleague
        if !selectedText.isEmpty && containsAny(lowerCmd, ["ответь", "ответить", "reply", "answer", "respond"]) {
            let lowerSel = selectedText.lowercased()
            if meetingCuePrefixes.contains(where: { lowerSel.contains($0) }) {
                return true
            }
            let selTokens = meaningfulTokens(from: selectedText)
            for speaker in knownSpeakers {
                let speakerTokens = meaningfulTokens(from: speaker)
                for sTok in speakerTokens where sTok.count >= 3 {
                    if selTokens.contains(where: { stemsMatch($0, sTok) }) {
                        return true
                    }
                }
            }
        }

        return false
    }

    /// Computes and caches a semantic embedding for a meeting in SQLite if missing or stale.
    @discardableResult
    public static func indexMeetingIfNeeded(
        meeting: MeetingRecord,
        segments: [MeetingSegment],
        database: MeMeetDatabase,
        embedder: any TextEmbeddingProvider
    ) -> [Float]? {
        let cached = (try? database.fetchMeetingEmbeddings()) ?? [:]
        return indexMeetingIfNeeded(
            meeting: meeting,
            segments: segments,
            database: database,
            embedder: embedder,
            cachedEmbeddings: cached
        )
    }

    /// Searches local SQLite meetings and returns top-ranked summaries + relevant transcript excerpts.
    public static func retrieve(
        query: String,
        selectedText: String = "",
        database: MeMeetDatabase,
        referenceDate: Date = Date(),
        maxMeetings: Int = 3,
        maxTotalChars: Int = 6_000,
        embedder: (any TextEmbeddingProvider)? = nil
    ) -> [RetrievedMeetingContext] {
        guard let allMeetings = try? database.fetchMeetings(limit: 60), !allMeetings.isEmpty else {
            return []
        }

        let lowerQuery = query.lowercased()
        let temporalWindow = detectTemporalWindow(in: lowerQuery, referenceDate: referenceDate)
        let wantsLatest = containsAny(lowerQuery, [
            "последн", "недавн", "прошл", "только что",
            "last meeting", "last call", "latest", "most recent", "previous call", "previous meeting"
        ])

        let queryTokens = meaningfulTokens(from: query)
        let selectionTokens = Array(meaningfulTokens(from: selectedText).prefix(12))
        let searchTokens = Array(Set(queryTokens + selectionTokens))

        let queryEmbedding: [Float]?
        let cachedEmbeddings: [Int64: (contentHash: String, embedding: [Float])]
        if let embedder {
            let trimmedSelected = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
            let semanticQuery = trimmedSelected.isEmpty
                ? query
                : "\(query) \(trimmedSelected.prefix(200))"
            queryEmbedding = embedder.embedQuery(semanticQuery)
            cachedEmbeddings = queryEmbedding != nil
                ? ((try? database.fetchMeetingEmbeddings()) ?? [:])
                : [:]
        } else {
            queryEmbedding = nil
            cachedEmbeddings = [:]
        }

        var scored: [(meeting: MeetingRecord, segments: [MeetingSegment], speakers: [String], score: Double)] = []

        for (index, meeting) in allMeetings.enumerated() {
            let segments = (try? database.fetchMeetingSegments(meetingId: meeting.id)) ?? []
            let speakers = uniqueSpeakers(from: segments)

            var score: Double = 0.0

            // 1. Temporal match boost
            if let window = temporalWindow {
                if meeting.startedAt >= window.start && meeting.startedAt <= window.end {
                    score += 8.0
                } else {
                    // Slight penalty if user explicitly asked for a specific day and this isn't it
                    score -= 1.5
                }
            } else if wantsLatest {
                // Strong recency boost for "last meeting / последний созвон"
                score += max(0.0, 7.0 - Double(index) * 2.5)
            } else {
                // Mild natural recency tie-breaker
                score += max(0.0, 1.5 - Double(index) * 0.08)
            }

            // 2. Speaker name matching (high signal!)
            let speakerTokens = speakers.flatMap { meaningfulTokens(from: $0) }
            for qTok in queryTokens where qTok.count >= 3 {
                if speakerTokens.contains(where: { stemsMatch(qTok, $0) }) {
                    score += 6.5
                }
            }

            // 3. Title & context_hint matching
            let titleTokens = meaningfulTokens(from: meeting.title + " " + meeting.contextHint)
            for tok in searchTokens where tok.count >= 3 {
                let weight: Double = queryTokens.contains(tok) ? 4.5 : 2.0
                if titleTokens.contains(where: { stemsMatch(tok, $0) }) {
                    score += weight
                }
            }

            // 4. Summary & transcript keyword matching
            let summaryTokens = meaningfulTokens(from: meeting.summaryMarkdown)
            for tok in searchTokens where tok.count >= 3 {
                let weight: Double = queryTokens.contains(tok) ? 2.5 : 1.2
                if summaryTokens.contains(where: { stemsMatch(tok, $0) }) {
                    score += weight
                }
            }

            var segmentHits = 0
            for seg in segments {
                let segTokens = meaningfulTokens(from: seg.displayText)
                for tok in searchTokens where tok.count >= 3 {
                    if segTokens.contains(where: { stemsMatch(tok, $0) }) {
                        segmentHits += 1
                        break
                    }
                }
            }
            score += min(8.0, Double(segmentHits) * 1.4)

            // 5. Semantic cosine similarity boost (for top 40 recent meetings)
            if let embedder, let queryEmbedding, index < 40 {
                if let meetingEmbedding = indexMeetingIfNeeded(
                    meeting: meeting,
                    segments: segments,
                    database: database,
                    embedder: embedder,
                    cachedEmbeddings: cachedEmbeddings
                ) {
                    let sim = cosineSimilarity(queryEmbedding, meetingEmbedding)
                    if sim > 0.72 {
                        score += max(0.0, Double(sim - 0.70) * 35.0)
                    }
                }
            }

            if score > 0.5 || (index == 0 && (wantsLatest || temporalWindow != nil)) {
                scored.append((meeting, segments, speakers, score))
            }
        }

        // If nothing scored well but user explicitly asked about meetings, fall back to the most recent meeting
        if scored.isEmpty, let newest = allMeetings.first {
            let segs = (try? database.fetchMeetingSegments(meetingId: newest.id)) ?? []
            scored.append((newest, segs, uniqueSpeakers(from: segs), 1.0))
        }

        scored.sort {
            if abs($0.score - $1.score) > 0.01 { return $0.score > $1.score }
            return $0.meeting.startedAt > $1.meeting.startedAt
        }

        let top = scored.prefix(maxMeetings)
        let perMeetingBudget = max(1_400, maxTotalChars / max(1, top.count))

        return top.map { item in
            buildContext(
                meeting: item.meeting,
                segments: item.segments,
                speakers: item.speakers,
                searchTokens: searchTokens,
                relevanceScore: item.score,
                charBudget: perMeetingBudget,
                queryEmbedding: queryEmbedding,
                embedder: embedder
            )
        }
    }

    /// Fetches a specific meeting by ID (used when the LLM requests `[[FETCH_MEETING: id]]`).
    public static func fetchMeetingDetail(
        meetingId: Int64,
        database: MeMeetDatabase,
        maxChars: Int = 6_000
    ) -> RetrievedMeetingContext? {
        guard let meetings = try? database.fetchMeetings(limit: 200),
              let meeting = meetings.first(where: { $0.id == meetingId }) else {
            return nil
        }
        let segments = (try? database.fetchMeetingSegments(meetingId: meetingId)) ?? []
        let speakers = uniqueSpeakers(from: segments)
        return buildContext(
            meeting: meeting,
            segments: segments,
            speakers: speakers,
            searchTokens: [],
            relevanceScore: 10.0,
            charBudget: maxChars
        )
    }

    /// Returns a lightweight index of recent meetings so the LLM can fetch one on demand if needed.
    public static func recentCatalog(
        database: MeMeetDatabase,
        limit: Int = 8,
        referenceDate: Date = Date()
    ) -> [MeetingCatalogItem] {
        guard let meetings = try? database.fetchMeetings(limit: limit) else { return [] }
        return meetings.map { meeting in
            let segments = (try? database.fetchMeetingSegments(meetingId: meeting.id)) ?? []
            let speakers = uniqueSpeakers(from: segments)
            return MeetingCatalogItem(
                id: meeting.id,
                title: meeting.title,
                dateLabel: formatRelativeDate(meeting.startedAt, relativeTo: referenceDate),
                speakers: speakers
            )
        }
    }

    /// Formats retrieved meeting contexts and the compact recent catalog for the LLM system prompt.
    public static func formatForPrompt(
        contexts: [RetrievedMeetingContext],
        catalog: [MeetingCatalogItem],
        referenceDate: Date = Date()
    ) -> String {
        var sections: [String] = []

        if !contexts.isEmpty {
            var block = "=== RELEVANT RECORDED MEETINGS ===\n"
            for ctx in contexts {
                let dateStr = formatRelativeDate(ctx.startedAt, relativeTo: referenceDate)
                block += "\n[Meeting #\(ctx.meetingId)] \(ctx.title) (\(dateStr))"
                if !ctx.speakers.isEmpty {
                    block += " | Speakers: \(ctx.speakers.joined(separator: ", "))"
                }
                block += "\n"
                if !ctx.summaryMarkdown.isEmpty {
                    block += "Summary:\n\(ctx.summaryMarkdown)\n"
                }
                if !ctx.excerpts.isEmpty {
                    block += "Transcript excerpts:\n\(ctx.excerpts.joined(separator: "\n"))\n"
                }
            }
            sections.append(block.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        if !catalog.isEmpty {
            let loadedIds = Set(contexts.map(\.meetingId))
            let unloaded = catalog.filter { !loadedIds.contains($0.id) }
            if !unloaded.isEmpty {
                var idx = "=== OTHER RECENT MEETINGS (emit [[FETCH_MEETING: id]] ONLY if you need full details from one of these) ===\n"
                for item in unloaded {
                    let spk = item.speakers.isEmpty ? "" : " · Speakers: \(item.speakers.joined(separator: ", "))"
                    idx += "- #\(item.id): \(item.title) (\(item.dateLabel))\(spk)\n"
                }
                sections.append(idx.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        return sections.joined(separator: "\n\n")
    }

    /// Parses an on-demand retrieval directive like `[[FETCH_MEETING: 12]]` from an LLM response.
    public static func parseFetchMeetingDirective(from response: String) -> Int64? {
        let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = try? NSRegularExpression(pattern: #"\[\[FETCH_MEETING:\s*(\d+)\s*\]\]"#) else {
            return nil
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = regex.firstMatch(in: trimmed, range: range),
              match.numberOfRanges >= 2,
              let idRange = Range(match.range(at: 1), in: trimmed) else {
            return nil
        }
        return Int64(trimmed[idRange])
    }

    // MARK: - Internals

    private static func indexMeetingIfNeeded(
        meeting: MeetingRecord,
        segments: [MeetingSegment],
        database: MeMeetDatabase,
        embedder: any TextEmbeddingProvider,
        cachedEmbeddings: [Int64: (contentHash: String, embedding: [Float])]
    ) -> [Float]? {
        let docText = semanticDocumentText(meeting: meeting, segments: segments)
        guard !docText.isEmpty else { return nil }

        let hash = fnv1aHashHex(docText)
        if let cached = cachedEmbeddings[meeting.id],
           cached.contentHash == hash,
           !cached.embedding.isEmpty {
            return cached.embedding
        }

        guard let embedding = embedder.embedPassage(docText), !embedding.isEmpty else {
            return nil
        }
        try? database.upsertMeetingEmbedding(
            meetingId: meeting.id,
            contentHash: hash,
            embedding: embedding
        )
        return embedding
    }

    private static func semanticDocumentText(meeting: MeetingRecord, segments: [MeetingSegment]) -> String {
        var firstSegmentsParts: [String] = []
        var chars = 0
        for seg in segments {
            let text = seg.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            firstSegmentsParts.append(text)
            chars += text.count + 1
            if chars >= 750 { break }
        }
        let firstSegmentsText = firstSegmentsParts.joined(separator: " ")
        let hasAnyContent = !meeting.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !meeting.contextHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !meeting.summaryMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !firstSegmentsText.isEmpty
        guard hasAnyContent else { return "" }
        return "\(meeting.title). \(meeting.contextHint). \(meeting.summaryMarkdown.prefix(700)) \(firstSegmentsText.prefix(700))"
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func fnv1aHashHex(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x00000100000001B3
        }
        return String(format: "%016llx", hash)
    }

    private static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard !a.isEmpty, a.count == b.count else { return 0 }
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        for i in 0..<a.count {
            let va = a[i]
            let vb = b[i]
            dot += va * vb
            normA += va * va
            normB += vb * vb
        }
        let denom = sqrt(normA) * sqrt(normB)
        guard denom > 1e-6 else { return 0 }
        return dot / denom
    }

    private static func buildContext(
        meeting: MeetingRecord,
        segments: [MeetingSegment],
        speakers: [String],
        searchTokens: [String],
        relevanceScore: Double,
        charBudget: Int,
        queryEmbedding: [Float]? = nil,
        embedder: (any TextEmbeddingProvider)? = nil
    ) -> RetrievedMeetingContext {
        var remaining = charBudget

        // Reserve up to 45% of budget for summary if present
        var summary = meeting.summaryMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxSummary = max(600, Int(Double(charBudget) * 0.45))
        if summary.count > maxSummary {
            summary = String(summary.prefix(maxSummary)) + "…"
        }
        remaining = max(500, remaining - summary.count)

        // Pick matching segments (with ±1 neighboring context segment) or fall back to semantic / sequential transcript
        var selectedIndices = Set<Int>()
        if !searchTokens.isEmpty {
            for (idx, seg) in segments.enumerated() {
                let tokens = meaningfulTokens(from: seg.displayText + " " + seg.speakerLabel)
                if searchTokens.contains(where: { q in q.count >= 3 && tokens.contains(where: { stemsMatch(q, $0) }) }) {
                    if idx > 0 { selectedIndices.insert(idx - 1) }
                    selectedIndices.insert(idx)
                    if idx + 1 < segments.count { selectedIndices.insert(idx + 1) }
                }
            }
        }

        // If no lexical hits and transcript exceeds budget, semantically rank segments when small enough to stay fast
        if selectedIndices.isEmpty,
           let embedder,
           let queryEmbedding,
           !segments.isEmpty,
           segments.count <= 30 {
            let approxChars = segments.reduce(0) { $0 + $1.displayText.count + $1.speakerLabel.count + 12 }
            if approxChars > remaining {
                var scoredSegments: [(idx: Int, sim: Float)] = []
                for (idx, seg) in segments.enumerated() {
                    let text = seg.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty, let segEmb = embedder.embedPassage(text) else { continue }
                    let sim = cosineSimilarity(queryEmbedding, segEmb)
                    if sim > 0.72 {
                        scoredSegments.append((idx, sim))
                    }
                }
                scoredSegments.sort { $0.sim > $1.sim }
                for match in scoredSegments.prefix(5) {
                    if match.idx > 0 { selectedIndices.insert(match.idx - 1) }
                    selectedIndices.insert(match.idx)
                    if match.idx + 1 < segments.count { selectedIndices.insert(match.idx + 1) }
                }
            }
        }

        let orderedIndices: [Int]
        if selectedIndices.isEmpty {
            orderedIndices = Array(segments.indices)
        } else {
            orderedIndices = selectedIndices.sorted()
        }

        var excerpts: [String] = []
        var used = 0
        for idx in orderedIndices {
            let seg = segments[idx]
            let line = "[\(LLMService.formatTimestamp(seg.startSec))] \(seg.speakerLabel): \(seg.displayText)"
            if used + line.count + 1 > remaining && !excerpts.isEmpty {
                break
            }
            excerpts.append(line)
            used += line.count + 1
        }

        return RetrievedMeetingContext(
            meetingId: meeting.id,
            title: meeting.title,
            startedAt: meeting.startedAt,
            speakers: speakers,
            summaryMarkdown: summary,
            excerpts: excerpts,
            relevanceScore: relevanceScore
        )
    }

    private static func uniqueSpeakers(from segments: [MeetingSegment]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for seg in segments {
            let label = seg.speakerLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { continue }
            let key = label.lowercased()
            if seen.insert(key).inserted {
                out.append(label)
            }
        }
        return out
    }

    private static func detectTemporalWindow(in lowerQuery: String, referenceDate: Date) -> (start: Date, end: Date)? {
        let cal = Calendar.current
        let startOfToday = cal.startOfDay(for: referenceDate)

        if containsAny(lowerQuery, ["позавчера", "day before yesterday"]) {
            if let start = cal.date(byAdding: .day, value: -2, to: startOfToday),
               let end = cal.date(byAdding: .day, value: -1, to: startOfToday) {
                return (start, end)
            }
        }
        if containsAny(lowerQuery, ["вчера", "вчерашн", "yesterday"]) {
            if let start = cal.date(byAdding: .day, value: -1, to: startOfToday) {
                return (start, startOfToday)
            }
        }
        if containsAny(lowerQuery, ["сегодня", "сегодняшн", "today", "earlier today"]) {
            if let end = cal.date(byAdding: .day, value: 1, to: startOfToday) {
                return (startOfToday, end)
            }
        }
        if containsAny(lowerQuery, ["на прошлой неделе", "прошлой недел", "last week"]) {
            if let start = cal.date(byAdding: .day, value: -14, to: startOfToday),
               let end = cal.date(byAdding: .day, value: -2, to: startOfToday) {
                return (start, end)
            }
        }
        if containsAny(lowerQuery, ["на этой неделе", "этой недел", "this week"]) {
            if let start = cal.date(byAdding: .day, value: -7, to: startOfToday) {
                return (start, referenceDate.addingTimeInterval(3600))
            }
        }
        return nil
    }

    private static func containsAny(_ haystack: String, _ needles: [String]) -> Bool {
        needles.contains { haystack.contains($0) }
    }

    static func meaningfulTokens(from text: String) -> [String] {
        let lowered = text.lowercased()
        let parts = lowered.components(separatedBy: CharacterSet.alphanumerics.inverted)
        return parts.filter { $0.count >= 2 && !stopwords.contains($0) }
    }

    /// Lightweight RU/EN stem similarity so Russian inflections like "Сашей" <-> "Саша",
    /// "Ваней" <-> "Ваня", "релизе" <-> "релиз", "discussed" <-> "discuss" match reliably.
    static func stemsMatch(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let sa = normalizeStem(a)
        let sb = normalizeStem(b)
        if sa == sb && sa.count >= 3 { return true }
        let minLen = min(sa.count, sb.count)
        guard minLen >= 3 else { return false }
        if sa.hasPrefix(sb) || sb.hasPrefix(sa) {
            return Double(minLen) / Double(max(sa.count, sb.count)) >= 0.65
        }
        return false
    }

    private static func normalizeStem(_ word: String) -> String {
        guard word.count >= 4 else { return word }
        let suffixes = [
            "иями", "ями", "ами", "ого", "его", "ому", "ему", "ыми", "ими",
            "ой", "ей", "ом", "ем", "ам", "ям", "ах", "ях", "ов", "ев", "ую", "юю", "ию", "ия", "ие",
            "ing", "ed", "es", "s",
            "а", "я", "у", "ю", "е", "и", "ы", "о"
        ]
        for suf in suffixes {
            if word.hasSuffix(suf) && word.count - suf.count >= 3 {
                return String(word.dropLast(suf.count))
            }
        }
        return word
    }

    private static func formatRelativeDate(_ date: Date, relativeTo now: Date) -> String {
        let cal = Calendar.current
        let timeFmt = DateFormatter()
        timeFmt.dateFormat = "HH:mm"
        let timeStr = timeFmt.string(from: date)

        if cal.isDate(date, inSameDayAs: now) {
            return "Today \(timeStr)"
        }
        if let yesterday = cal.date(byAdding: .day, value: -1, to: now),
           cal.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday \(timeStr)"
        }
        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "MMM d, HH:mm"
        return dateFmt.string(from: date)
    }
}
