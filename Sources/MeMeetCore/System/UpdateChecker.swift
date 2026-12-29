import Foundation

public struct SemanticVersion: Comparable, Equatable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public init?(_ raw: String) {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }

        if let plusIndex = cleaned.firstIndex(of: "+") {
            cleaned = String(cleaned[..<plusIndex])
        }
        if let dashIndex = cleaned.firstIndex(of: "-") {
            cleaned = String(cleaned[..<dashIndex])
        }

        let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }

        var numbers: [Int] = []
        numbers.reserveCapacity(3)
        for part in parts {
            guard !part.isEmpty,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(part),
                  value >= 0 else {
                return nil
            }
            numbers.append(value)
        }

        self.major = numbers[0]
        self.minor = numbers[1]
        self.patch = numbers.count == 3 ? numbers[2] : 0
    }

    public var description: String {
        "\(major).\(minor).\(patch)"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

public struct AppReleaseInfo: Equatable, Sendable {
    public let tagName: String
    public let version: SemanticVersion
    public let title: String
    public let notes: String
    public let htmlURL: URL
    public let dmgDownloadURL: URL?
    public let publishedAt: Date?

    public init(
        tagName: String,
        version: SemanticVersion,
        title: String,
        notes: String,
        htmlURL: URL,
        dmgDownloadURL: URL? = nil,
        publishedAt: Date? = nil
    ) {
        self.tagName = tagName
        self.version = version
        self.title = title
        self.notes = notes
        self.htmlURL = htmlURL
        self.dmgDownloadURL = dmgDownloadURL
        self.publishedAt = publishedAt
    }
}

public enum UpdateCheckResult: Equatable, Sendable {
    case upToDate(current: String, latest: String)
    case updateAvailable(AppReleaseInfo)
}

public enum UpdateCheckerError: Error, LocalizedError, Equatable, Sendable {
    case invalidURL
    case httpError(statusCode: Int, message: String)
    case invalidResponse(String)
    case invalidVersion(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return L10n.tr(
                "Invalid update check URL.",
                ru: "Некорректный URL для проверки обновлений."
            )
        case .httpError(let statusCode, let message):
            if statusCode == 404 {
                return L10n.tr(
                    "No published releases found on GitHub yet.",
                    ru: "На GitHub пока нет опубликованных релизов."
                )
            }
            return L10n.tr(
                "GitHub returned HTTP \(statusCode): \(message)",
                ru: "GitHub вернул ошибку HTTP \(statusCode): \(message)"
            )
        case .invalidResponse(let detail):
            return L10n.tr(
                "Could not parse release metadata: \(detail)",
                ru: "Не удалось разобрать данные релиза: \(detail)"
            )
        case .invalidVersion(let raw):
            return L10n.tr(
                "Invalid release version tag: \(raw)",
                ru: "Некорректный тег версии релиза: \(raw)"
            )
        }
    }
}

public enum UpdateChecker {
    public static let defaultRepo = "servertdot/memeet"

    public static var currentAppVersion: String {
        if let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return "0.4.0"
    }

    private struct GitHubReleaseDTO: Decodable {
        struct AssetDTO: Decodable {
            let name: String
            let browserDownloadURL: String

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
            }
        }

        let tagName: String
        let name: String?
        let body: String?
        let htmlURL: String
        let publishedAt: String?
        let assets: [AssetDTO]?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case htmlURL = "html_url"
            case publishedAt = "published_at"
            case assets
        }
    }

    private struct GitHubErrorDTO: Decodable {
        let message: String?
    }

    public static func parseGitHubReleaseJSON(_ data: Data) throws -> AppReleaseInfo {
        let dto: GitHubReleaseDTO
        do {
            dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
        } catch {
            throw UpdateCheckerError.invalidResponse(error.localizedDescription)
        }

        let tagName = dto.tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let version = SemanticVersion(tagName) else {
            throw UpdateCheckerError.invalidVersion(tagName)
        }

        guard let htmlURL = URL(string: dto.htmlURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              htmlURL.scheme != nil else {
            throw UpdateCheckerError.invalidResponse("Missing or invalid html_url")
        }

        let trimmedTitle = dto.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = trimmedTitle.isEmpty ? tagName : trimmedTitle
        let notes = dto.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let assets = dto.assets ?? []
        let dmgURL = assets.first(where: {
            $0.name.lowercased().hasSuffix(".dmg") || $0.browserDownloadURL.lowercased().hasSuffix(".dmg")
        }).flatMap { URL(string: $0.browserDownloadURL) }
        let zipURL = assets.first(where: {
            $0.name.lowercased().hasSuffix(".zip") || $0.browserDownloadURL.lowercased().hasSuffix(".zip")
        }).flatMap { URL(string: $0.browserDownloadURL) }

        let publishedAt = dto.publishedAt.flatMap(parseISO8601Date)

        return AppReleaseInfo(
            tagName: tagName,
            version: version,
            title: title,
            notes: notes,
            htmlURL: htmlURL,
            dmgDownloadURL: dmgURL ?? zipURL,
            publishedAt: publishedAt
        )
    }

    public static func compare(currentVersion: String, release: AppReleaseInfo) -> UpdateCheckResult {
        if let current = SemanticVersion(currentVersion) {
            if release.version > current {
                return .updateAvailable(release)
            }
            return .upToDate(current: current.description, latest: release.version.description)
        }
        return .upToDate(current: currentVersion, latest: release.version.description)
    }

    public static func checkLatestRelease(
        currentVersion: String = currentAppVersion,
        repo: String = defaultRepo
    ) async throws -> UpdateCheckResult {
        let trimmedRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRepo.isEmpty,
              let url = URL(string: "https://api.github.com/repos/\(trimmedRepo)/releases/latest") else {
            throw UpdateCheckerError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("MeMeet/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw UpdateCheckerError.invalidResponse("Non-HTTP response")
        }

        guard (200..<300).contains(http.statusCode) else {
            let apiMessage = (try? JSONDecoder().decode(GitHubErrorDTO.self, from: data))?.message
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw UpdateCheckerError.httpError(statusCode: http.statusCode, message: apiMessage)
        }

        let release = try parseGitHubReleaseJSON(data)
        return compare(currentVersion: currentVersion, release: release)
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: raw) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }
}
