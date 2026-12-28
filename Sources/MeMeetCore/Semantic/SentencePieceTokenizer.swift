import Foundation

public enum SentencePieceTokenizerError: LocalizedError {
    case fileNotFound(String)
    case invalidFormat(String)
    case emptyVocabulary

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return L10n.tr(
                "Tokenizer file not found: \(path)",
                ru: "Файл токенизатора не найден: \(path)"
            )
        case .invalidFormat(let details):
            return L10n.tr(
                "Invalid SentencePiece tokenizer.json format: \(details)",
                ru: "Некорректный формат SentencePiece tokenizer.json: \(details)"
            )
        case .emptyVocabulary:
            return L10n.tr(
                "Tokenizer vocabulary is empty.",
                ru: "Словарь токенизатора пуст."
            )
        }
    }
}

/// Pure Swift SentencePiece Unigram tokenizer compatible with HuggingFace `tokenizer.json`
/// for XLM-RoBERTa / `intfloat/multilingual-e5-small`.
///
/// Uses a flat prefix Trie (packed `(nodeId << 24) | scalar` edges) and Viterbi dynamic
/// programming for sub-millisecond tokenization with minimal heap overhead.
public final class SentencePieceTokenizer: Sendable {
    public static let defaultMetaspace: UnicodeScalar = "\u{2581}" // ▁

    public let vocabSize: Int
    public let bosTokenId: Int32
    public let padTokenId: Int32
    public let eosTokenId: Int32
    public let unkTokenId: Int32

    private let metaspace: UnicodeScalar
    private let addPrefixSpace: Bool
    private let unkPenalty: Double
    private let pieces: [String]

    // Compact flat Trie: edge key = (UInt64(nodeId) << 24) | UInt64(scalar.value)
    private let edges: [UInt64: Int32]
    private let nodeTokenIds: [Int32]
    private let nodeScores: [Double]

    public convenience init(contentsOfFile path: String) throws {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else {
            throw SentencePieceTokenizerError.fileNotFound(path)
        }
        let data = try Data(contentsOf: url)
        try self.init(data: data)
    }

    public init(data: Data) throws {
        let rawObj: Any
        do {
            rawObj = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw SentencePieceTokenizerError.invalidFormat(error.localizedDescription)
        }

        guard let root = rawObj as? [String: Any],
              let model = root["model"] as? [String: Any],
              let rawVocab = model["vocab"] as? [Any] else {
            throw SentencePieceTokenizerError.invalidFormat("Missing model.vocab array")
        }

        guard !rawVocab.isEmpty else {
            throw SentencePieceTokenizerError.emptyVocabulary
        }

        // Parse metaspace pre-tokenizer settings if present
        var replacementScalar = Self.defaultMetaspace
        var prefixSpace = true
        if let preTokenizer = root["pre_tokenizer"] as? [String: Any] {
            Self.extractMetaspaceConfig(from: preTokenizer, replacement: &replacementScalar, addPrefixSpace: &prefixSpace)
        }
        self.metaspace = replacementScalar
        self.addPrefixSpace = prefixSpace

        // Parse special token IDs from added_tokens and model.unk_id
        var detectedBos: Int32?
        var detectedPad: Int32?
        var detectedEos: Int32?
        var detectedUnk: Int32? = (model["unk_id"] as? NSNumber)?.int32Value
        var specialIds = Set<Int32>()

        if let addedTokens = root["added_tokens"] as? [[String: Any]] {
            for item in addedTokens {
                guard let idNum = item["id"] as? NSNumber,
                      let content = item["content"] as? String else {
                    continue
                }
                let id = idNum.int32Value
                let isSpecial = (item["special"] as? Bool) ?? false
                if isSpecial {
                    specialIds.insert(id)
                }
                switch content {
                case "<s>": detectedBos = id
                case "<pad>": detectedPad = id
                case "</s>": detectedEos = id
                case "<unk>": detectedUnk = id
                default: break
                }
            }
        }

        var loadedPieces: [String] = []
        loadedPieces.reserveCapacity(rawVocab.count)

        var parsedEntries: [(piece: String, id: Int32, score: Double)] = []
        parsedEntries.reserveCapacity(rawVocab.count)

        var minScore: Double = 0.0
        var hasFiniteNonZeroScore = false

        for (index, entry) in rawVocab.enumerated() {
            guard let pair = entry as? [Any],
                  pair.count >= 2,
                  let piece = pair[0] as? String,
                  let scoreNum = pair[1] as? NSNumber else {
                throw SentencePieceTokenizerError.invalidFormat("Malformed vocab entry at index \(index)")
            }
            let id = Int32(index)
            let score = scoreNum.doubleValue
            loadedPieces.append(piece)

            if detectedBos == nil && piece == "<s>" { detectedBos = id }
            if detectedPad == nil && piece == "<pad>" { detectedPad = id }
            if detectedEos == nil && piece == "</s>" { detectedEos = id }
            if detectedUnk == nil && piece == "<unk>" { detectedUnk = id }

            if score.isFinite && score < 0 {
                if !hasFiniteNonZeroScore || score < minScore {
                    minScore = score
                    hasFiniteNonZeroScore = true
                }
            }

            parsedEntries.append((piece: piece, id: id, score: score))
        }

        let bosId = detectedBos ?? 0
        let padId = detectedPad ?? 1
        let eosId = detectedEos ?? 2
        let unkId = detectedUnk ?? 3

        specialIds.insert(bosId)
        specialIds.insert(padId)
        specialIds.insert(eosId)
        specialIds.insert(unkId)

        self.vocabSize = loadedPieces.count
        self.bosTokenId = bosId
        self.padTokenId = padId
        self.eosTokenId = eosId
        self.unkTokenId = unkId
        self.unkPenalty = (hasFiniteNonZeroScore ? minScore : -10.0) - 10.0
        self.pieces = loadedPieces

        // Build compact flat prefix Trie over UnicodeScalars
        var trieEdges: [UInt64: Int32] = [:]
        trieEdges.reserveCapacity(min(parsedEntries.count * 2, 650_000))

        var ids: [Int32] = [-1]
        var scores: [Double] = [0.0]
        ids.reserveCapacity(min(parsedEntries.count * 2, 650_000))
        scores.reserveCapacity(min(parsedEntries.count * 2, 650_000))

        for entry in parsedEntries {
            guard !entry.piece.isEmpty, !specialIds.contains(entry.id) else {
                continue
            }
            var node: Int32 = 0
            for scalar in entry.piece.unicodeScalars {
                let key = (UInt64(node) << 24) | UInt64(scalar.value)
                if let next = trieEdges[key] {
                    node = next
                } else {
                    let next = Int32(ids.count)
                    trieEdges[key] = next
                    ids.append(-1)
                    scores.append(0.0)
                    node = next
                }
            }
            let idx = Int(node)
            if ids[idx] == -1 || entry.score > scores[idx] {
                ids[idx] = entry.id
                scores[idx] = entry.score
            }
        }

        self.edges = trieEdges
        self.nodeTokenIds = ids
        self.nodeScores = scores
    }

    /// Returns the vocabulary piece string for a token ID, if within bounds.
    public func tokenString(for id: Int32) -> String? {
        let idx = Int(id)
        guard idx >= 0 && idx < pieces.count else { return nil }
        return pieces[idx]
    }

    /// Encodes text into fixed-length `inputIds` and `attentionMask` tensors wrapped with `<s>` and `</s>`.
    public func encode(_ text: String, maxLength: Int = 128) -> (inputIds: [Int32], attentionMask: [Int32]) {
        guard maxLength > 0 else { return ([], []) }
        if maxLength == 1 {
            return ([bosTokenId], [1])
        }

        let maxContentTokens = maxLength - 2
        let contentTokens = tokenize(text)
        let keptCount = min(contentTokens.count, maxContentTokens)

        var inputIds = [Int32](repeating: padTokenId, count: maxLength)
        var attentionMask = [Int32](repeating: 0, count: maxLength)

        inputIds[0] = bosTokenId
        attentionMask[0] = 1

        if keptCount > 0 {
            for i in 0..<keptCount {
                inputIds[i + 1] = contentTokens[i]
                attentionMask[i + 1] = 1
            }
        }

        let eosPos = keptCount + 1
        inputIds[eosPos] = eosTokenId
        attentionMask[eosPos] = 1

        return (inputIds, attentionMask)
    }

    /// Tokenizes raw text into SentencePiece Unigram token IDs (without `<s>` / `</s>` / `<pad>`).
    public func tokenize(_ text: String) -> [Int32] {
        let words = normalizeAndSplitWords(text)
        guard !words.isEmpty else { return [] }

        var result: [Int32] = []
        result.reserveCapacity(words.count * 2)

        for (wordIndex, word) in words.enumerated() {
            var scalars: [UnicodeScalar] = []
            scalars.reserveCapacity(word.unicodeScalars.count + 1)
            if addPrefixSpace || wordIndex > 0 {
                scalars.append(metaspace)
            }
            scalars.append(contentsOf: word.unicodeScalars)
            segmentViterbi(scalars: scalars, into: &result)
        }

        return result
    }

    // MARK: - Normalization & Viterbi DP

    private func normalizeAndSplitWords(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }

        // Compatibility composition (NFKC) matches SentencePiece NFKC normalization
        // while keeping precomposed Cyrillic/Latin characters intact.
        let normalized = text.precomposedStringWithCompatibilityMapping

        var words: [String] = []
        var current = ""
        current.reserveCapacity(32)

        for scalar in normalized.unicodeScalars {
            // Strip zero-width / control characters (except whitespace)
            if scalar.properties.isWhitespace {
                if !current.isEmpty {
                    words.append(current)
                    current.removeAll(keepingCapacity: true)
                }
                continue
            }
            if isIgnorableControl(scalar) {
                continue
            }
            // Replace literal metaspace with word break to match SentencePiece behavior
            if scalar == metaspace {
                if !current.isEmpty {
                    words.append(current)
                    current.removeAll(keepingCapacity: true)
                }
                continue
            }
            current.unicodeScalars.append(scalar)
        }

        if !current.isEmpty {
            words.append(current)
        }

        return words
    }

    private func segmentViterbi(scalars: [UnicodeScalar], into output: inout [Int32]) {
        let n = scalars.count
        guard n > 0 else { return }

        var bestScore = [Double](repeating: -Double.infinity, count: n + 1)
        var bestPrev = [Int](repeating: -1, count: n + 1)
        var bestToken = [Int32](repeating: unkTokenId, count: n + 1)
        bestScore[0] = 0.0

        for i in 0..<n {
            let baseScore = bestScore[i]
            if baseScore == -Double.infinity { continue }

            var node: Int32 = 0
            var matchedAtStart = false

            for j in i..<n {
                let key = (UInt64(node) << 24) | UInt64(scalars[j].value)
                guard let next = edges[key] else {
                    break
                }
                node = next
                let tokenId = nodeTokenIds[Int(node)]
                if tokenId != -1 {
                    matchedAtStart = true
                    let candidateScore = baseScore + nodeScores[Int(node)]
                    if candidateScore > bestScore[j + 1] {
                        bestScore[j + 1] = candidateScore
                        bestPrev[j + 1] = i
                        bestToken[j + 1] = tokenId
                    }
                }
            }

            // Unigram single-scalar <unk> fallback so unknown chars/emojis never stall DP
            let unkScore = baseScore + unkPenalty
            if !matchedAtStart || unkScore > bestScore[i + 1] {
                if unkScore > bestScore[i + 1] {
                    bestScore[i + 1] = unkScore
                    bestPrev[i + 1] = i
                    bestToken[i + 1] = unkTokenId
                }
            }
        }

        // Backtrack optimal token sequence
        var reversedTokens: [Int32] = []
        reversedTokens.reserveCapacity(n)
        var pos = n
        while pos > 0 {
            let tok = bestToken[pos]
            let prev = bestPrev[pos]
            reversedTokens.append(tok)
            if prev < 0 || prev >= pos {
                pos -= 1
            } else {
                pos = prev
            }
        }

        // Append in forward order, fusing consecutive <unk> tokens per SentencePiece spec
        var lastWasUnk = false
        for tok in reversedTokens.reversed() {
            if tok == unkTokenId {
                if !lastWasUnk {
                    output.append(unkTokenId)
                    lastWasUnk = true
                }
            } else {
                output.append(tok)
                lastWasUnk = false
            }
        }
    }

    private func isIgnorableControl(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        if v == 0 || (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D) || v == 0x7F {
            return true
        }
        // Zero-width format controls (BOM, ZWSP, ZWNJ, ZWJ)
        if v == 0xFEFF || v == 0x200B || v == 0x200C || v == 0x200D {
            return true
        }
        return false
    }

    private static func extractMetaspaceConfig(
        from preTokenizer: [String: Any],
        replacement: inout UnicodeScalar,
        addPrefixSpace: inout Bool
    ) {
        if let type = preTokenizer["type"] as? String {
            if type == "Metaspace" {
                if let rep = preTokenizer["replacement"] as? String,
                   let first = rep.unicodeScalars.first {
                    replacement = first
                }
                if let addPrefix = preTokenizer["add_prefix_space"] as? Bool {
                    addPrefixSpace = addPrefix
                } else if let scheme = preTokenizer["prepend_scheme"] as? String {
                    addPrefixSpace = (scheme != "never")
                }
            } else if type == "Sequence", let list = preTokenizer["pretokenizers"] as? [[String: Any]] {
                for item in list {
                    extractMetaspaceConfig(from: item, replacement: &replacement, addPrefixSpace: &addPrefixSpace)
                }
            }
        }
    }
}
