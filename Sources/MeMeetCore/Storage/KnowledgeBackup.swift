import Foundation

public enum KnowledgeImportMode: String, CaseIterable, Identifiable, Sendable {
    case merge
    case replace
    public var id: String { rawValue }
}

public struct KnowledgeImportSummary: Equatable, Sendable {
    public let termsImported: Int
    public let correctionsImported: Int
    public let aliasesImported: Int
    public let profilesImported: Int

    public init(termsImported: Int, correctionsImported: Int, aliasesImported: Int, profilesImported: Int) {
        self.termsImported = termsImported
        self.correctionsImported = correctionsImported
        self.aliasesImported = aliasesImported
        self.profilesImported = profilesImported
    }
}

public enum KnowledgeBackupError: LocalizedError, Equatable {
    case unsupportedSchemaVersion(Int)
    case invalidJSON(String)
    case corruptedProfileEmbedding(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let version):
            return "Unsupported knowledge backup schema version: \(version)"
        case .invalidJSON(let details):
            return "Invalid knowledge backup JSON: \(details)"
        case .corruptedProfileEmbedding(let name):
            return "Corrupted voice embedding data for speaker profile '\(name)'"
        }
    }
}

public enum KnowledgeBackupManager {
    public static let currentSchemaVersion = 1

    private struct ExportedTerm: Codable {
        let phrase: String
        let appBundleId: String?
        let boostScore: Double
        let usageCount: Int
        let source: String
        let createdAt: Date
        let updatedAt: Date
    }

    private struct ExportedCorrection: Codable {
        let wrongText: String
        let rightText: String
        let appBundleId: String?
        let confirmCount: Int
        let autoApply: Bool
        let createdAt: Date
        let updatedAt: Date
    }

    private struct ExportedAlias: Codable {
        let query: String
        let queryNorm: String
        let tool: String
        let targetTitle: String
        let targetPath: String?
        let appBundleId: String?
        let confirmCount: Int
        let createdAt: Date
        let updatedAt: Date
    }

    private struct ExportedSpeakerProfile: Codable {
        let name: String
        let centroidBase64: String
        let centroidDimension: Int
        let sampleCount: Int
        let notes: String
        let createdAt: Date
        let updatedAt: Date
    }

    private struct BackupPayload: Codable {
        let schemaVersion: Int
        let appVersion: String
        let exportedAt: Date
        let dictionaryTerms: [ExportedTerm]
        let correctionPairs: [ExportedCorrection]
        let learnedActionAliases: [ExportedAlias]
        let speakerProfiles: [ExportedSpeakerProfile]

        enum CodingKeys: String, CodingKey {
            case schemaVersion
            case appVersion
            case exportedAt
            case dictionaryTerms
            case correctionPairs
            case learnedActionAliases
            case speakerProfiles
        }

        init(
            schemaVersion: Int,
            appVersion: String,
            exportedAt: Date,
            dictionaryTerms: [ExportedTerm],
            correctionPairs: [ExportedCorrection],
            learnedActionAliases: [ExportedAlias],
            speakerProfiles: [ExportedSpeakerProfile]
        ) {
            self.schemaVersion = schemaVersion
            self.appVersion = appVersion
            self.exportedAt = exportedAt
            self.dictionaryTerms = dictionaryTerms
            self.correctionPairs = correctionPairs
            self.learnedActionAliases = learnedActionAliases
            self.speakerProfiles = speakerProfiles
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
            self.appVersion = try c.decodeIfPresent(String.self, forKey: .appVersion) ?? "unknown"
            self.exportedAt = try c.decodeIfPresent(Date.self, forKey: .exportedAt) ?? Date()
            self.dictionaryTerms = try c.decodeIfPresent([ExportedTerm].self, forKey: .dictionaryTerms) ?? []
            self.correctionPairs = try c.decodeIfPresent([ExportedCorrection].self, forKey: .correctionPairs) ?? []
            self.learnedActionAliases = try c.decodeIfPresent([ExportedAlias].self, forKey: .learnedActionAliases) ?? []
            self.speakerProfiles = try c.decodeIfPresent([ExportedSpeakerProfile].self, forKey: .speakerProfiles) ?? []
        }
    }

    public static func exportJSON(from db: MeMeetDatabase, appVersion: String = "0.4.0") throws -> Data {
        let terms = try db.fetchTerms(forAppBundleId: nil, limit: 100_000)
        let corrections = try db.fetchCorrections(forAppBundleId: nil, onlyAutoApply: false)
        let aliases = try db.fetchActionAliases(appBundleId: nil, limit: 100_000)
        let profiles = try db.fetchSpeakerProfiles()

        let payload = BackupPayload(
            schemaVersion: currentSchemaVersion,
            appVersion: appVersion,
            exportedAt: Date(),
            dictionaryTerms: terms.map {
                ExportedTerm(
                    phrase: $0.phrase,
                    appBundleId: $0.appBundleId,
                    boostScore: $0.boostScore,
                    usageCount: $0.usageCount,
                    source: $0.source.rawValue,
                    createdAt: $0.createdAt,
                    updatedAt: $0.updatedAt
                )
            },
            correctionPairs: corrections.map {
                ExportedCorrection(
                    wrongText: $0.wrongText,
                    rightText: $0.rightText,
                    appBundleId: $0.appBundleId,
                    confirmCount: $0.confirmCount,
                    autoApply: $0.autoApply,
                    createdAt: $0.createdAt,
                    updatedAt: $0.updatedAt
                )
            },
            learnedActionAliases: aliases.map {
                ExportedAlias(
                    query: $0.query,
                    queryNorm: $0.queryNorm,
                    tool: $0.tool,
                    targetTitle: $0.targetTitle,
                    targetPath: $0.targetPath,
                    appBundleId: $0.appBundleId,
                    confirmCount: $0.confirmCount,
                    createdAt: $0.createdAt,
                    updatedAt: $0.updatedAt
                )
            },
            speakerProfiles: profiles.map {
                ExportedSpeakerProfile(
                    name: $0.name,
                    centroidBase64: encodeFloat32Base64($0.centroid),
                    centroidDimension: $0.centroid.count,
                    sampleCount: $0.sampleCount,
                    notes: $0.notes,
                    createdAt: $0.createdAt,
                    updatedAt: $0.updatedAt
                )
            }
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(payload)
    }

    public static func importJSON(
        _ data: Data,
        into db: MeMeetDatabase,
        mode: KnowledgeImportMode
    ) throws -> KnowledgeImportSummary {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let payload: BackupPayload
        do {
            payload = try decoder.decode(BackupPayload.self, from: data)
        } catch {
            throw KnowledgeBackupError.invalidJSON(error.localizedDescription)
        }

        guard payload.schemaVersion >= 1, payload.schemaVersion <= currentSchemaVersion else {
            throw KnowledgeBackupError.unsupportedSchemaVersion(payload.schemaVersion)
        }

        let terms: [DictionaryTerm] = payload.dictionaryTerms.compactMap { item in
            let phrase = item.phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !phrase.isEmpty else { return nil }
            return DictionaryTerm(
                phrase: phrase,
                appBundleId: item.appBundleId,
                boostScore: item.boostScore,
                usageCount: max(1, item.usageCount),
                source: TermSource(rawValue: item.source) ?? .manual,
                createdAt: item.createdAt,
                updatedAt: item.updatedAt
            )
        }

        let pairs: [CorrectionPair] = payload.correctionPairs.compactMap { item in
            let wrong = item.wrongText.trimmingCharacters(in: .whitespacesAndNewlines)
            let right = item.rightText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !wrong.isEmpty, !right.isEmpty else { return nil }
            return CorrectionPair(
                wrongText: wrong,
                rightText: right,
                appBundleId: item.appBundleId,
                confirmCount: max(1, item.confirmCount),
                autoApply: item.autoApply,
                createdAt: item.createdAt,
                updatedAt: item.updatedAt
            )
        }

        let aliases: [LearnedActionAlias] = payload.learnedActionAliases.compactMap { item in
            let query = item.query.trimmingCharacters(in: .whitespacesAndNewlines)
            let tool = item.tool.trimmingCharacters(in: .whitespacesAndNewlines)
            let targetTitle = item.targetTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty, !tool.isEmpty, !targetTitle.isEmpty else { return nil }
            return LearnedActionAlias(
                query: query,
                queryNorm: item.queryNorm,
                tool: tool,
                targetTitle: targetTitle,
                targetPath: item.targetPath,
                appBundleId: item.appBundleId,
                confirmCount: max(1, item.confirmCount),
                createdAt: item.createdAt,
                updatedAt: item.updatedAt
            )
        }

        var profiles: [SpeakerProfile] = []
        profiles.reserveCapacity(payload.speakerProfiles.count)
        for item in payload.speakerProfiles {
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let centroid = try decodeFloat32Base64(
                item.centroidBase64,
                expectedDimension: item.centroidDimension,
                profileName: name
            )
            guard !centroid.isEmpty else { continue }
            profiles.append(SpeakerProfile(
                name: name,
                centroid: centroid,
                sampleCount: max(1, item.sampleCount),
                notes: item.notes,
                createdAt: item.createdAt,
                updatedAt: item.updatedAt
            ))
        }

        switch mode {
        case .replace:
            db.replaceAllKnowledge(terms: terms, pairs: pairs, aliases: aliases, profiles: profiles)
            return KnowledgeImportSummary(
                termsImported: terms.count,
                correctionsImported: pairs.count,
                aliasesImported: aliases.count,
                profilesImported: profiles.count
            )
        case .merge:
            let merged = db.mergeKnowledge(terms: terms, pairs: pairs, aliases: aliases, profiles: profiles)
            return KnowledgeImportSummary(
                termsImported: merged.terms,
                correctionsImported: merged.pairs,
                aliasesImported: merged.aliases,
                profilesImported: merged.profiles
            )
        }
    }

    private static func encodeFloat32Base64(_ values: [Float]) -> String {
        guard !values.isEmpty else { return "" }
        var data = Data(capacity: values.count * MemoryLayout<UInt32>.size)
        for value in values {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data.base64EncodedString()
    }

    private static func decodeFloat32Base64(
        _ base64: String,
        expectedDimension: Int,
        profileName: String
    ) throws -> [Float] {
        guard !base64.isEmpty else {
            if expectedDimension == 0 { return [] }
            throw KnowledgeBackupError.corruptedProfileEmbedding(profileName)
        }
        guard let raw = Data(base64Encoded: base64),
              raw.count % MemoryLayout<UInt32>.size == 0 else {
            throw KnowledgeBackupError.corruptedProfileEmbedding(profileName)
        }
        let count = raw.count / MemoryLayout<UInt32>.size
        if expectedDimension > 0 && count != expectedDimension {
            throw KnowledgeBackupError.corruptedProfileEmbedding(profileName)
        }
        var out: [Float] = []
        out.reserveCapacity(count)
        raw.withUnsafeBytes { buffer in
            for i in 0..<count {
                let offset = i * 4
                let b0 = UInt32(buffer[offset])
                let b1 = UInt32(buffer[offset + 1]) << 8
                let b2 = UInt32(buffer[offset + 2]) << 16
                let b3 = UInt32(buffer[offset + 3]) << 24
                let val = Float(bitPattern: b0 | b1 | b2 | b3)
                out.append(val)
            }
        }
        if out.contains(where: { !$0.isFinite }) {
            throw KnowledgeBackupError.corruptedProfileEmbedding(profileName)
        }
        return out
    }
}

public enum LearningClipsArchive {
    private static let lock = NSLock()
    private static var _overrideDirectoryURL: URL?

    private struct ClipMetadata: Codable {
        let clipFile: String
        let createdAt: Date
        let sampleRate: Int
        let sampleCount: Int
        let durationSec: Double
        let rawText: String
        let correctedText: String
        let language: String
        let appBundleId: String?
    }

    public static var directoryURL: URL {
        get {
            lock.lock()
            defer { lock.unlock() }
            if let override = _overrideDirectoryURL {
                return override
            }
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            return appSupport
                .appendingPathComponent("MeMeet", isDirectory: true)
                .appendingPathComponent("learning_clips", isDirectory: true)
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _overrideDirectoryURL = newValue
        }
    }

    @discardableResult
    public static func saveClip(
        samples: [Float],
        rawText: String,
        correctedText: String,
        language: String,
        appBundleId: String?
    ) -> URL? {
        guard !samples.isEmpty else { return nil }
        let fm = FileManager.default
        let dir = directoryURL
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let now = Date()
            let epochMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
            var baseName = "clip_\(epochMs)"
            var wavURL = dir.appendingPathComponent("\(baseName).wav")
            var jsonURL = dir.appendingPathComponent("\(baseName).json")
            if fm.fileExists(atPath: wavURL.path) || fm.fileExists(atPath: jsonURL.path) {
                let suffix = UUID().uuidString.prefix(6).lowercased()
                baseName = "clip_\(epochMs)_\(suffix)"
                wavURL = dir.appendingPathComponent("\(baseName).wav")
                jsonURL = dir.appendingPathComponent("\(baseName).json")
            }

            let wavData = encodeWAV16kMono(samples: samples)
            try wavData.write(to: wavURL, options: .atomic)

            let sampleRate = 16_000
            let metadata = ClipMetadata(
                clipFile: wavURL.lastPathComponent,
                createdAt: now,
                sampleRate: sampleRate,
                sampleCount: samples.count,
                durationSec: Double(samples.count) / Double(sampleRate),
                rawText: rawText,
                correctedText: correctedText,
                language: language,
                appBundleId: appBundleId
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let metaData = try encoder.encode(metadata)
            try metaData.write(to: jsonURL, options: .atomic)

            return wavURL
        } catch {
            return nil
        }
    }

    public static func stats() -> (clipCount: Int, totalBytes: Int64) {
        let fm = FileManager.default
        let dir = directoryURL
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (0, 0)
        }
        var clips = 0
        var bytes: Int64 = 0
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else {
                continue
            }
            bytes += Int64(values.fileSize ?? 0)
            if url.pathExtension.lowercased() == "wav" {
                clips += 1
            }
        }
        return (clips, bytes)
    }

    public static func clearAll() {
        let fm = FileManager.default
        let dir = directoryURL
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return
        }
        for url in urls {
            try? fm.removeItem(at: url)
        }
    }

    public static func encodeWAV16kMono(samples: [Float], sampleRate: Int = 16_000) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(samples.count * MemoryLayout<Int16>.size)
        let chunkSize = 36 + dataSize

        var data = Data(capacity: 44 + Int(dataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(numChannels)
        appendLE(UInt32(sampleRate))
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)

        for sample in samples {
            let finite = sample.isFinite ? sample : 0
            let clamped = max(-1.0, min(1.0, finite))
            let int16Sample = Int16((clamped * 32767.0).rounded())
            appendLE(int16Sample)
        }
        return data
    }
}
