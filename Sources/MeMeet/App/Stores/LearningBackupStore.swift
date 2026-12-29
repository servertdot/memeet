import AppKit
import Foundation
import MeMeetCore
import Observation
import UniformTypeIdentifiers

@Observable @MainActor
final class LearningBackupStore {
    static let saveLearningClipsKey = "memeet.learning.saveClips"

    var analytics: LearningAnalyticsSnapshot = LearningAnalyticsSnapshot()
    var saveLearningClipsEnabled: Bool {
        didSet {
            guard !isPreviewMode else { return }
            UserDefaults.standard.set(saveLearningClipsEnabled, forKey: Self.saveLearningClipsKey)
        }
    }
    var learningClipsCount: Int = 0
    var learningClipsBytes: Int64 = 0
    var lastBackupMessage: String?
    var lastBackupIsError: Bool = false

    @ObservationIgnored private var database: MeMeetDatabase?
    @ObservationIgnored private var isPreviewMode: Bool

    init(database: MeMeetDatabase?, previewMode: Bool = false) {
        self.database = database
        self.isPreviewMode = previewMode
        self.saveLearningClipsEnabled = previewMode
            ? false
            : UserDefaults.standard.bool(forKey: Self.saveLearningClipsKey)

        if previewMode {
            populatePreviewData()
        } else {
            refresh()
        }
    }

    func configure(database: MeMeetDatabase?) {
        self.database = database
        if !isPreviewMode {
            refresh()
        }
    }

    func refresh() {
        analytics = database?.fetchLearningAnalytics() ?? LearningAnalyticsSnapshot()
        let clipStats = LearningClipsArchive.stats()
        learningClipsCount = clipStats.clipCount
        learningClipsBytes = clipStats.totalBytes
    }

    func exportBackupInteractive(appVersion: String) {
        guard let db = database else {
            lastBackupIsError = true
            lastBackupMessage = L10n.tr(
                "Database is not ready yet.",
                ru: "База данных ещё не инициализирована."
            )
            return
        }

        let panel = NSSavePanel()
        panel.title = L10n.tr("Export Knowledge Backup", ru: "Экспорт резервной копии знаний")
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = Self.defaultBackupFilename()

        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try KnowledgeBackupManager.exportJSON(from: db, appVersion: appVersion)
            try data.write(to: url, options: .atomic)
            let sizeLabel = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
            lastBackupIsError = false
            lastBackupMessage = L10n.tr(
                "Exported backup to \(url.lastPathComponent) (\(sizeLabel)).",
                ru: "Резервная копия сохранена в \(url.lastPathComponent) (\(sizeLabel))."
            )
        } catch {
            lastBackupIsError = true
            lastBackupMessage = L10n.tr(
                "Export failed: \(error.localizedDescription)",
                ru: "Ошибка экспорта: \(error.localizedDescription)"
            )
        }
    }

    func importBackupInteractive(mode: KnowledgeImportMode, onImported: @escaping () -> Void) {
        guard let db = database else {
            lastBackupIsError = true
            lastBackupMessage = L10n.tr(
                "Database is not ready yet.",
                ru: "База данных ещё не инициализирована."
            )
            return
        }

        let panel = NSOpenPanel()
        panel.title = mode == .replace
            ? L10n.tr("Import Knowledge Backup (Replace)", ru: "Импорт базы знаний (Замена)")
            : L10n.tr("Import Knowledge Backup (Merge)", ru: "Импорт базы знаний (Объединение)")
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try Data(contentsOf: url)
            let summary = try KnowledgeBackupManager.importJSON(data, into: db, mode: mode)
            refresh()
            onImported()

            let prefixEn = mode == .replace ? "Replaced" : "Merged"
            let prefixRu = mode == .replace ? "Заменено" : "Объединено"
            lastBackupIsError = false
            lastBackupMessage = L10n.tr(
                "\(prefixEn): \(summary.termsImported) terms, \(summary.correctionsImported) corrections, \(summary.aliasesImported) aliases, \(summary.profilesImported) voice profiles.",
                ru: "\(prefixRu): \(summary.termsImported) терминов, \(summary.correctionsImported) исправлений, \(summary.aliasesImported) алиасов, \(summary.profilesImported) голосовых профилей."
            )
        } catch {
            lastBackupIsError = true
            lastBackupMessage = L10n.tr(
                "Import failed: \(error.localizedDescription)",
                ru: "Ошибка импорта: \(error.localizedDescription)"
            )
        }
    }

    func clearLearningClips() {
        LearningClipsArchive.clearAll()
        let clipStats = LearningClipsArchive.stats()
        learningClipsCount = clipStats.clipCount
        learningClipsBytes = clipStats.totalBytes
        lastBackupIsError = false
        lastBackupMessage = L10n.tr(
            "Cleared archived learning audio clips.",
            ru: "Архив обучающих аудиоклипов очищен."
        )
    }

    func populatePreviewData() {
        isPreviewMode = true
        let now = Date()
        analytics = LearningAnalyticsSnapshot(
            totalDictations: 142,
            manuallyEditedDictations: 19,
            totalAutoCorrectionsApplied: 38,
            dictionaryTermsCount: 24,
            autoLearnedTermsCount: 16,
            correctionRulesCount: 14,
            totalRuleConfirmations: 52,
            learnedAliasesCount: 9,
            speakerProfilesCount: 4,
            topReplacements: [
                CorrectionPair(
                    id: 1,
                    wrongText: "me meet",
                    rightText: "MeMeet",
                    appBundleId: nil,
                    confirmCount: 11,
                    autoApply: true,
                    createdAt: now.addingTimeInterval(-86_400 * 14),
                    updatedAt: now.addingTimeInterval(-3_600 * 2)
                ),
                CorrectionPair(
                    id: 2,
                    wrongText: "tiny asr",
                    rightText: "TinyASR",
                    appBundleId: "com.todesktop.230313mzl4w4u92",
                    confirmCount: 8,
                    autoApply: true,
                    createdAt: now.addingTimeInterval(-86_400 * 11),
                    updatedAt: now.addingTimeInterval(-3_600 * 5)
                ),
                CorrectionPair(
                    id: 3,
                    wrongText: "super base",
                    rightText: "Supabase",
                    appBundleId: nil,
                    confirmCount: 6,
                    autoApply: true,
                    createdAt: now.addingTimeInterval(-86_400 * 9),
                    updatedAt: now.addingTimeInterval(-3_600 * 12)
                ),
                CorrectionPair(
                    id: 4,
                    wrongText: "kube control",
                    rightText: "kubectl",
                    appBundleId: "com.todesktop.230313mzl4w4u92",
                    confirmCount: 5,
                    autoApply: true,
                    createdAt: now.addingTimeInterval(-86_400 * 6),
                    updatedAt: now.addingTimeInterval(-86_400)
                ),
                CorrectionPair(
                    id: 5,
                    wrongText: "swift ui",
                    rightText: "SwiftUI",
                    appBundleId: nil,
                    confirmCount: 4,
                    autoApply: true,
                    createdAt: now.addingTimeInterval(-86_400 * 4),
                    updatedAt: now.addingTimeInterval(-86_400 * 2)
                )
            ],
            appBreakdown: [
                LearningAppBreakdown(appName: "Cursor", dictationsCount: 58, correctionsApplied: 17),
                LearningAppBreakdown(appName: "Slack", dictationsCount: 41, correctionsApplied: 11),
                LearningAppBreakdown(appName: "Telegram", dictationsCount: 27, correctionsApplied: 7),
                LearningAppBreakdown(appName: "Linear", dictationsCount: 16, correctionsApplied: 3)
            ]
        )
        learningClipsCount = 12
        learningClipsBytes = 1_840_000
        lastBackupMessage = nil
        lastBackupIsError = false
    }

    static func defaultBackupFilename(for date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return "MeMeet-Knowledge-Backup-\(formatter.string(from: date)).json"
    }
}
