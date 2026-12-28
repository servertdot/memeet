import SwiftUI
import MeMeetCore

enum MeMeetTheme {
    static let sidebarBg = Color(hex: 0x151517)
    static let listBg = Color(hex: 0x1B1B1D)
    static let detailBg = Color(hex: 0x171719)
    static let cardBg = Color(hex: 0x222225)
    static let elevatedBg = Color(hex: 0x2A2A2E)
    static let selectedRowBg = Color(hex: 0x1F3147)
    static let border = Color.white.opacity(0.08)
    static let strongBorder = Color.white.opacity(0.14)

    static let recordGreen = Color(hex: 0x2EC95A)
    static let recordRed = Color(hex: 0xE5484D)
    static let waveformGreen = Color(hex: 0x69E01A)
    static let accentBlue = Color(hex: 0x2F80ED)
    static let warningAmber = Color(hex: 0xD9822B)
    static let warningBg = Color(hex: 0x2E2215)
    static let infoBg = Color(hex: 0x192536)

    static let textPrimary = Color.white.opacity(0.94)
    static let textSecondary = Color.white.opacity(0.58)
    static let textMuted = Color.white.opacity(0.38)

    static let remoteSpeakerPalette: [Color] = [
        Color(hex: 0x3B82F6), // Blue
        Color(hex: 0xA855F7), // Purple
        Color(hex: 0xF59E0B), // Amber
        Color(hex: 0x14B8A6), // Teal
        Color(hex: 0xF43F5E), // Rose
        Color(hex: 0x6366F1)  // Indigo
    ]

    static func speakerColor(clusterId: String, channel: MeetingChannel) -> Color {
        if channel == .me || clusterId == "me" {
            return recordGreen
        }
        // Extract trailing integer if present (spk_1, spk_2, profile_3) for stable distinct colors
        if let numStr = clusterId.split(separator: "_").last, let num = Int(numStr), num > 0 {
            return remoteSpeakerPalette[(num - 1) % remoteSpeakerPalette.count]
        }
        let hash = abs(clusterId.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) })
        return remoteSpeakerPalette[hash % remoteSpeakerPalette.count]
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}

enum SidebarSection: String, CaseIterable, Identifiable {
    case meetings = "Meetings"
    case dictations = "Dictations"
    case people = "People"
    case dictionary = "Dictionary"
    case corrections = "Corrections"

    var id: String { rawValue }

    func title(for language: AppLanguage) -> String {
        switch self {
        case .meetings: return L10n.tr("Meetings", ru: "Созвоны", language: language)
        case .dictations: return L10n.tr("Dictations", ru: "Диктовки", language: language)
        case .people: return L10n.tr("People", ru: "Люди", language: language)
        case .dictionary: return L10n.tr("Dictionary", ru: "Словарь", language: language)
        case .corrections: return L10n.tr("Corrections", ru: "Авто-замены", language: language)
        }
    }

    var title: String {
        title(for: L10n.language)
    }

    var icon: String {
        switch self {
        case .meetings: return "person.2.wave.2"
        case .dictations: return "waveform"
        case .people: return "person.crop.circle"
        case .dictionary: return "character.book.closed"
        case .corrections: return "wand.and.stars"
        }
    }
}

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "general"
    case hotkeys = "hotkeys"
    case ai = "ai"
    case permissions = "permissions"

    var id: String { rawValue }

    func title(for language: AppLanguage) -> String {
        switch self {
        case .general: return L10n.tr("General", ru: "Общие", language: language)
        case .hotkeys: return L10n.tr("Hotkeys", ru: "Горячие клавиши", language: language)
        case .ai: return L10n.tr("AI & Models", ru: "AI и модели", language: language)
        case .permissions: return L10n.tr("Permissions", ru: "Права macOS", language: language)
        }
    }

    var title: String {
        title(for: L10n.language)
    }

    var icon: String {
        switch self {
        case .general: return "macwindow"
        case .hotkeys: return "keyboard"
        case .ai: return "brain"
        case .permissions: return "lock.shield"
        }
    }
}
