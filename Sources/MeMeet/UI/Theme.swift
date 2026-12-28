import SwiftUI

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
    case dictations = "Dictations"
    case meetings = "Meetings"
    case dictionary = "Dictionary"
    case corrections = "Corrections"
    case settings = "Settings"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dictations: return "Dictations"
        case .meetings: return "Meetings"
        case .dictionary: return "Dictionary"
        case .corrections: return "Corrections"
        case .settings: return "Settings"
        }
    }

    var icon: String {
        switch self {
        case .dictations: return "waveform"
        case .meetings: return "person.2.wave.2"
        case .dictionary: return "character.book.closed"
        case .corrections: return "wand.and.stars"
        case .settings: return "gearshape"
        }
    }
}
