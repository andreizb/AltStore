import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct SourceCatalog: Decodable, Sendable {
    let name: String
    let apps: [App]
    let subtitle: String?
    let description: String?
    let iconURL: URL?
    let headerURL: URL?
    let featuredApps: [String]
    let news: [NewsItem]

    private enum CodingKeys: String, CodingKey {
        case name, apps, subtitle, description, iconURL, headerURL, featuredApps, news
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        apps = try container.decodeIfPresent([App].self, forKey: .apps) ?? []
        subtitle = try? container.decode(String.self, forKey: .subtitle)
        description = try? container.decode(String.self, forKey: .description)
        iconURL = try? container.decode(URL.self, forKey: .iconURL)
        headerURL = try? container.decode(URL.self, forKey: .headerURL)
        featuredApps = (try? container.decode([String].self, forKey: .featuredApps)) ?? []
        news = (try? container.decode([NewsItem].self, forKey: .news)) ?? []
    }

    static func fetch(from url: URL, session: URLSession = .shared) async throws -> SourceCatalog {
        try await fetchPayload(from: url, session: session)
    }

    fileprivate static func fetchPayload<Payload: Decodable>(from url: URL, session: URLSession) async throws -> Payload {
        guard isHTTPSAddress(url) else { throw SourceError.invalidURL }
        let (data, response) = try await session.data(from: url)
        guard let response = response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode), let address = response.url, isHTTPSAddress(address)
        else { throw SourceError.invalidResponse }

        return try JSONDecoder().decode(Payload.self, from: data)
    }

    private static func isHTTPSAddress(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && Self.url(from: url.absoluteString) != nil
    }

    static func url(from input: String) -> URL? {
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = input.contains("://") ? input : "https://" + input
        guard var components = URLComponents(string: address),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil
        else { return nil }

        components.scheme = "https"
        components.host = host.lowercased()
        components.fragment = nil
        if components.path.isEmpty {
            components.path = "/"
        }
        if components.port == 443 {
            components.port = nil
        }
        return components.url
    }

    struct App: Decodable, Sendable {
        let name: String
        let bundleIdentifier: String
        let developerName: String?
        let localizedDescription: String?
        let iconURL: URL?
        let versions: [Version]
        let subtitle: String?
        let category: String?
        let screenshots: [URL]
        let permissions: Permissions?

        private enum CodingKeys: String, CodingKey {
            case name, bundleIdentifier, developerName, localizedDescription, iconURL, versions
            case subtitle, category, screenshots, screenshotURLs, appPermissions
            case version, downloadURL, sha256, versionDate, versionDescription
            case minOSVersion, maxOSVersion
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            bundleIdentifier = try container.decode(String.self, forKey: .bundleIdentifier)
            developerName = try container.decodeIfPresent(String.self, forKey: .developerName)
            localizedDescription = try container.decodeIfPresent(String.self, forKey: .localizedDescription)
            iconURL = try container.decodeIfPresent(URL.self, forKey: .iconURL)
            subtitle = try? container.decode(String.self, forKey: .subtitle)
            category = try? container.decode(String.self, forKey: .category)
            screenshots = (try? container.decode(ScreenshotList.self, forKey: .screenshots))?.urls ??
                (try? container.decode([URL].self, forKey: .screenshotURLs)) ?? []
            permissions = try? container.decode(Permissions.self, forKey: .appPermissions)

            if let releases = try container.decodeIfPresent([Version].self, forKey: .versions) {
                versions = releases
            } else if let number = try container.decodeIfPresent(String.self, forKey: .version) {
                let downloadURL = try container.decodeIfPresent(URL.self, forKey: .downloadURL)
                let sha256 = try container.decodeIfPresent(String.self, forKey: .sha256)
                versions = [Version(version: number, downloadURL: downloadURL, sha256: sha256,
                                    date: container.catalogDate(forKey: .versionDate),
                                    notes: try? container.decode(String.self, forKey: .versionDescription),
                                    minOSVersion: try? container.decode(String.self, forKey: .minOSVersion),
                                    maxOSVersion: try? container.decode(String.self, forKey: .maxOSVersion))]
            } else {
                versions = []
            }
        }

        func matches(_ query: String) -> Bool {
            let fields = [name, subtitle, developerName, bundleIdentifier].compactMap { $0 }
            return query.split(whereSeparator: \.isWhitespace).allSatisfy { term in
                fields.contains { $0.localizedStandardContains(String(term)) }
            }
        }
    }

    struct Version: Codable, Equatable, Sendable {
        let version: String
        let downloadURL: URL?
        let sha256: String?
        let date: Date?
        let notes: String?
        let buildVersion: String?
        let minOSVersion: String?
        let maxOSVersion: String?

        private enum CodingKeys: String, CodingKey {
            case version, downloadURL, sha256, date, buildVersion, minOSVersion, maxOSVersion
            case notes = "localizedDescription"
        }

        init(
            version: String, downloadURL: URL?, sha256: String?, date: Date? = nil, notes: String? = nil,
            buildVersion: String? = nil, minOSVersion: String? = nil, maxOSVersion: String? = nil
        ) {
            self.version = version
            self.downloadURL = downloadURL
            self.sha256 = sha256
            self.date = date
            self.notes = notes
            self.buildVersion = buildVersion
            self.minOSVersion = minOSVersion
            self.maxOSVersion = maxOSVersion
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(version: try values.decode(String.self, forKey: .version),
                      downloadURL: try values.decodeIfPresent(URL.self, forKey: .downloadURL),
                      sha256: try values.decodeIfPresent(String.self, forKey: .sha256),
                      date: values.catalogDate(forKey: .date), notes: try? values.decode(String.self, forKey: .notes),
                      buildVersion: try? values.decode(String.self, forKey: .buildVersion),
                      minOSVersion: try? values.decode(String.self, forKey: .minOSVersion),
                      maxOSVersion: try? values.decode(String.self, forKey: .maxOSVersion))
        }

        var isCompatibleWithCurrentTV: Bool {
            supports(ProcessInfo.processInfo.operatingSystemVersion)
        }

        func supports(_ system: OperatingSystemVersion) -> Bool {
            Self.supports(system, minimum: minOSVersion, maximum: maxOSVersion)
        }

        static func supports(_ system: OperatingSystemVersion, minimum: String?, maximum: String? = nil) -> Bool {
            let current = [system.majorVersion, system.minorVersion, system.patchVersion]
            if let minimum = versionComponents(minimum), current.lexicographicallyPrecedes(minimum) { return false }
            if let maximum = versionComponents(maximum), maximum.lexicographicallyPrecedes(current) { return false }
            return true
        }

        private static func versionComponents(_ version: String?) -> [Int]? {
            guard let version else { return nil }
            let pieces = version.split(separator: ".", omittingEmptySubsequences: false)
            guard (1...3).contains(pieces.count),
                  pieces.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
            let components = pieces.compactMap { Int($0) }
            guard components.count == pieces.count else { return nil }
            return components + Array(repeating: 0, count: 3 - components.count)
        }

        func isNewer(than installed: Version) -> Bool {
            let order = version.compare(installed.version, options: .numeric)
            if order != .orderedSame { return order == .orderedDescending }
            guard let buildVersion, let oldBuild = installed.buildVersion else { return false }
            return buildVersion.compare(oldBuild, options: .numeric) == .orderedDescending
        }
    }

    struct NewsItem: Decodable, Sendable {
        let title: String
        let caption: String?
        let date: Date?
        let imageURL: URL?
        let appID: String?
        let url: URL?

        private enum CodingKeys: String, CodingKey { case title, caption, date, imageURL, appID, url }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            title = try values.decode(String.self, forKey: .title)
            caption = try? values.decode(String.self, forKey: .caption)
            date = values.catalogDate(forKey: .date)
            imageURL = try? values.decode(URL.self, forKey: .imageURL)
            appID = try? values.decode(String.self, forKey: .appID)
            url = try? values.decode(URL.self, forKey: .url)
        }
    }

    struct Permissions: Decodable, Sendable {
        let entitlements: [String]
        let privacy: [String: String]

        private enum CodingKeys: String, CodingKey { case entitlements, privacy }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            if let names = try? values.decode([String].self, forKey: .entitlements) {
                entitlements = names.sorted()
            } else if let legacy = try? values.decode([[String: String]].self, forKey: .entitlements) {
                entitlements = legacy.compactMap { $0["name"] }.sorted()
            } else {
                let entries = try? values.nestedContainer(keyedBy: MetadataKey.self, forKey: .entitlements)
                entitlements = entries?.allKeys.map(\.stringValue).sorted() ?? []
            }
            if let usage = try? values.decode([String: String].self, forKey: .privacy) {
                privacy = usage
            } else {
                let legacy = (try? values.decode([[String: String]].self, forKey: .privacy)) ?? []
                privacy = legacy.reduce(into: [:]) { result, entry in
                    if let key = entry["name"] { result[key] = entry["usageDescription"] ?? "" }
                }
            }
        }
    }

    private struct MetadataKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    private struct ScreenshotList: Decodable {
        let urls: [URL]

        init(from decoder: Decoder) throws {
            if let groups = try? decoder.container(keyedBy: MetadataKey.self) {
                urls = ["tvOS", "tvos", "appleTV", "iphone", "ipad"].compactMap { name in
                    try? groups.decode([Screenshot].self, forKey: MetadataKey(stringValue: name))
                }.flatMap { $0.map(\.url) }
            } else {
                urls = try decoder.singleValueContainer().decode([Screenshot].self).map(\.url)
            }
        }
    }

    private struct Screenshot: Decodable {
        let url: URL

        private enum CodingKeys: String, CodingKey { case imageURL }

        init(from decoder: Decoder) throws {
            if let link = try? decoder.singleValueContainer().decode(URL.self) {
                url = link
            } else {
                url = try decoder.container(keyedBy: CodingKeys.self).decode(URL.self, forKey: .imageURL)
            }
        }
    }
}

struct SourceDirectory: Decodable, Sendable {
    struct Recommendation: Identifiable, Sendable {
        let identifier: String
        let url: URL
        var id: URL { url }
    }

    private struct Entry: Decodable, Sendable {
        let identifier: String
        let sourceURL: URL?

        var address: URL? {
            guard let sourceURL, sourceURL.scheme?.lowercased() == "https" else { return nil }
            return SourceCatalog.url(from: sourceURL.absoluteString)
        }
    }

    private static let url = URL(string: "https://cdn.altstore.io/file/altstore/altstore/sources.json")!
    private let trusted: [Entry]?
    private let blocked: [Entry]?

    var recommendations: [Recommendation] {
        let excludedIdentifiers = Set((blocked ?? []).map { $0.identifier.lowercased() })
        let excludedURLs = Set((blocked ?? []).compactMap { $0.address?.absoluteString.lowercased() })
        var seen = Set<URL>()
        return (trusted ?? []).compactMap { entry in
            guard let url = entry.address, !excludedIdentifiers.contains(entry.identifier.lowercased()),
                  !excludedURLs.contains(url.absoluteString.lowercased()),
                  seen.insert(url).inserted else { return nil }
            return Recommendation(identifier: entry.identifier, url: url)
        }
    }

    static func fetch(session: URLSession = .shared) async throws -> SourceDirectory {
        try await SourceCatalog.fetchPayload(from: url, session: session)
    }
}

private extension KeyedDecodingContainer {
    func catalogDate(forKey key: Key) -> Date? {
        if let string = try? decode(String.self, forKey: key) {
            let formatter = ISO8601DateFormatter()
            if let date = formatter.date(from: string) { return date }
            formatter.formatOptions.insert(.withFractionalSeconds)
            return formatter.date(from: string)
        }
        return try? decode(Date.self, forKey: key)
    }
}

enum SourceError: LocalizedError {
    case invalidURL
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return NSLocalizedString("Enter an HTTPS source URL.", comment: "Invalid AltStore source address")
        case .invalidResponse:
            return NSLocalizedString("The server did not return a source over HTTPS.", comment: "Invalid AltStore source server response")
        }
    }
}
