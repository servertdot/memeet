import Foundation

public enum LanguageMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case ru = "ru"
    case en = "en"
    case auto = "auto"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .ru: return "Русский (RU)"
        case .en: return "English (EN)"
        case .auto: return "Авто (RU/EN)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .ru: return "RU"
        case .en: return "EN"
        case .auto: return "AUTO"
        }
    }
}

public enum HotkeyMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case toggle = "toggle"
    case pushToTalk = "pushToTalk"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .toggle: return "Нажал — старт / нажал — стоп"
        case .pushToTalk: return "Удержание (Push-to-Talk)"
        }
    }
}

public enum HotkeyPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case optionSpace = "optionSpace"
    case rightOption = "rightOption"
    case controlSpace = "controlSpace"
    case fnDoubleTap = "fnDoubleTap"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .optionSpace: return "⌥ Option + Space"
        case .rightOption: return "Right ⌥ Option"
        case .controlSpace: return "⌃ Control + Space"
        case .fnDoubleTap: return "Double-tap ⌥ Option"
        }
    }
}

public enum TermSource: String, Codable, Sendable {
    case manual = "manual"
    case autoEdit = "auto_edit"
    case transcriptEdit = "transcript_edit"
    case smartContext = "smart_context"

    public var badgeLabel: String {
        switch self {
        case .manual: return "Вручную"
        case .autoEdit: return "Авто-правка"
        case .transcriptEdit: return "Из текста"
        case .smartContext: return "Контекст"
        }
    }
}

public struct SmartContextSnapshot: Equatable, Sendable {
    public let appName: String
    public let appBundleId: String
    public let windowTitle: String
    public let nearbyText: String
    public let capturedAt: Date

    public init(
        appName: String = "",
        appBundleId: String = "",
        windowTitle: String = "",
        nearbyText: String = "",
        capturedAt: Date = Date()
    ) {
        self.appName = appName
        self.appBundleId = appBundleId
        self.windowTitle = windowTitle
        self.nearbyText = nearbyText
        self.capturedAt = capturedAt
    }

    public var isEmpty: Bool {
        appName.isEmpty && windowTitle.isEmpty && nearbyText.isEmpty
    }
}

public struct DictionaryTerm: Identifiable, Equatable, Sendable {
    public var id: Int64
    public var phrase: String
    public var appBundleId: String?
    public var boostScore: Double
    public var usageCount: Int
    public var source: TermSource
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: Int64 = 0,
        phrase: String,
        appBundleId: String? = nil,
        boostScore: Double = 1.45,
        usageCount: Int = 1,
        source: TermSource = .manual,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.phrase = phrase
        self.appBundleId = appBundleId
        self.boostScore = boostScore
        self.usageCount = usageCount
        self.source = source
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct CorrectionPair: Identifiable, Equatable, Sendable {
    public var id: Int64
    public var wrongText: String
    public var rightText: String
    public var appBundleId: String?
    public var confirmCount: Int
    public var autoApply: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: Int64 = 0,
        wrongText: String,
        rightText: String,
        appBundleId: String? = nil,
        confirmCount: Int = 1,
        autoApply: Bool = true,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.wrongText = wrongText
        self.rightText = rightText
        self.appBundleId = appBundleId
        self.confirmCount = confirmCount
        self.autoApply = autoApply
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct DictationRecord: Identifiable, Equatable, Sendable {
    public var id: Int64
    public var title: String
    public var rawText: String
    public var finalText: String
    public var editedText: String?
    public var appName: String?
    public var appBundleId: String?
    public var windowTitle: String?
    public var language: String
    public var durationMs: Int
    public var contextPhrasesCount: Int
    public var appliedCorrectionsCount: Int
    public var createdAt: Date

    public init(
        id: Int64 = 0,
        title: String,
        rawText: String,
        finalText: String,
        editedText: String? = nil,
        appName: String? = nil,
        appBundleId: String? = nil,
        windowTitle: String? = nil,
        language: String = "ru",
        durationMs: Int = 0,
        contextPhrasesCount: Int = 0,
        appliedCorrectionsCount: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.rawText = rawText
        self.finalText = finalText
        self.editedText = editedText
        self.appName = appName
        self.appBundleId = appBundleId
        self.windowTitle = windowTitle
        self.language = language
        self.durationMs = durationMs
        self.contextPhrasesCount = contextPhrasesCount
        self.appliedCorrectionsCount = appliedCorrectionsCount
        self.createdAt = createdAt
    }

    public var displayText: String {
        if let edited = editedText, !edited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return edited
        }
        return finalText
    }
}

public struct LearningResult: Equatable, Sendable {
    public let learnedTerms: [String]
    public let learnedPairs: [(wrong: String, right: String)]

    public init(learnedTerms: [String], learnedPairs: [(wrong: String, right: String)]) {
        self.learnedTerms = learnedTerms
        self.learnedPairs = learnedPairs
    }

    public var isEmpty: Bool {
        learnedTerms.isEmpty && learnedPairs.isEmpty
    }

    public static func == (lhs: LearningResult, rhs: LearningResult) -> Bool {
        guard lhs.learnedTerms == rhs.learnedTerms,
              lhs.learnedPairs.count == rhs.learnedPairs.count else {
            return false
        }
        return zip(lhs.learnedPairs, rhs.learnedPairs).allSatisfy {
            $0.wrong == $1.wrong && $0.right == $1.right
        }
    }
}
