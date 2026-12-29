import AppKit
import Foundation
import MeMeetCore
import Observation

@Observable @MainActor
final class ModelAndUpdateStore {
    // MARK: - Persistence Keys & Defaults

    private static let activeASRModelFileKey = "memeet.asr.activeModelFile"
    private static let asrBackendKindKey = "memeet.asr.backendKind"
    private static let whisperConfigKey = "memeet.asr.whisperConfig"
    private static let autoCheckUpdatesKey = "memeet.updates.autoCheck"
    private static let defaultASRModelFile = "en-ru-uk.tzf"

    // MARK: - Model Manager State

    var catalog: [InstalledModelInfo] = []

    var activeASRModelFile: String {
        didSet {
            guard !previewMode, !suppressSideEffects, activeASRModelFile != oldValue else { return }
            UserDefaults.standard.set(activeASRModelFile, forKey: Self.activeASRModelFileKey)
            refreshCatalog(preferredDir: lastPreferredDir)
            onActiveModelOrBackendChanged?()
        }
    }

    var asrBackendKind: ASRBackendKind {
        didSet {
            guard !previewMode, !suppressSideEffects, asrBackendKind != oldValue else { return }
            UserDefaults.standard.set(asrBackendKind.rawValue, forKey: Self.asrBackendKindKey)
            onActiveModelOrBackendChanged?()
        }
    }

    var whisperConfig: WhisperHTTPASRConfig {
        didSet {
            guard !previewMode, !suppressSideEffects, whisperConfig != oldValue else { return }
            if let data = try? JSONEncoder().encode(whisperConfig) {
                UserDefaults.standard.set(data, forKey: Self.whisperConfigKey)
            }
        }
    }

    var downloadProgressById: [String: Double] = [:]
    var modelActionError: String?
    var whisperTestStatus: String?
    var isTestingWhisper: Bool = false

    // MARK: - Launch at Login State

    var launchAtLoginEnabled: Bool = false
    var launchAtLoginSupported: Bool = false
    var launchAtLoginStatusText: String = ""
    var launchAtLoginError: String?

    // MARK: - Updates State

    var currentVersion: String
    var isCheckingUpdates: Bool = false
    var updateStatusText: String?
    var availableRelease: AppReleaseInfo?
    var showUpdateSheet: Bool = false

    var autoCheckUpdatesOnLaunch: Bool {
        didSet {
            guard !previewMode, !suppressSideEffects, autoCheckUpdatesOnLaunch != oldValue else { return }
            UserDefaults.standard.set(autoCheckUpdatesOnLaunch, forKey: Self.autoCheckUpdatesKey)
        }
    }

    // MARK: - Callbacks

    @ObservationIgnored
    var onActiveModelOrBackendChanged: (() -> Void)?

    // MARK: - Private Runtime State

    @ObservationIgnored
    private let previewMode: Bool
    @ObservationIgnored
    private var suppressSideEffects: Bool = false
    @ObservationIgnored
    private var lastPreferredDir: String?
    @ObservationIgnored
    private var downloadTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    private var whisperTestTask: Task<Void, Never>?
    @ObservationIgnored
    private var updateCheckTask: Task<Void, Never>?

    // MARK: - Init

    init(previewMode: Bool = false) {
        self.previewMode = previewMode
        self.currentVersion = UpdateChecker.currentAppVersion

        if previewMode {
            self.activeASRModelFile = Self.defaultASRModelFile
            self.asrBackendKind = .tinyASR
            self.whisperConfig = WhisperHTTPASRConfig()
            self.autoCheckUpdatesOnLaunch = true
            populatePreviewData()
        } else {
            let defaults = UserDefaults.standard

            if let savedModel = defaults.string(forKey: Self.activeASRModelFileKey),
               !savedModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.activeASRModelFile = savedModel
            } else {
                self.activeASRModelFile = Self.defaultASRModelFile
            }

            if let savedBackendRaw = defaults.string(forKey: Self.asrBackendKindKey),
               let parsedBackend = ASRBackendKind(rawValue: savedBackendRaw) {
                self.asrBackendKind = parsedBackend
            } else {
                self.asrBackendKind = .tinyASR
            }

            if let savedWhisperData = defaults.data(forKey: Self.whisperConfigKey),
               let decodedConfig = try? JSONDecoder().decode(WhisperHTTPASRConfig.self, from: savedWhisperData) {
                self.whisperConfig = decodedConfig
            } else {
                self.whisperConfig = WhisperHTTPASRConfig()
            }

            if let savedAutoCheck = defaults.object(forKey: Self.autoCheckUpdatesKey) as? Bool {
                self.autoCheckUpdatesOnLaunch = savedAutoCheck
            } else {
                self.autoCheckUpdatesOnLaunch = true
            }

            refreshCatalog()
            refreshLaunchAtLogin()
        }
    }

    // MARK: - Model Manager Actions

    func refreshCatalog(preferredDir: String? = nil) {
        if let preferredDir {
            lastPreferredDir = preferredDir
        }
        guard !previewMode else { return }
        catalog = ModelManager.inspectCatalog(
            preferredDir: preferredDir ?? lastPreferredDir,
            activeASRFile: activeASRModelFile
        )
    }

    func downloadModel(_ item: ASRModelCatalogItem) {
        modelActionError = nil
        let modelId = item.id
        guard downloadTasks[modelId] == nil else { return }

        downloadProgressById[modelId] = 0.0
        let targetDir = ModelManager.appSupportModelsDir

        let task = Task { [weak self] in
            do {
                _ = try await ModelManager.downloadModel(item, to: targetDir) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.downloadTasks[modelId] != nil else { return }
                        self.downloadProgressById[modelId] = min(max(progress, 0.0), 1.0)
                    }
                }
                guard let self else { return }
                self.downloadTasks.removeValue(forKey: modelId)
                self.downloadProgressById.removeValue(forKey: modelId)
                self.refreshCatalog(preferredDir: self.lastPreferredDir)
            } catch is CancellationError {
                guard let self else { return }
                self.downloadTasks.removeValue(forKey: modelId)
                self.downloadProgressById.removeValue(forKey: modelId)
            } catch {
                guard let self else { return }
                self.downloadTasks.removeValue(forKey: modelId)
                self.downloadProgressById.removeValue(forKey: modelId)
                if (error as NSError).code == NSURLErrorCancelled {
                    return
                }
                self.modelActionError = error.localizedDescription
            }
        }
        downloadTasks[modelId] = task
    }

    func cancelDownload(modelId: String) {
        downloadTasks.removeValue(forKey: modelId)?.cancel()
        downloadProgressById.removeValue(forKey: modelId)
    }

    func deleteModel(_ item: ASRModelCatalogItem) {
        modelActionError = nil
        cancelDownload(modelId: item.id)

        do {
            try ModelManager.deleteModel(item)
            let deletedActiveASR = (item.category == .asr && activeASRModelFile == item.filename)
            if deletedActiveASR && activeASRModelFile != Self.defaultASRModelFile {
                suppressSideEffects = true
                activeASRModelFile = Self.defaultASRModelFile
                suppressSideEffects = false
                if !previewMode {
                    UserDefaults.standard.set(activeASRModelFile, forKey: Self.activeASRModelFileKey)
                }
                refreshCatalog(preferredDir: lastPreferredDir)
                if !previewMode {
                    onActiveModelOrBackendChanged?()
                }
            } else {
                refreshCatalog(preferredDir: lastPreferredDir)
            }
        } catch {
            modelActionError = error.localizedDescription
        }
    }

    func activateASRModel(_ item: ASRModelCatalogItem) {
        modelActionError = nil
        if activeASRModelFile != item.filename {
            suppressSideEffects = true
            activeASRModelFile = item.filename
            suppressSideEffects = false
            if !previewMode {
                UserDefaults.standard.set(activeASRModelFile, forKey: Self.activeASRModelFileKey)
            }
        }

        if previewMode {
            catalog = catalog.map { info in
                let isActive = info.item.category == .asr
                    ? (info.isInstalled && info.item.filename == activeASRModelFile)
                    : info.isInstalled
                return InstalledModelInfo(
                    item: info.item,
                    isInstalled: info.isInstalled,
                    installedPath: info.installedPath,
                    diskBytes: info.diskBytes,
                    isActive: isActive
                )
            }
        } else {
            refreshCatalog(preferredDir: lastPreferredDir)
            onActiveModelOrBackendChanged?()
        }
    }

    func testWhisperConnection() {
        whisperTestTask?.cancel()
        isTestingWhisper = true
        whisperTestStatus = L10n.tr(
            "Testing connection...",
            ru: "Проверка подключения..."
        )

        let configSnapshot = whisperConfig
        let task = Task { [weak self] in
            do {
                let engine = WhisperHTTPASREngine(config: configSnapshot)
                let status = try await engine.testConnection()
                guard let self, !Task.isCancelled else { return }
                self.whisperTestStatus = status
                self.isTestingWhisper = false
                self.whisperTestTask = nil
            } catch is CancellationError {
                guard let self else { return }
                if self.whisperTestTask == nil {
                    self.isTestingWhisper = false
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.whisperTestStatus = L10n.tr(
                    "Connection failed: \(error.localizedDescription)",
                    ru: "Ошибка подключения: \(error.localizedDescription)"
                )
                self.isTestingWhisper = false
                self.whisperTestTask = nil
            }
        }
        whisperTestTask = task
    }

    // MARK: - Launch at Login

    func refreshLaunchAtLogin() {
        guard !previewMode else { return }
        launchAtLoginSupported = LaunchAtLoginManager.isSupportedInCurrentEnvironment
        launchAtLoginEnabled = LaunchAtLoginManager.isEnabled
        launchAtLoginStatusText = LaunchAtLoginManager.statusText
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        if previewMode {
            launchAtLoginSupported = true
            launchAtLoginEnabled = enabled
            launchAtLoginStatusText = enabled
                ? L10n.tr("Enabled", ru: "Включено")
                : L10n.tr("Off", ru: "Выключено")
            return
        }

        do {
            try LaunchAtLoginManager.setEnabled(enabled)
        } catch {
            launchAtLoginError = error.localizedDescription
        }
        refreshLaunchAtLogin()
    }

    // MARK: - Update Checker

    func checkForUpdates(silentIfUpToDate: Bool = false) {
        guard !isCheckingUpdates else { return }
        updateCheckTask?.cancel()
        isCheckingUpdates = true
        if !silentIfUpToDate {
            updateStatusText = L10n.tr(
                "Checking for updates...",
                ru: "Проверка обновлений..."
            )
        }

        let versionSnapshot = currentVersion
        updateCheckTask = Task { [weak self] in
            do {
                let result = try await UpdateChecker.checkLatestRelease(currentVersion: versionSnapshot)
                guard let self, !Task.isCancelled else { return }
                switch result {
                case .updateAvailable(let release):
                    self.availableRelease = release
                    self.updateStatusText = L10n.tr(
                        "Update available: \(release.tagName)",
                        ru: "Доступно обновление: \(release.tagName)"
                    )
                    self.showUpdateSheet = true
                case .upToDate(let current, _):
                    self.availableRelease = nil
                    if !silentIfUpToDate {
                        self.updateStatusText = L10n.tr(
                            "Up to date (v\(current))",
                            ru: "Актуальная версия (v\(current))"
                        )
                    }
                }
                self.isCheckingUpdates = false
                self.updateCheckTask = nil
            } catch is CancellationError {
                guard let self else { return }
                self.isCheckingUpdates = false
                self.updateCheckTask = nil
            } catch {
                guard let self, !Task.isCancelled else { return }
                if !silentIfUpToDate {
                    self.updateStatusText = L10n.tr(
                        "Update check failed: \(error.localizedDescription)",
                        ru: "Не удалось проверить обновления: \(error.localizedDescription)"
                    )
                }
                self.isCheckingUpdates = false
                self.updateCheckTask = nil
            }
        }
    }

    func openReleasePage() {
        guard let url = availableRelease?.dmgDownloadURL ?? availableRelease?.htmlURL else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Preview / Snapshot Fixture

    func populatePreviewData() {
        suppressSideEffects = true
        activeASRModelFile = Self.defaultASRModelFile
        asrBackendKind = .tinyASR
        whisperConfig = WhisperHTTPASRConfig()
        autoCheckUpdatesOnLaunch = true
        suppressSideEffects = false

        let bundleModelsBase = "/Applications/MeMeet.app/Contents/Resources/models"
        let previewCatalogIds: [String] = [
            "asr-en-ru-uk",
            "asr-en-es-it-pt",
            "asr-fr-de",
            "asr-pl-cs-sk",
            "asr-ja",
            "vad-silero",
            "lid-tinylid",
            "para-tinypar",
            "diarization-wespeaker",
            "semantic-e5-small"
        ]
        let installedIds: Set<String> = [
            "asr-en-ru-uk",
            "vad-silero",
            "lid-tinylid",
            "para-tinypar",
            "diarization-wespeaker",
            "semantic-e5-small"
        ]

        let catalogById = Dictionary(uniqueKeysWithValues: ModelManager.catalog.map { ($0.id, $0) })
        catalog = previewCatalogIds.compactMap { id -> InstalledModelInfo? in
            guard let item = catalogById[id] else { return nil }
            let isInstalled = installedIds.contains(id)
            let diskBytes = isInstalled ? Int64((item.approxSizeMB * 1_048_576.0).rounded()) : 0
            let installedPath = isInstalled ? "\(bundleModelsBase)/\(item.filename)" : nil
            let isActive: Bool
            if item.category == .asr {
                isActive = isInstalled && item.filename == activeASRModelFile
            } else {
                isActive = isInstalled
            }
            return InstalledModelInfo(
                item: item,
                isInstalled: isInstalled,
                installedPath: installedPath,
                diskBytes: diskBytes,
                isActive: isActive
            )
        }

        downloadProgressById = [:]
        modelActionError = nil
        whisperTestStatus = nil
        isTestingWhisper = false

        launchAtLoginSupported = true
        launchAtLoginEnabled = true
        launchAtLoginStatusText = L10n.tr("Enabled", ru: "Включено")
        launchAtLoginError = nil

        currentVersion = "0.4.0"
        isCheckingUpdates = false
        availableRelease = nil
        showUpdateSheet = false
        updateStatusText = L10n.tr("Up to date (v0.4.0)", ru: "Актуальная версия (v0.4.0)")
    }
}
