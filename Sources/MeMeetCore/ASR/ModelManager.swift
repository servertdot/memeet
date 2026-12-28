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
        let para = base.appendingPathComponent("tinypar.tpar").path
        self.paraPath = FileManager.default.fileExists(atPath: para) ? para : nil
        let lid = base.appendingPathComponent("tinylid.bin").path
        self.lidPath = FileManager.default.fileExists(atPath: lid) ? lid : nil

        let diarDir = base.appendingPathComponent("diarization")
        let fbank = diarDir.appendingPathComponent("FBank.mlmodelc").path
        let emb = diarDir.appendingPathComponent("Embedding.mlmodelc").path
        let fm = FileManager.default
        self.fbankModelPath = fm.fileExists(atPath: fbank) ? fbank : nil
        self.embeddingModelPath = fm.fileExists(atPath: emb) ? emb : nil

        let semanticDir = base.appendingPathComponent("semantic")
        let semanticModel = semanticDir.appendingPathComponent("MultilingualE5Small.mlmodelc").path
        let semanticTokenizer = semanticDir.appendingPathComponent("tokenizer.json").path
        self.semanticModelPath = fm.fileExists(atPath: semanticModel) ? semanticModel : nil
        self.semanticTokenizerPath = fm.fileExists(atPath: semanticTokenizer) ? semanticTokenizer : nil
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

public enum ModelManager {
    public static var appSupportModelsDir: URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("MeMeet/models", isDirectory: true)
    }

    /// Searches Bundle Resources, Application Support, and local dev repository paths for tinyasr models.
    public static func locateModels(preferredDir: String? = nil, asrFile: String = "en-ru-uk.tzf") -> ModelPaths? {
        var candidates: [String] = []
        if let preferredDir, !preferredDir.isEmpty {
            candidates.append(preferredDir)
        }
        if let envDir = ProcessInfo.processInfo.environment["MEMEET_MODELS_DIR"], !envDir.isEmpty {
            candidates.append(envDir)
        }
        if let bundleModels = Bundle.main.resourceURL?.appendingPathComponent("models").path {
            candidates.append(bundleModels)
        }
        candidates.append(appSupportModelsDir.path)

        // Dev / SwiftPM run locations
        let cwd = FileManager.default.currentDirectoryPath
        candidates.append((cwd as NSString).appendingPathComponent("models"))

        let execDir = (Bundle.main.executablePath as NSString?)?.deletingLastPathComponent ?? cwd
        var probe = URL(fileURLWithPath: execDir)
        for _ in 0..<5 {
            candidates.append(probe.appendingPathComponent("models").path)
            probe.deleteLastPathComponent()
        }

        for dir in candidates {
            let paths = ModelPaths(directory: dir, asrFile: asrFile)
            if paths.isReady {
                return paths
            }
        }
        return nil
    }
}
