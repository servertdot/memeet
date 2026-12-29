import Compression
import Foundation

public struct ModelPaths: Sendable, Equatable {
    public let directory: String
    public let asrPath: String
    public let vadPath: String
    public let paraPath: String?
    public let lidPath: String?
    public let fbankModelPath: String?
    public let embeddingModelPath: String?
    public let semanticModelPath: String?
    public let semanticTokenizerPath: String?

    public init(directory: String, asrFile: String = "en-ru-uk.tzf") {
        self.directory = directory
        let base = URL(fileURLWithPath: directory)
        self.asrPath = base.appendingPathComponent(asrFile).path
        self.vadPath = base.appendingPathComponent("silero_vad.onnx").path
        let fm = FileManager.default
        let para = base.appendingPathComponent("tinypar.tpar").path
        self.paraPath = fm.fileExists(atPath: para) ? para : nil
        let lid = base.appendingPathComponent("tinylid.bin").path
        self.lidPath = fm.fileExists(atPath: lid) ? lid : nil

        let diarDir = base.appendingPathComponent("diarization")
        let fbank = diarDir.appendingPathComponent("FBank.mlmodelc").path
        let emb = diarDir.appendingPathComponent("Embedding.mlmodelc").path
        self.fbankModelPath = fm.fileExists(atPath: fbank) ? fbank : nil
        self.embeddingModelPath = fm.fileExists(atPath: emb) ? emb : nil

        let semanticDir = base.appendingPathComponent("semantic")
        let semanticModel = semanticDir.appendingPathComponent("MultilingualE5Small.mlmodelc").path
        let semanticTokenizer = semanticDir.appendingPathComponent("tokenizer.json").path
        self.semanticModelPath = fm.fileExists(atPath: semanticModel) ? semanticModel : nil
        self.semanticTokenizerPath = fm.fileExists(atPath: semanticTokenizer) ? semanticTokenizer : nil
    }

    public init(
        directory: String,
        asrPath: String,
        vadPath: String,
        paraPath: String? = nil,
        lidPath: String? = nil,
        fbankModelPath: String? = nil,
        embeddingModelPath: String? = nil,
        semanticModelPath: String? = nil,
        semanticTokenizerPath: String? = nil
    ) {
        self.directory = directory
        self.asrPath = asrPath
        self.vadPath = vadPath
        self.paraPath = paraPath
        self.lidPath = lidPath
        self.fbankModelPath = fbankModelPath
        self.embeddingModelPath = embeddingModelPath
        self.semanticModelPath = semanticModelPath
        self.semanticTokenizerPath = semanticTokenizerPath
    }

    public var isReady: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: asrPath) && fm.fileExists(atPath: vadPath)
    }

    public var hasDiarizationModels: Bool {
        fbankModelPath != nil && embeddingModelPath != nil
    }

    public var hasSemanticModels: Bool {
        semanticModelPath != nil && semanticTokenizerPath != nil
    }
}

public struct ASRModelCatalogItem: Identifiable, Equatable, Sendable {
    public enum Category: String, Codable, Sendable {
        case asr
        case vad
        case lid
        case para
        case diarization
        case semantic
    }

    public let id: String
    public let filename: String
    public let displayName: String
    public let subtitle: String
    public let languages: [String]
    public let approxSizeMB: Double
    public let downloadURL: URL?
    public let category: Category
    public let isSwitchableASR: Bool

    public init(
        id: String,
        filename: String,
        displayName: String,
        subtitle: String,
        languages: [String],
        approxSizeMB: Double,
        downloadURL: URL?,
        category: Category,
        isSwitchableASR: Bool
    ) {
        self.id = id
        self.filename = filename
        self.displayName = displayName
        self.subtitle = subtitle
        self.languages = languages
        self.approxSizeMB = approxSizeMB
        self.downloadURL = downloadURL
        self.category = category
        self.isSwitchableASR = isSwitchableASR
    }
}

public struct InstalledModelInfo: Identifiable, Equatable, Sendable {
    public var id: String { item.id }
    public let item: ASRModelCatalogItem
    public let isInstalled: Bool
    public let installedPath: String?
    public let diskBytes: Int64
    public let isActive: Bool

    public init(
        item: ASRModelCatalogItem,
        isInstalled: Bool,
        installedPath: String?,
        diskBytes: Int64,
        isActive: Bool
    ) {
        self.item = item
        self.isInstalled = isInstalled
        self.installedPath = installedPath
        self.diskBytes = diskBytes
        self.isActive = isActive
    }
}

public enum ModelManagerError: LocalizedError, Equatable, Sendable {
    case noDownloadURL(String)
    case httpError(Int, String)
    case decompressionFailed(String)
    case cannotDeleteBundledModel(String)
    case modelNotFoundInDirectory(String)

    public var errorDescription: String? {
        switch self {
        case .noDownloadURL(let name):
            return L10n.tr(
                "Model '\(name)' cannot be downloaded directly from the catalog.",
                ru: "Модель «\(name)» недоступна для прямой загрузки из каталога."
            )
        case .httpError(let code, let url):
            return L10n.tr(
                "Download failed with HTTP \(code) for \(url)",
                ru: "Ошибка загрузки HTTP \(code) для \(url)"
            )
        case .decompressionFailed(let detail):
            return L10n.tr(
                "Failed to decompress downloaded model: \(detail)",
                ru: "Не удалось распаковать загруженную модель: \(detail)"
            )
        case .cannotDeleteBundledModel(let name):
            return L10n.tr(
                "Cannot delete bundled model '\(name)' inside the application bundle.",
                ru: "Нельзя удалить встроенную модель «\(name)» из пакета приложения."
            )
        case .modelNotFoundInDirectory(let path):
            return L10n.tr(
                "Model file not found at \(path).",
                ru: "Файл модели не найден по пути \(path)."
            )
        }
    }
}

public enum ModelManager {
    /// Verified HuggingFace resolve base for `TelegramMessenger/TinyASR` runtime `.gz` packs.
    public static let tinyASRHuggingFaceBaseURL = "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models"

    public static var appSupportModelsDir: URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("MeMeet/models", isDirectory: true)
    }

    public static let catalog: [ASRModelCatalogItem] = {
        func hfURL(_ filename: String) -> URL? {
            URL(string: "\(tinyASRHuggingFaceBaseURL)/\(filename)")
        }
        return [
            // Switchable TinyASR INT4 language packs (verified filenames on TelegramMessenger/TinyASR)
            ASRModelCatalogItem(
                id: "asr-en-ru-uk",
                filename: "en-ru-uk.tzf",
                displayName: "TinyASR EN / RU / UK (Default)",
                subtitle: "English, Russian, Ukrainian — streaming INT4 with EOU",
                languages: ["en", "ru", "uk"],
                approxSizeMB: 31.9,
                downloadURL: hfURL("en-ru-uk.tzf.gz"),
                category: .asr,
                isSwitchableASR: true
            ),
            ASRModelCatalogItem(
                id: "asr-en-es-it-pt",
                filename: "en-es-it-pt.tzf",
                displayName: "TinyASR EN / ES / IT / PT",
                subtitle: "English, Spanish, Italian, Portuguese",
                languages: ["en", "es", "it", "pt"],
                approxSizeMB: 30.7,
                downloadURL: hfURL("en-es-it-pt.tzf.gz"),
                category: .asr,
                isSwitchableASR: true
            ),
            ASRModelCatalogItem(
                id: "asr-fr-de",
                filename: "fr-de.tzf",
                displayName: "TinyASR FR / DE",
                subtitle: "French, German",
                languages: ["fr", "de"],
                approxSizeMB: 30.8,
                downloadURL: hfURL("fr-de.tzf.gz"),
                category: .asr,
                isSwitchableASR: true
            ),
            ASRModelCatalogItem(
                id: "asr-pl-cs-sk",
                filename: "pl-cs-sk.tzf",
                displayName: "TinyASR PL / CS / SK",
                subtitle: "Polish, Czech, Slovak",
                languages: ["pl", "cs", "sk"],
                approxSizeMB: 30.3,
                downloadURL: hfURL("pl-cs-sk.tzf.gz"),
                category: .asr,
                isSwitchableASR: true
            ),
            ASRModelCatalogItem(
                id: "asr-nl-sv-no-da-is-af",
                filename: "nl-sv-no-da-is-af.tzf",
                displayName: "TinyASR Nordic & Dutch",
                subtitle: "Dutch, Swedish, Norwegian, Danish, Icelandic, Afrikaans",
                languages: ["nl", "sv", "no", "da", "is", "af"],
                approxSizeMB: 36.5,
                downloadURL: hfURL("nl-sv-no-da-is-af.tzf.gz"),
                category: .asr,
                isSwitchableASR: true
            ),
            ASRModelCatalogItem(
                id: "asr-tr-az",
                filename: "tr-az.tzf",
                displayName: "TinyASR TR / AZ",
                subtitle: "Turkish, Azerbaijani",
                languages: ["tr", "az"],
                approxSizeMB: 29.9,
                downloadURL: hfURL("tr-az.tzf.gz"),
                category: .asr,
                isSwitchableASR: true
            ),
            ASRModelCatalogItem(
                id: "asr-ja",
                filename: "ja.tzf",
                displayName: "TinyASR Japanese",
                subtitle: "Japanese (Kanji + Kana)",
                languages: ["ja"],
                approxSizeMB: 37.0,
                downloadURL: hfURL("ja.tzf.gz"),
                category: .asr,
                isSwitchableASR: true
            ),
            ASRModelCatalogItem(
                id: "asr-ko",
                filename: "ko.tzf",
                displayName: "TinyASR Korean",
                subtitle: "Korean",
                languages: ["ko"],
                approxSizeMB: 36.0,
                downloadURL: hfURL("ko.tzf.gz"),
                category: .asr,
                isSwitchableASR: true
            ),
            ASRModelCatalogItem(
                id: "asr-zh",
                filename: "zh.tzf",
                displayName: "TinyASR Chinese",
                subtitle: "Chinese (Simplified & Traditional)",
                languages: ["zh"],
                approxSizeMB: 35.5,
                downloadURL: hfURL("zh.tzf.gz"),
                category: .asr,
                isSwitchableASR: true
            ),
            ASRModelCatalogItem(
                id: "asr-ar",
                filename: "ar.tzf",
                displayName: "TinyASR Arabic",
                subtitle: "Arabic",
                languages: ["ar"],
                approxSizeMB: 29.8,
                downloadURL: hfURL("ar.tzf.gz"),
                category: .asr,
                isSwitchableASR: true
            ),
            ASRModelCatalogItem(
                id: "asr-hi-mr-ur",
                filename: "hi-mr-ur.tzf",
                displayName: "TinyASR HI / MR / UR",
                subtitle: "Hindi, Marathi, Urdu",
                languages: ["hi", "mr", "ur"],
                approxSizeMB: 30.4,
                downloadURL: hfURL("hi-mr-ur.tzf.gz"),
                category: .asr,
                isSwitchableASR: true
            ),
            ASRModelCatalogItem(
                id: "asr-ka-hy",
                filename: "ka-hy.tzf",
                displayName: "TinyASR KA / HY",
                subtitle: "Georgian, Armenian",
                languages: ["ka", "hy"],
                approxSizeMB: 35.1,
                downloadURL: hfURL("ka-hy.tzf.gz"),
                category: .asr,
                isSwitchableASR: true
            ),
            ASRModelCatalogItem(
                id: "asr-kk-ky",
                filename: "kk-ky.tzf",
                displayName: "TinyASR KK / KY",
                subtitle: "Kazakh, Kyrgyz",
                languages: ["kk", "ky"],
                approxSizeMB: 36.0,
                downloadURL: hfURL("kk-ky.tzf.gz"),
                category: .asr,
                isSwitchableASR: true
            ),
            ASRModelCatalogItem(
                id: "asr-uz",
                filename: "uz.tzf",
                displayName: "TinyASR Uzbek",
                subtitle: "Uzbek (Latin, Cyrillic, Mixed)",
                languages: ["uz"],
                approxSizeMB: 32.6,
                downloadURL: hfURL("uz.tzf.gz"),
                category: .asr,
                isSwitchableASR: true
            ),
            // Core supporting models
            ASRModelCatalogItem(
                id: "vad-silero",
                filename: "silero_vad.onnx",
                displayName: "Silero VAD",
                subtitle: "Voice activity detection (required for TinyASR)",
                languages: [],
                approxSizeMB: 1.9,
                downloadURL: hfURL("silero_vad.onnx.gz"),
                category: .vad,
                isSwitchableASR: false
            ),
            ASRModelCatalogItem(
                id: "lid-tinylid",
                filename: "tinylid.bin",
                displayName: "TinyLID (Auto Language ID)",
                subtitle: "78-language spoken language identification",
                languages: [],
                approxSizeMB: 3.9,
                downloadURL: hfURL("tinylid.bin.gz"),
                category: .lid,
                isSwitchableASR: false
            ),
            ASRModelCatalogItem(
                id: "para-tinypar",
                filename: "tinypar.tpar",
                displayName: "TinyPar Paragraph Splitter",
                subtitle: "Automatic paragraph segmentation for long speech",
                languages: [],
                approxSizeMB: 0.7,
                downloadURL: hfURL("tinypar.tpar.gz"),
                category: .para,
                isSwitchableASR: false
            ),
            ASRModelCatalogItem(
                id: "diarization-wespeaker",
                filename: "diarization",
                displayName: "WeSpeaker CoreML",
                subtitle: "Speaker diarization embeddings (FBank + Embedding CoreML)",
                languages: [],
                approxSizeMB: 18.0,
                downloadURL: nil,
                category: .diarization,
                isSwitchableASR: false
            ),
            ASRModelCatalogItem(
                id: "semantic-e5-small",
                filename: "semantic",
                displayName: "MultilingualE5Small CoreML",
                subtitle: "Local semantic embeddings for Live Mode intent routing",
                languages: [],
                approxSizeMB: 230.0,
                downloadURL: nil,
                category: .semantic,
                isSwitchableASR: false
            )
        ]
    }()

    /// Returns ordered, deduplicated search directories for model files.
    public static func candidateDirectories(preferredDir: String? = nil) -> [String] {
        var rawCandidates: [String] = []
        if let preferredDir, !preferredDir.isEmpty {
            rawCandidates.append(preferredDir)
        }
        if let envDir = ProcessInfo.processInfo.environment["MEMEET_MODELS_DIR"], !envDir.isEmpty {
            rawCandidates.append(envDir)
        }
        rawCandidates.append(appSupportModelsDir.path)
        if let bundleModels = Bundle.main.resourceURL?.appendingPathComponent("models").path {
            rawCandidates.append(bundleModels)
        }

        // Dev / SwiftPM run locations
        let cwd = FileManager.default.currentDirectoryPath
        rawCandidates.append((cwd as NSString).appendingPathComponent("models"))

        let execDir = (Bundle.main.executablePath as NSString?)?.deletingLastPathComponent ?? cwd
        var probe = URL(fileURLWithPath: execDir)
        for _ in 0..<5 {
            rawCandidates.append(probe.appendingPathComponent("models").path)
            probe.deleteLastPathComponent()
        }

        var seen = Set<String>()
        var deduped: [String] = []
        for dir in rawCandidates {
            let normalized = URL(fileURLWithPath: dir).standardizedFileURL.path
            if seen.insert(normalized).inserted {
                deduped.append(normalized)
            }
        }
        return deduped
    }

    /// Searches Application Support, Bundle Resources, and local dev repository paths for TinyASR models.
    /// Supports composite resolution: e.g., a user-downloaded `.tzf` in `appSupportModelsDir` paired with
    /// `silero_vad.onnx`, `tinylid.bin`, `tinypar.tpar`, and CoreML models from the app bundle.
    public static func locateModels(preferredDir: String? = nil, asrFile: String = "en-ru-uk.tzf") -> ModelPaths? {
        let fm = FileManager.default
        let candidates = candidateDirectories(preferredDir: preferredDir)

        func firstExistingFile(_ relativePath: String) -> String? {
            for dir in candidates {
                let candidate = URL(fileURLWithPath: dir).appendingPathComponent(relativePath).path
                if fm.fileExists(atPath: candidate) {
                    return candidate
                }
            }
            return nil
        }

        func firstExistingPair(_ relA: String, _ relB: String) -> (String, String)? {
            for dir in candidates {
                let base = URL(fileURLWithPath: dir)
                let pathA = base.appendingPathComponent(relA).path
                let pathB = base.appendingPathComponent(relB).path
                if fm.fileExists(atPath: pathA) && fm.fileExists(atPath: pathB) {
                    return (pathA, pathB)
                }
            }
            return nil
        }

        guard let asrPath = firstExistingFile(asrFile),
              let vadPath = firstExistingFile("silero_vad.onnx") else {
            return nil
        }

        let paraPath = firstExistingFile("tinypar.tpar")
        let lidPath = firstExistingFile("tinylid.bin")
        let diarPair = firstExistingPair("diarization/FBank.mlmodelc", "diarization/Embedding.mlmodelc")
        let semanticPair = firstExistingPair("semantic/MultilingualE5Small.mlmodelc", "semantic/tokenizer.json")
        let directory = URL(fileURLWithPath: asrPath).deletingLastPathComponent().path

        return ModelPaths(
            directory: directory,
            asrPath: asrPath,
            vadPath: vadPath,
            paraPath: paraPath,
            lidPath: lidPath,
            fbankModelPath: diarPair?.0,
            embeddingModelPath: diarPair?.1,
            semanticModelPath: semanticPair?.0,
            semanticTokenizerPath: semanticPair?.1
        )
    }

    /// Inspects all catalog items across candidate directories (App Support, Bundle Resources, dev `models/`)
    /// and reports installation status, resolved path, actual disk footprint, and active flag.
    public static func inspectCatalog(
        preferredDir: String? = nil,
        activeASRFile: String = "en-ru-uk.tzf"
    ) -> [InstalledModelInfo] {
        let fm = FileManager.default
        let candidates = candidateDirectories(preferredDir: preferredDir)

        return catalog.map { item in
            var foundPath: String?
            for dir in candidates {
                let base = URL(fileURLWithPath: dir)
                switch item.category {
                case .diarization:
                    let diarDir = base.appendingPathComponent("diarization")
                    let fbank = diarDir.appendingPathComponent("FBank.mlmodelc").path
                    let emb = diarDir.appendingPathComponent("Embedding.mlmodelc").path
                    if fm.fileExists(atPath: fbank) && fm.fileExists(atPath: emb) {
                        foundPath = diarDir.path
                    }
                case .semantic:
                    let semDir = base.appendingPathComponent("semantic")
                    let model = semDir.appendingPathComponent("MultilingualE5Small.mlmodelc").path
                    let tok = semDir.appendingPathComponent("tokenizer.json").path
                    if fm.fileExists(atPath: model) && fm.fileExists(atPath: tok) {
                        foundPath = semDir.path
                    }
                case .asr, .vad, .lid, .para:
                    let filePath = base.appendingPathComponent(item.filename).path
                    if fm.fileExists(atPath: filePath) {
                        foundPath = filePath
                    }
                }
                if foundPath != nil {
                    break
                }
            }

            let isInstalled = foundPath != nil
            let diskBytes: Int64 = foundPath.map { computeDiskBytes(atPath: $0) } ?? 0
            let isActive: Bool
            if item.category == .asr {
                isActive = isInstalled && item.filename == activeASRFile
            } else {
                isActive = isInstalled
            }

            return InstalledModelInfo(
                item: item,
                isInstalled: isInstalled,
                installedPath: foundPath,
                diskBytes: diskBytes,
                isActive: isActive
            )
        }
    }

    /// Downloads a catalog model into `directory` (defaulting to `appSupportModelsDir`),
    /// reporting progress in `0.0...1.0`, decompressing `.gz` archives via a `.part` temp file,
    /// and atomically moving the completed model into place.
    public static func downloadModel(
        _ item: ASRModelCatalogItem,
        to directory: URL = appSupportModelsDir,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        guard let sourceURL = item.downloadURL else {
            throw ModelManagerError.noDownloadURL(item.displayName)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let destinationURL = directory.appendingPathComponent(item.filename)
        let uniqueSuffix = UUID().uuidString.prefix(8)
        let isGzipped = sourceURL.pathExtension.lowercased() == "gz"
        let downloadPartURL = directory.appendingPathComponent("\(item.filename).\(uniqueSuffix).part")
        let unpackedPartURL = directory.appendingPathComponent("\(item.filename).\(uniqueSuffix).unpack.part")

        defer {
            try? fm.removeItem(at: downloadPartURL)
            try? fm.removeItem(at: unpackedPartURL)
        }

        onProgress(0.0)
        let expectedFallbackBytes = max(Int64(item.approxSizeMB * 1_048_576), 1)

        if sourceURL.isFileURL {
            // Fast local file copy path (also enables offline unit testing).
            let rawData = try Data(contentsOf: sourceURL)
            try rawData.write(to: downloadPartURL, options: .atomic)
            onProgress(isGzipped ? 0.90 : 0.98)
        } else {
            let progressScale = isGzipped ? 0.92 : 0.98
            let downloader = _ModelStreamDownloader(
                destinationURL: downloadPartURL,
                expectedFallbackBytes: expectedFallbackBytes,
                progressScale: progressScale,
                onProgress: onProgress
            )
            try await downloader.download(from: sourceURL)
        }

        try Task.checkCancellation()

        let finalTempURL: URL
        if isGzipped {
            try gunzipFile(source: downloadPartURL, destination: unpackedPartURL)
            onProgress(0.98)
            finalTempURL = unpackedPartURL
        } else {
            finalTempURL = downloadPartURL
        }

        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: finalTempURL)
        } else {
            try fm.moveItem(at: finalTempURL, to: destinationURL)
        }

        onProgress(1.0)
        return destinationURL
    }

    /// Deletes a user-downloaded model from `directory` (defaulting to `appSupportModelsDir`).
    /// Safely refuses to delete read-only resources inside the application bundle.
    public static func deleteModel(
        _ item: ASRModelCatalogItem,
        in directory: URL = appSupportModelsDir
    ) throws {
        let fm = FileManager.default
        let standardizedDir = directory.standardizedFileURL.resolvingSymlinksInPath().path
        let bundleURL = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        let isAppBundle = bundleURL.pathExtension.lowercased() == "app"

        if standardizedDir.contains(".app/") || standardizedDir.hasSuffix(".app") {
            throw ModelManagerError.cannotDeleteBundledModel(item.displayName)
        }
        if isAppBundle {
            let bundlePath = bundleURL.path
            if standardizedDir == bundlePath || standardizedDir.hasPrefix(bundlePath + "/") {
                throw ModelManagerError.cannotDeleteBundledModel(item.displayName)
            }
        }

        let targetURL = directory.appendingPathComponent(item.filename)
        guard fm.fileExists(atPath: targetURL.path) else {
            if isAppBundle,
               let bundleModels = Bundle.main.resourceURL?.appendingPathComponent("models"),
               fm.fileExists(atPath: bundleModels.appendingPathComponent(item.filename).path) {
                throw ModelManagerError.cannotDeleteBundledModel(item.displayName)
            }
            throw ModelManagerError.modelNotFoundInDirectory(targetURL.path)
        }

        try fm.removeItem(at: targetURL)
    }

    // MARK: - Private Helpers

    private static func computeDiskBytes(atPath path: String) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }

        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }

        var total: Int64 = 0
        let url = URL(fileURLWithPath: path)
        if let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                   values.isRegularFile == true,
                   let size = values.fileSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    /// Streams and decompresses an RFC 1952 `.gz` file into `destination` using Apple's `Compression` framework.
    public static func gunzipFile(source: URL, destination: URL) throws {
        let inputHandle = try FileHandle(forReadingFrom: source)
        defer { try? inputHandle.close() }

        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        guard fm.createFile(atPath: destination.path, contents: nil) else {
            throw ModelManagerError.decompressionFailed("Cannot create destination file \(destination.path)")
        }
        let outputHandle = try FileHandle(forWritingTo: destination)
        defer { try? outputHandle.close() }

        // Read RFC 1952 gzip header (minimum 10 bytes)
        guard let header = try inputHandle.read(upToCount: 10), header.count == 10 else {
            throw ModelManagerError.decompressionFailed("File is too small to be a valid gzip archive")
        }
        guard header[0] == 0x1F, header[1] == 0x8B else {
            throw ModelManagerError.decompressionFailed("Invalid gzip magic header")
        }
        guard header[2] == 0x08 else {
            throw ModelManagerError.decompressionFailed("Unsupported gzip compression method \(header[2])")
        }
        let flags = header[3]

        func readExactBytes(_ count: Int) throws -> Data {
            guard let chunk = try inputHandle.read(upToCount: count), chunk.count == count else {
                throw ModelManagerError.decompressionFailed("Truncated gzip header")
            }
            return chunk
        }

        func skipNullTerminatedString() throws {
            while true {
                guard let b = try inputHandle.read(upToCount: 1), b.count == 1 else {
                    throw ModelManagerError.decompressionFailed("Unterminated string in gzip header")
                }
                if b[0] == 0 { break }
            }
        }

        if (flags & 0x04) != 0 { // FEXTRA
            let lenData = try readExactBytes(2)
            let xlen = Int(lenData[0]) | (Int(lenData[1]) << 8)
            _ = try readExactBytes(xlen)
        }
        if (flags & 0x08) != 0 { // FNAME
            try skipNullTerminatedString()
        }
        if (flags & 0x10) != 0 { // FCOMMENT
            try skipNullTerminatedString()
        }
        if (flags & 0x02) != 0 { // FHCRC
            _ = try readExactBytes(2)
        }

        let dummyPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyPtr.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummyPtr,
            dst_size: 0,
            src_ptr: dummyPtr,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ModelManagerError.decompressionFailed("Unable to initialize zlib decoder")
        }
        defer { compression_stream_destroy(&stream) }

        let bufferSize = 65_536
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { dstBuffer.deallocate() }

        var finished = false
        while !finished {
            try Task.checkCancellation()
            let inputChunk = try inputHandle.read(upToCount: bufferSize) ?? Data()
            let isEOF = inputChunk.isEmpty
            let processFlags: Int32 = isEOF ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0

            try inputChunk.withUnsafeBytes { rawBuf in
                let basePtr = rawBuf.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(dummyPtr)
                stream.src_ptr = basePtr
                stream.src_size = inputChunk.count

                while true {
                    stream.dst_ptr = dstBuffer
                    stream.dst_size = bufferSize

                    let status = compression_stream_process(&stream, processFlags)
                    let produced = bufferSize - stream.dst_size
                    if produced > 0 {
                        let outData = Data(bytesNoCopy: dstBuffer, count: produced, deallocator: .none)
                        try outputHandle.write(contentsOf: outData)
                    }

                    switch status {
                    case COMPRESSION_STATUS_OK:
                        if stream.src_size == 0 && stream.dst_size > 0 {
                            return
                        }
                    case COMPRESSION_STATUS_END:
                        finished = true
                        return
                    case COMPRESSION_STATUS_ERROR:
                        throw ModelManagerError.decompressionFailed("Corrupted gzip deflate stream")
                    default:
                        throw ModelManagerError.decompressionFailed("Unexpected compression status \(status.rawValue)")
                    }
                }
            }

            if isEOF && !finished {
                throw ModelManagerError.decompressionFailed("Unexpected end of gzip stream")
            }
        }
    }
}

private final class _ModelStreamDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let expectedFallbackBytes: Int64
    private let progressScale: Double
    private let onProgress: @Sendable (Double) -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private var activeTask: URLSessionDownloadTask?
    private var lastReportedFraction: Double = -1

    init(
        destinationURL: URL,
        expectedFallbackBytes: Int64,
        progressScale: Double,
        onProgress: @escaping @Sendable (Double) -> Void
    ) {
        self.destinationURL = destinationURL
        self.expectedFallbackBytes = expectedFallbackBytes
        self.progressScale = progressScale
        self.onProgress = onProgress
    }

    func download(from url: URL) async throws {
        var request = URLRequest(url: url)
        request.timeoutInterval = 300
        request.cachePolicy = .reloadIgnoringLocalCacheData

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock()
                self.continuation = cont
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 60
                config.timeoutIntervalForResource = 600
                let urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                self.session = urlSession
                let task = urlSession.downloadTask(with: request)
                self.activeTask = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func cancel() {
        lock.lock()
        let task = activeTask
        let urlSession = session
        lock.unlock()
        task?.cancel()
        urlSession?.invalidateAndCancel()
    }

    private func finish(with result: Result<Void, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let urlSession = session
        session = nil
        activeTask = nil
        lock.unlock()

        urlSession?.finishTasksAndInvalidate()
        switch result {
        case .success:
            cont?.resume()
        case .failure(let error):
            cont?.resume(throwing: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedFallbackBytes
        let rawFraction = min(max(Double(totalBytesWritten) / Double(max(total, 1)), 0.0), 1.0)
        let scaled = min(rawFraction * progressScale, progressScale)

        lock.lock()
        let shouldReport = (scaled - lastReportedFraction) >= 0.01 || scaled >= progressScale
        if shouldReport {
            lastReportedFraction = scaled
        }
        lock.unlock()

        if shouldReport {
            onProgress(scaled)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            let urlStr = downloadTask.originalRequest?.url?.absoluteString ?? ""
            finish(with: .failure(ModelManagerError.httpError(http.statusCode, urlStr)))
            return
        }

        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: location, to: destinationURL)
            onProgress(progressScale)
            finish(with: .success(()))
        } catch {
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(with: .failure(error))
        }
    }
}
