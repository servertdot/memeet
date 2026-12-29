import Foundation
import ServiceManagement

public enum LaunchAtLoginError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedEnvironment
    case registrationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedEnvironment:
            return L10n.tr(
                "Launch at Login requires running MeMeet from an installed .app bundle.",
                ru: "Автозапуск доступен только при запуске MeMeet из установленного приложения .app."
            )
        case .registrationFailed(let detail):
            return L10n.tr(
                "Failed to update Launch at Login: \(detail)",
                ru: "Не удалось изменить автозапуск: \(detail)"
            )
        }
    }
}

public enum LaunchAtLoginManager {
    public static var isSupportedInCurrentEnvironment: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    public static var isEnabled: Bool {
        guard isSupportedInCurrentEnvironment else { return false }
        return SMAppService.mainApp.status == .enabled
    }

    public static var statusText: String {
        guard isSupportedInCurrentEnvironment else {
            return L10n.tr(
                "Unavailable in dev run (requires MeMeet.app)",
                ru: "Недоступно в режиме разработки (нужен MeMeet.app)"
            )
        }

        switch SMAppService.mainApp.status {
        case .enabled:
            return L10n.tr("Enabled", ru: "Включено")
        case .requiresApproval:
            return L10n.tr(
                "Requires approval in System Settings → Login Items",
                ru: "Требуется подтверждение в Системных настройках → Объекты входа"
            )
        case .notRegistered:
            return L10n.tr("Off", ru: "Выключено")
        case .notFound:
            return L10n.tr("App bundle not registered", ru: "Приложение не зарегистрировано")
        @unknown default:
            return L10n.tr("Unknown status", ru: "Неизвестный статус")
        }
    }

    public static func setEnabled(_ enabled: Bool) throws {
        guard isSupportedInCurrentEnvironment else {
            throw LaunchAtLoginError.unsupportedEnvironment
        }

        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status != .notRegistered {
                    try SMAppService.mainApp.unregister()
                }
            }
        } catch {
            throw LaunchAtLoginError.registrationFailed(error.localizedDescription)
        }
    }
}
