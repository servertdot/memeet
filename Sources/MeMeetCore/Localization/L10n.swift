import Foundation

public enum AppLanguage: String, CaseIterable, Codable, Identifiable, Sendable {
    case english = "en"
    case russian = "ru"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .english: return "English"
        case .russian: return "Русский"
        }
    }

    public var locale: Locale {
        switch self {
        case .english: return Locale(identifier: "en_US")
        case .russian: return Locale(identifier: "ru_RU")
        }
    }
}

public enum L10n {
    public static let userDefaultsKey = "memeet.appLanguage"
    private static let lock = NSLock()
    private static var cachedLanguage: AppLanguage = {
        if let raw = UserDefaults.standard.string(forKey: userDefaultsKey),
           let parsed = AppLanguage(rawValue: raw) {
            return parsed
        }
        return .english
    }()

    public static var language: AppLanguage {
        get {
            lock.lock()
            defer { lock.unlock() }
            return cachedLanguage
        }
        set {
            lock.lock()
            cachedLanguage = newValue
            lock.unlock()
            UserDefaults.standard.set(newValue.rawValue, forKey: userDefaultsKey)
        }
    }

    public static func tr(_ en: String, ru: String) -> String {
        language == .russian ? ru : en
    }

    public static func tr(_ en: String, ru: String, language: AppLanguage) -> String {
        language == .russian ? ru : en
    }
}
