import Foundation

public enum LanguageMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case ru = "ru"
    case en = "en"
    case auto = "auto"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .ru: return L10n.tr("Russian (RU)", ru: "Русский (RU)")
        case .en: return "English (EN)"
        case .auto: return L10n.tr("Auto (RU/EN)", ru: "Авто (RU/EN)")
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

public struct HotkeyBinding: Codable, Equatable, Hashable, Sendable {
    // Device-dependent macOS IOKit modifier bits (from CGEventFlags.rawValue)
    public static let leftControlMask: UInt64  = 0x0000_0001
    public static let leftShiftMask: UInt64    = 0x0000_0002
    public static let rightShiftMask: UInt64   = 0x0000_0004
    public static let leftCommandMask: UInt64  = 0x0000_0008
    public static let rightCommandMask: UInt64 = 0x0000_0010
    public static let leftOptionMask: UInt64   = 0x0000_0020
    public static let rightOptionMask: UInt64  = 0x0000_0040
    public static let rightControlMask: UInt64 = 0x0000_2000
    public static let rightSideModifierMask: UInt64 = rightCommandMask | rightOptionMask | rightShiftMask | rightControlMask
    public static let allDeviceModifierMask: UInt64 = leftControlMask | rightControlMask | leftShiftMask | rightShiftMask | leftCommandMask | rightCommandMask | leftOptionMask | rightOptionMask

    /// Virtual key code (Carbon kVK_*).
    public var keyCode: UInt16
    /// Carbon/NSEvent modifier bitmask (only cmd/opt/ctrl/shift).
    public var modifierFlagsRaw: UInt
    /// True when the shortcut is a standalone modifier key (e.g. Right Option, Right Command).
    public var isModifierOnly: Bool
    /// Optional device-specific modifier bitmask (e.g. `rightCommandMask` for `Right ⌘ Space`
    /// so it never collides with Raycast/Spotlight on `Left ⌘ Space`).
    public var requiredDeviceModifierMask: UInt64?

    public init(
        keyCode: UInt16,
        modifierFlagsRaw: UInt = 0,
        isModifierOnly: Bool = false,
        requiredDeviceModifierMask: UInt64? = nil
    ) {
        self.keyCode = keyCode
        self.modifierFlagsRaw = modifierFlagsRaw
        self.isModifierOnly = isModifierOnly
        self.requiredDeviceModifierMask = requiredDeviceModifierMask
    }

    public static let defaultPushToTalk = HotkeyBinding(keyCode: 61, modifierFlagsRaw: 0, isModifierOnly: true) // Right ⌥
    public static let defaultToggle = HotkeyBinding(keyCode: 49, modifierFlagsRaw: 1 << 19, isModifierOnly: false) // ⌥ Space
    public static let defaultVoiceCommand = HotkeyBinding(keyCode: 49, modifierFlagsRaw: (1 << 19) | (1 << 17), isModifierOnly: false) // ⌥ ⇧ Space
    public static let defaultLiveAction = HotkeyBinding(keyCode: 49, modifierFlagsRaw: (1 << 18) | (1 << 19), isModifierOnly: false) // ⌃ ⌥ Space
    public static let defaultCancel = HotkeyBinding(keyCode: 53, modifierFlagsRaw: 0, isModifierOnly: false) // Esc

    /// Checks whether a CGEvent (`keyCode`, `flags`) matches this non-modifier combo,
    /// honoring left/right modifier specificity when `requiredDeviceModifierMask` is set.
    public func matchesCombo(keyCode: UInt16, modifierFlagsRaw: UInt, deviceFlagsRaw: UInt64) -> Bool {
        guard !isModifierOnly, self.keyCode == keyCode, self.modifierFlagsRaw == modifierFlagsRaw else {
            return false
        }
        if let required = requiredDeviceModifierMask, required != 0 {
            return (deviceFlagsRaw & required) == required
        }
        return true
    }

    public var displayString: String {
        if isModifierOnly {
            return Self.modifierOnlyLabel(for: keyCode)
        }
        let dev = requiredDeviceModifierMask ?? 0
        var parts: [String] = []
        if (modifierFlagsRaw & (1 << 18)) != 0 {
            parts.append((dev & Self.rightControlMask) != 0 ? "Right ⌃" : ((dev & Self.leftControlMask) != 0 ? "Left ⌃" : "⌃"))
        }
        if (modifierFlagsRaw & (1 << 19)) != 0 {
            parts.append((dev & Self.rightOptionMask) != 0 ? "Right ⌥" : ((dev & Self.leftOptionMask) != 0 ? "Left ⌥" : "⌥"))
        }
        if (modifierFlagsRaw & (1 << 17)) != 0 {
            parts.append((dev & Self.rightShiftMask) != 0 ? "Right ⇧" : ((dev & Self.leftShiftMask) != 0 ? "Left ⇧" : "⇧"))
        }
        if (modifierFlagsRaw & (1 << 20)) != 0 {
            parts.append((dev & Self.rightCommandMask) != 0 ? "Right ⌘" : ((dev & Self.leftCommandMask) != 0 ? "Left ⌘" : "⌘"))
        }
        parts.append(Self.keyLabel(for: keyCode))
        return parts.joined(separator: " ")
    }

    public var carbonModifiers: UInt32 {
        var mods: UInt32 = 0
        if (modifierFlagsRaw & (1 << 20)) != 0 { mods |= 1 << 8 }  // cmdKey (256)
        if (modifierFlagsRaw & (1 << 17)) != 0 { mods |= 1 << 9 }  // shiftKey (512)
        if (modifierFlagsRaw & (1 << 19)) != 0 { mods |= 1 << 11 } // optionKey (2048)
        if (modifierFlagsRaw & (1 << 18)) != 0 { mods |= 1 << 12 } // controlKey (4096)
        return mods
    }

    public static func modifierOnlyLabel(for keyCode: UInt16) -> String {
        switch keyCode {
        case 61: return "Right ⌥"
        case 58: return "Left ⌥"
        case 54: return "Right ⌘"
        case 55: return "Left ⌘"
        case 62: return "Right ⌃"
        case 59: return "Left ⌃"
        case 60: return "Right ⇧"
        case 56: return "Left ⇧"
        case 63: return "Fn"
        default: return "Key \(keyCode)"
        }
    }

    public static func keyLabel(for keyCode: UInt16) -> String {
        switch keyCode {
        case 49: return "Space"
        case 36: return "↩"
        case 48: return "⇥"
        case 51: return "⌫"
        case 53: return "Esc"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 34: return "I"
        case 35: return "P"
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 50: return "`"
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        default: return "#\(keyCode)"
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
        case .manual: return L10n.tr("Manual", ru: "Вручную")
        case .autoEdit: return L10n.tr("Auto-edit", ru: "Авто-правка")
        case .transcriptEdit: return L10n.tr("From transcript", ru: "Из текста")
        case .smartContext: return L10n.tr("Context", ru: "Контекст")
        }
    }
}

public struct SmartContextSnapshot: Equatable, Sendable {
    public let appName: String
    public let appBundleId: String
    public let windowTitle: String
    public let nearbyText: String
    public let selectedText: String
    public let hasEditableInput: Bool
    public let capturedAt: Date

    public init(
        appName: String = "",
        appBundleId: String = "",
        windowTitle: String = "",
        nearbyText: String = "",
        selectedText: String = "",
        hasEditableInput: Bool = false,
        capturedAt: Date = Date()
    ) {
        self.appName = appName
        self.appBundleId = appBundleId
        self.windowTitle = windowTitle
        self.nearbyText = nearbyText
        self.selectedText = selectedText
        self.hasEditableInput = hasEditableInput
        self.capturedAt = capturedAt
    }

    public var isEmpty: Bool {
        appName.isEmpty && windowTitle.isEmpty && nearbyText.isEmpty && selectedText.isEmpty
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

// MARK: - Stage 2: Meetings & Offline/Hybrid LLM Models

public enum MeetingChannel: String, Codable, Sendable {
    case me = "me"
    case remote = "remote"

    public var defaultSpeakerLabel: String {
        switch self {
        case .me: return L10n.tr("Me", ru: "Я")
        case .remote: return L10n.tr("Speaker", ru: "Собеседник")
        }
    }
}

public enum MeetingStatus: String, Codable, Sendable {
    case recording = "recording"
    case completed = "completed"
}

public struct MeetingRecord: Identifiable, Equatable, Sendable {
    public var id: Int64
    public var title: String
    public var startedAt: Date
    public var endedAt: Date?
    public var language: String
    public var contextHint: String
    public var summaryMarkdown: String
    public var status: MeetingStatus
    public var durationMs: Int
    public var segmentCount: Int
    public var previewText: String
    public var audioPath: String?

    public init(
        id: Int64 = 0,
        title: String,
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        language: String = "ru",
        contextHint: String = "",
        summaryMarkdown: String = "",
        status: MeetingStatus = .recording,
        durationMs: Int = 0,
        segmentCount: Int = 0,
        previewText: String = "",
        audioPath: String? = nil
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.language = language
        self.contextHint = contextHint
        self.summaryMarkdown = summaryMarkdown
        self.status = status
        self.durationMs = durationMs
        self.segmentCount = segmentCount
        self.previewText = previewText
        self.audioPath = audioPath
    }
}

public struct MeetingSegment: Identifiable, Equatable, Sendable {
    public var id: Int64
    public var meetingId: Int64
    public var channel: MeetingChannel
    public var speakerClusterId: String
    public var speakerProfileId: Int64?
    public var speakerLabel: String
    public var startSec: Double
    public var endSec: Double
    public var rawText: String
    public var editedText: String?
    public var embedding: [Float]?
    public var createdAt: Date

    public init(
        id: Int64 = 0,
        meetingId: Int64,
        channel: MeetingChannel,
        speakerClusterId: String? = nil,
        speakerProfileId: Int64? = nil,
        speakerLabel: String? = nil,
        startSec: Double,
        endSec: Double,
        rawText: String,
        editedText: String? = nil,
        embedding: [Float]? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.meetingId = meetingId
        self.channel = channel
        self.speakerClusterId = speakerClusterId ?? (channel == .me ? "me" : "spk_1")
        self.speakerProfileId = speakerProfileId
        self.speakerLabel = speakerLabel ?? channel.defaultSpeakerLabel
        self.startSec = startSec
        self.endSec = endSec
        self.rawText = rawText
        self.editedText = editedText
        self.embedding = embedding
        self.createdAt = createdAt
    }

    public var displayText: String {
        if let edited = editedText, !edited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return edited
        }
        return rawText
    }
}

public struct SpeakerProfile: Identifiable, Equatable, Sendable {
    public var id: Int64
    public var name: String
    public var centroid: [Float]
    public var sampleCount: Int
    public var notes: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: Int64 = 0,
        name: String,
        centroid: [Float],
        sampleCount: Int = 1,
        notes: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.centroid = centroid
        self.sampleCount = sampleCount
        self.notes = notes
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public static func encodeEmbedding(_ vec: [Float]) -> Data {
        vec.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    public static func decodeEmbedding(_ data: Data?) -> [Float]? {
        guard let data, !data.isEmpty, data.count % MemoryLayout<Float>.size == 0 else { return nil }
        let count = data.count / MemoryLayout<Float>.size
        return data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Float.self)
            return Array(ptr.prefix(count))
        }
    }
}

public enum LLMProcessingMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case off = "off"
    case offlineLocal = "offline_local"
    case cloudHybrid = "cloud_hybrid"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return L10n.tr("Off (tinyasr only)", ru: "Выключено (только tinyasr)")
        case .offlineLocal: return "Offline LLM (Ollama / MLX / LM Studio)"
        case .cloudHybrid: return "Hybrid Cloud API"
        }
    }

    public var shortLabel: String {
        switch self {
        case .off: return "Off"
        case .offlineLocal: return "Offline LLM"
        case .cloudHybrid: return "Cloud API"
        }
    }
}

public enum CloudLLMProvider: String, CaseIterable, Codable, Identifiable, Sendable {
    case openAICompatible = "openai"
    case anthropic = "anthropic"
    case gemini = "gemini"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openAICompatible: return "OpenAI / Compatible"
        case .anthropic: return "Anthropic (Claude)"
        case .gemini: return "Google Gemini"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .openAICompatible: return "https://api.openai.com/v1"
        case .anthropic: return "https://api.anthropic.com/v1"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta"
        }
    }

    public var defaultModel: String {
        switch self {
        case .openAICompatible: return "gpt-4o-mini"
        case .anthropic: return "claude-sonnet-4-20250514"
        case .gemini: return "gemini-2.5-flash"
        }
    }
}

public struct LLMConfiguration: Codable, Equatable, Sendable {
    public var dictationMode: LLMProcessingMode
    public var meetingSummaryMode: LLMProcessingMode
    public var voiceCommandMode: LLMProcessingMode
    public var voiceCommandUseMeetings: Bool
    public var voiceCommandEnableActions: Bool
    public var voiceCommandConfirmActions: Bool

    // Offline local OpenAI-compatible server (Ollama / LM Studio / MLX)
    public var localBaseURL: String
    public var localModel: String

    // Hybrid cloud provider
    public var cloudProvider: CloudLLMProvider
    public var cloudBaseURL: String
    public var cloudModel: String

    public init(
        dictationMode: LLMProcessingMode = .off,
        meetingSummaryMode: LLMProcessingMode = .offlineLocal,
        voiceCommandMode: LLMProcessingMode? = nil,
        voiceCommandUseMeetings: Bool = true,
        voiceCommandEnableActions: Bool = true,
        voiceCommandConfirmActions: Bool = true,
        localBaseURL: String = "http://127.0.0.1:11434/v1",
        localModel: String = "qwen2.5:7b",
        cloudProvider: CloudLLMProvider = .openAICompatible,
        cloudBaseURL: String = CloudLLMProvider.openAICompatible.defaultBaseURL,
        cloudModel: String = CloudLLMProvider.openAICompatible.defaultModel
    ) {
        self.dictationMode = dictationMode
        self.meetingSummaryMode = meetingSummaryMode
        self.voiceCommandMode = voiceCommandMode ?? (meetingSummaryMode != .off ? meetingSummaryMode : (dictationMode != .off ? dictationMode : .offlineLocal))
        self.voiceCommandUseMeetings = voiceCommandUseMeetings
        self.voiceCommandEnableActions = voiceCommandEnableActions
        self.voiceCommandConfirmActions = voiceCommandConfirmActions
        self.localBaseURL = localBaseURL
        self.localModel = localModel
        self.cloudProvider = cloudProvider
        self.cloudBaseURL = cloudBaseURL
        self.cloudModel = cloudModel
    }

    enum CodingKeys: String, CodingKey {
        case dictationMode
        case meetingSummaryMode
        case voiceCommandMode
        case voiceCommandUseMeetings
        case voiceCommandEnableActions
        case voiceCommandConfirmActions
        case localBaseURL
        case localModel
        case cloudProvider
        case cloudBaseURL
        case cloudModel
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let dictMode = try c.decodeIfPresent(LLMProcessingMode.self, forKey: .dictationMode) ?? .off
        let meetMode = try c.decodeIfPresent(LLMProcessingMode.self, forKey: .meetingSummaryMode) ?? .offlineLocal
        let fallbackCmd: LLMProcessingMode = meetMode != .off ? meetMode : (dictMode != .off ? dictMode : .offlineLocal)

        self.dictationMode = dictMode
        self.meetingSummaryMode = meetMode
        self.voiceCommandMode = try c.decodeIfPresent(LLMProcessingMode.self, forKey: .voiceCommandMode) ?? fallbackCmd
        self.voiceCommandUseMeetings = try c.decodeIfPresent(Bool.self, forKey: .voiceCommandUseMeetings) ?? true
        self.voiceCommandEnableActions = try c.decodeIfPresent(Bool.self, forKey: .voiceCommandEnableActions) ?? true
        self.voiceCommandConfirmActions = try c.decodeIfPresent(Bool.self, forKey: .voiceCommandConfirmActions) ?? true
        self.localBaseURL = try c.decodeIfPresent(String.self, forKey: .localBaseURL) ?? "http://127.0.0.1:11434/v1"
        self.localModel = try c.decodeIfPresent(String.self, forKey: .localModel) ?? "qwen2.5:7b"
        self.cloudProvider = try c.decodeIfPresent(CloudLLMProvider.self, forKey: .cloudProvider) ?? .openAICompatible
        self.cloudBaseURL = try c.decodeIfPresent(String.self, forKey: .cloudBaseURL) ?? self.cloudProvider.defaultBaseURL
        self.cloudModel = try c.decodeIfPresent(String.self, forKey: .cloudModel) ?? self.cloudProvider.defaultModel
    }
}

// MARK: - Voice Command & Action Models

public enum VoiceCommandOutcomeMode: String, Codable, Sendable {
    case replaceSelection
    case insertAtCursor
    case answerCard
    case action
}

public enum VoiceActionRisk: String, Codable, Sendable {
    case low
    case medium
}

public struct VoiceActionArgPreview: Identifiable, Equatable, Sendable {
    public var id: String { key }
    public let key: String
    public let value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

public struct VoiceActionCandidate: Identifiable, Equatable, Sendable {
    public let id: String
    public let tool: String
    public let rawArgumentsData: Data
    public let argumentPreviews: [VoiceActionArgPreview]
    public let title: String
    public let subtitle: String?
    public let summary: String

    public init(
        id: String,
        tool: String,
        rawArgumentsData: Data,
        argumentPreviews: [VoiceActionArgPreview],
        title: String,
        subtitle: String? = nil,
        summary: String
    ) {
        self.id = id
        self.tool = tool
        self.rawArgumentsData = rawArgumentsData
        self.argumentPreviews = argumentPreviews
        self.title = title
        self.subtitle = subtitle
        self.summary = summary
    }

    public func toExecutablePlan(
        commandText: String,
        risk: VoiceActionRisk = .low,
        referencedMeetings: [String] = []
    ) -> VoiceActionPlan {
        VoiceActionPlan(
            tool: tool,
            rawArgumentsData: rawArgumentsData,
            argumentPreviews: argumentPreviews,
            summary: summary,
            commandText: commandText,
            risk: risk,
            referencedMeetings: referencedMeetings,
            partialMatch: nil
        )
    }
}

public struct VoiceActionPartialMatchInfo: Equatable, Sendable {
    public let query: String
    public let matchedTarget: String
    public let alternatives: [VoiceActionCandidate]

    public init(
        query: String,
        matchedTarget: String,
        alternatives: [VoiceActionCandidate] = []
    ) {
        self.query = query
        self.matchedTarget = matchedTarget
        self.alternatives = alternatives
    }
}

public struct VoiceActionPlan: Equatable, Sendable {
    public let tool: String
    public let rawArgumentsData: Data
    public let argumentPreviews: [VoiceActionArgPreview]
    public let summary: String
    public let commandText: String
    public let risk: VoiceActionRisk
    public let referencedMeetings: [String]
    public let partialMatch: VoiceActionPartialMatchInfo?

    public init(
        tool: String,
        rawArgumentsData: Data,
        argumentPreviews: [VoiceActionArgPreview],
        summary: String,
        commandText: String,
        risk: VoiceActionRisk,
        referencedMeetings: [String] = [],
        partialMatch: VoiceActionPartialMatchInfo? = nil
    ) {
        self.tool = tool
        self.rawArgumentsData = rawArgumentsData
        self.argumentPreviews = argumentPreviews
        self.summary = summary
        self.commandText = commandText
        self.risk = risk
        self.referencedMeetings = referencedMeetings
        self.partialMatch = partialMatch
    }

    /// Returns a confirmed executable copy of this plan (or one of its partial-match alternatives)
    /// with `partialMatch` cleared so execution proceeds directly without re-prompting.
    public func confirmedPlan(selectingOptionIndex index: Int? = nil) -> VoiceActionPlan {
        if let index,
           let alternatives = partialMatch?.alternatives,
           alternatives.indices.contains(index) {
            return alternatives[index].toExecutablePlan(
                commandText: commandText,
                risk: .low,
                referencedMeetings: referencedMeetings
            )
        }
        guard partialMatch != nil else { return self }
        return VoiceActionPlan(
            tool: tool,
            rawArgumentsData: rawArgumentsData,
            argumentPreviews: argumentPreviews,
            summary: summary,
            commandText: commandText,
            risk: .low,
            referencedMeetings: referencedMeetings,
            partialMatch: nil
        )
    }

    public var displayBadge: String {
        switch tool {
        case "open_app": return L10n.tr("Open App", ru: "Открыть приложение")
        case "open_url": return L10n.tr("Open Link", ru: "Открыть ссылку")
        case "create_note": return "Apple Notes"
        case "create_reminder": return "Apple Reminders"
        case "set_volume", "toggle_mute": return L10n.tr("System Audio", ru: "Звук системы")
        case "run_shortcut": return "Apple Shortcuts"
        case "click_ui_element": return L10n.tr("Click UI", ru: "Нажать элемент")
        case "hold_ui_element": return L10n.tr("Hold UI", ru: "Зажать элемент")
        case "release_ui_element": return L10n.tr("Release UI", ru: "Отпустить элемент")
        case "trigger_menu_item": return L10n.tr("App Menu", ru: "Меню приложения")
        case "type_text": return L10n.tr("Type Text", ru: "Ввод текста")
        case "press_hotkey": return L10n.tr("Hotkey", ru: "Клавиша")
        case "scroll": return L10n.tr("Scroll", ru: "Прокрутка")
        case "wait": return L10n.tr("Wait", ru: "Пауза")
        case "media_control": return L10n.tr("Media", ru: "Медиа")
        case "adjust_volume": return L10n.tr("System Audio", ru: "Звук системы")
        case "focus_window": return L10n.tr("Switch Window", ru: "Переключить окно")
        case "switch_browser_tab": return L10n.tr("Browser Tab", ru: "Вкладка браузера")
        case "in_app_search": return L10n.tr("Search", ru: "Поиск")
        default:
            if tool.hasPrefix("mcp::") {
                let parts = tool.split(separator: ":", omittingEmptySubsequences: true)
                if parts.count >= 3 {
                    return "MCP · \(parts[1]) · \(parts[2])"
                }
            }
            return tool
        }
    }

    public var iconName: String {
        switch tool {
        case "open_app": return "app.badge"
        case "open_url": return "safari"
        case "create_note": return "note.text"
        case "create_reminder": return "checklist"
        case "set_volume", "toggle_mute": return "speaker.wave.2"
        case "run_shortcut": return "bolt.fill"
        case "click_ui_element": return "cursorarrow.click.2"
        case "hold_ui_element": return "hand.tap.fill"
        case "release_ui_element": return "hand.raised.fill"
        case "trigger_menu_item": return "menubar.rectangle"
        case "type_text": return "keyboard"
        case "press_hotkey": return "command"
        case "scroll": return "arrow.up.arrow.down"
        case "wait": return "clock"
        case "media_control": return "playpause.fill"
        case "adjust_volume": return "speaker.wave.2"
        case "focus_window": return "macwindow"
        case "switch_browser_tab": return "safari"
        case "in_app_search": return "magnifyingglass"
        default:
            return tool.hasPrefix("mcp::") ? "puzzlepiece.extension.fill" : "sparkles"
        }
    }
}

public struct VoiceCommandResult: Equatable, Sendable {
    public let commandText: String
    public let outputText: String
    public let mode: VoiceCommandOutcomeMode
    public let referencedMeetings: [String]
    public let usedMeetingsContext: Bool
    public let actionPlan: VoiceActionPlan?
    public let llmUsage: LLMUsageStats?

    public init(
        commandText: String,
        outputText: String,
        mode: VoiceCommandOutcomeMode,
        referencedMeetings: [String] = [],
        usedMeetingsContext: Bool = false,
        actionPlan: VoiceActionPlan? = nil,
        llmUsage: LLMUsageStats? = nil
    ) {
        self.commandText = commandText
        self.outputText = outputText
        self.mode = mode
        self.referencedMeetings = referencedMeetings
        self.usedMeetingsContext = usedMeetingsContext
        self.actionPlan = actionPlan
        self.llmUsage = llmUsage
    }
}

public struct AgentStepRecord: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let stepNumber: Int
    public let tool: String
    public let summary: String
    public let outcome: String
    public let succeeded: Bool

    public init(
        id: UUID = UUID(),
        stepNumber: Int,
        tool: String,
        summary: String,
        outcome: String,
        succeeded: Bool
    ) {
        self.id = id
        self.stepNumber = stepNumber
        self.tool = tool
        self.summary = summary
        self.outcome = outcome
        self.succeeded = succeeded
    }
}

public enum AgentTurnDirective: Equatable, Sendable {
    case actions([VoiceActionPlan])
    case done(message: String)
    case needMeeting(id: Int64)
}

public struct AgentProgressState: Equatable, Sendable {
    public let goal: String
    public let currentStep: Int
    public let maxSteps: Int
    public let statusText: String
    public let completedSteps: [AgentStepRecord]

    public init(
        goal: String,
        currentStep: Int,
        maxSteps: Int,
        statusText: String,
        completedSteps: [AgentStepRecord] = []
    ) {
        self.goal = goal
        self.currentStep = currentStep
        self.maxSteps = maxSteps
        self.statusText = statusText
        self.completedSteps = completedSteps
    }
}

// MARK: - MCP Stdio Server Configuration Models

public struct MCPServerConfig: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var command: String
    public var arguments: [String]
    public var environment: [String: String]
    public var isEnabled: Bool

    public init(
        id: String = UUID().uuidString.prefix(8).lowercased(),
        name: String,
        command: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        isEnabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.arguments = arguments
        self.environment = environment
        self.isEnabled = isEnabled
    }
}

public struct MCPToolDescriptor: Identifiable, Codable, Equatable, Sendable {
    public var id: String { qualifiedName }
    public let serverId: String
    public let serverName: String
    public let toolName: String
    public let description: String
    public let inputSchemaSummary: String

    public var qualifiedName: String {
        "mcp::\(serverId)::\(toolName)"
    }

    public init(
        serverId: String,
        serverName: String,
        toolName: String,
        description: String,
        inputSchemaSummary: String = ""
    ) {
        self.serverId = serverId
        self.serverName = serverName
        self.toolName = toolName
        self.description = description
        self.inputSchemaSummary = inputSchemaSummary
    }
}

// MARK: - Meeting Chat Models

public enum MeetingChatRole: String, Codable, Sendable {
    case user = "user"
    case assistant = "assistant"
}

public struct MeetingChatThread: Identifiable, Equatable, Sendable {
    public var id: Int64
    public var meetingId: Int64
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: Int64 = 0,
        meetingId: Int64,
        title: String = "New Chat",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.meetingId = meetingId
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct MeetingChatMessage: Identifiable, Equatable, Sendable {
    public var id: Int64
    public var meetingId: Int64
    public var threadId: Int64
    public var role: MeetingChatRole
    public var text: String
    public var createdAt: Date

    public init(
        id: Int64 = 0,
        meetingId: Int64,
        threadId: Int64,
        role: MeetingChatRole,
        text: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.meetingId = meetingId
        self.threadId = threadId
        self.role = role
        self.text = text
        self.createdAt = createdAt
    }
}

// MARK: - Live Action Mode Models

public enum LiveActionPhase: Equatable, Sendable {
    case inactive
    case listening
    case processing(command: String)
    case acting(summary: String, step: Int?, maxSteps: Int?)
    case holding(label: String)
    case awaitingConfirmation(plan: VoiceActionPlan)

    public var isActive: Bool {
        if case .inactive = self { return false }
        return true
    }
}

public struct LiveActionHistoryEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let command: String
    public let tool: String
    public let summary: String
    public let outcome: String
    public let succeeded: Bool
    public let timestamp: Date

    public init(
        id: UUID = UUID(),
        command: String,
        tool: String,
        summary: String,
        outcome: String,
        succeeded: Bool,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.command = command
        self.tool = tool
        self.summary = summary
        self.outcome = outcome
        self.succeeded = succeeded
        self.timestamp = timestamp
    }
}

public enum LiveActionStopReason: Equatable, Sendable {
    case userHotkey
    case userButton
    case voiceCommand
    case inactivityTimeout
    case error(String)
}

// MARK: - Live Action V2 Models (Alias Memory, Windows, Inspector, Sound Cues)

public struct LearnedActionAlias: Identifiable, Equatable, Sendable {
    public var id: Int64
    public var query: String
    public var queryNorm: String
    public var tool: String
    public var targetTitle: String
    public var targetPath: String?
    public var appBundleId: String?
    public var confirmCount: Int
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: Int64 = 0,
        query: String,
        queryNorm: String,
        tool: String,
        targetTitle: String,
        targetPath: String? = nil,
        appBundleId: String? = nil,
        confirmCount: Int = 1,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.query = query
        self.queryNorm = queryNorm
        self.tool = tool
        self.targetTitle = targetTitle
        self.targetPath = targetPath
        self.appBundleId = appBundleId
        self.confirmCount = confirmCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct OpenWindowCandidate: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: String // "window" | "browser_tab"
    public let appName: String
    public let appBundleId: String
    public let pid: Int32
    public let title: String
    public let subtitle: String?
    public let windowIndex: Int
    public let tabIndex: Int?

    public init(
        id: String,
        kind: String,
        appName: String,
        appBundleId: String,
        pid: Int32,
        title: String,
        subtitle: String? = nil,
        windowIndex: Int = 0,
        tabIndex: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.appName = appName
        self.appBundleId = appBundleId
        self.pid = pid
        self.title = title
        self.subtitle = subtitle
        self.windowIndex = windowIndex
        self.tabIndex = tabIndex
    }
}

public struct LiveCommandLogEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let rawTranscript: String
    public let correctedCommand: String
    public let appName: String
    public let appBundleId: String
    public let routerLayer: String
    public let matchedTool: String?
    public let matchedSummary: String
    public let outcome: String
    public let succeeded: Bool
    public let latencyMs: Int
    public let uiElementsCount: Int
    public let uiSampleLabels: [String]
    public let llmUsage: LLMUsageStats?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        rawTranscript: String,
        correctedCommand: String,
        appName: String,
        appBundleId: String,
        routerLayer: String,
        matchedTool: String? = nil,
        matchedSummary: String,
        outcome: String,
        succeeded: Bool,
        latencyMs: Int = 0,
        uiElementsCount: Int = 0,
        uiSampleLabels: [String] = [],
        llmUsage: LLMUsageStats? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.rawTranscript = rawTranscript
        self.correctedCommand = correctedCommand
        self.appName = appName
        self.appBundleId = appBundleId
        self.routerLayer = routerLayer
        self.matchedTool = matchedTool
        self.matchedSummary = matchedSummary
        self.outcome = outcome
        self.succeeded = succeeded
        self.latencyMs = latencyMs
        self.uiElementsCount = uiElementsCount
        self.uiSampleLabels = uiSampleLabels
        self.llmUsage = llmUsage
    }
}

public enum LiveSoundCue: String, Sendable {
    case commandAccepted
    case confirmationPrompt
    case actionSuccess
    case actionErrorOrCancel
}

// MARK: - v0.4.0 Global Meetings Chat, FTS5 Search & Learning Analytics Models

public struct GlobalChatThread: Identifiable, Equatable, Sendable {
    public var id: Int64
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: Int64 = 0,
        title: String = "New Question",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct GlobalChatCitation: Codable, Equatable, Hashable, Sendable {
    public let meetingId: Int64
    public let title: String
    public let dateLabel: String

    public init(meetingId: Int64, title: String, dateLabel: String) {
        self.meetingId = meetingId
        self.title = title
        self.dateLabel = dateLabel
    }
}

public struct GlobalChatMessage: Identifiable, Equatable, Sendable {
    public var id: Int64
    public var threadId: Int64
    public var role: MeetingChatRole
    public var text: String
    public var citations: [GlobalChatCitation]
    public var createdAt: Date

    public init(
        id: Int64 = 0,
        threadId: Int64,
        role: MeetingChatRole,
        text: String,
        citations: [GlobalChatCitation] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.threadId = threadId
        self.role = role
        self.text = text
        self.citations = citations
        self.createdAt = createdAt
    }
}

public struct FTSSearchHit: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case meeting, segment, dictation }
    public var id: String { "\(kind.rawValue)_\(recordId)" }
    public let kind: Kind
    public let recordId: Int64
    public let parentMeetingId: Int64?
    public let title: String
    public let snippet: String
    public let rank: Double

    public init(
        kind: Kind,
        recordId: Int64,
        parentMeetingId: Int64? = nil,
        title: String,
        snippet: String,
        rank: Double = 0
    ) {
        self.kind = kind
        self.recordId = recordId
        self.parentMeetingId = parentMeetingId
        self.title = title
        self.snippet = snippet
        self.rank = rank
    }
}

public struct LearningAppBreakdown: Identifiable, Equatable, Sendable {
    public var id: String { appName }
    public let appName: String
    public let dictationsCount: Int
    public let correctionsApplied: Int

    public init(appName: String, dictationsCount: Int, correctionsApplied: Int) {
        self.appName = appName
        self.dictationsCount = dictationsCount
        self.correctionsApplied = correctionsApplied
    }
}

public struct LearningAnalyticsSnapshot: Equatable, Sendable {
    public let totalDictations: Int
    public let manuallyEditedDictations: Int
    public let totalAutoCorrectionsApplied: Int
    public let dictionaryTermsCount: Int
    public let autoLearnedTermsCount: Int
    public let correctionRulesCount: Int
    public let totalRuleConfirmations: Int
    public let learnedAliasesCount: Int
    public let speakerProfilesCount: Int
    public let topReplacements: [CorrectionPair]
    public let appBreakdown: [LearningAppBreakdown]

    public init(
        totalDictations: Int = 0,
        manuallyEditedDictations: Int = 0,
        totalAutoCorrectionsApplied: Int = 0,
        dictionaryTermsCount: Int = 0,
        autoLearnedTermsCount: Int = 0,
        correctionRulesCount: Int = 0,
        totalRuleConfirmations: Int = 0,
        learnedAliasesCount: Int = 0,
        speakerProfilesCount: Int = 0,
        topReplacements: [CorrectionPair] = [],
        appBreakdown: [LearningAppBreakdown] = []
    ) {
        self.totalDictations = totalDictations
        self.manuallyEditedDictations = manuallyEditedDictations
        self.totalAutoCorrectionsApplied = totalAutoCorrectionsApplied
        self.dictionaryTermsCount = dictionaryTermsCount
        self.autoLearnedTermsCount = autoLearnedTermsCount
        self.correctionRulesCount = correctionRulesCount
        self.totalRuleConfirmations = totalRuleConfirmations
        self.learnedAliasesCount = learnedAliasesCount
        self.speakerProfilesCount = speakerProfilesCount
        self.topReplacements = topReplacements
        self.appBreakdown = appBreakdown
    }
}
