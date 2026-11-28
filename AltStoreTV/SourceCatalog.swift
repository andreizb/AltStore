import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct SourceCatalog: Decodable {
    let name: String
    let apps: [App]

    private enum CodingKeys: String, CodingKey {
        case name, apps
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        apps = try container.decodeIfPresent([App].self, forKey: .apps) ?? []
    }

    static func fetch(from url: URL, session: URLSession = .shared) async throws -> SourceCatalog {
        let (data, response) = try await session.data(from: url)
        guard let response = response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode),
              response.url?.scheme?.lowercased() == "https"
        else { throw SourceError.invalidResponse }

        return try JSONDecoder().decode(SourceCatalog.self, from: data)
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

    struct App: Decodable {
        let name: String
        let bundleIdentifier: String
        let developerName: String?
        let localizedDescription: String?
        let iconURL: URL?
        let versions: [Version]

        private enum CodingKeys: String, CodingKey {
            case name, bundleIdentifier, developerName, localizedDescription, iconURL, versions
            case version, downloadURL, sha256
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            bundleIdentifier = try container.decode(String.self, forKey: .bundleIdentifier)
            developerName = try container.decodeIfPresent(String.self, forKey: .developerName)
            localizedDescription = try container.decodeIfPresent(String.self, forKey: .localizedDescription)
            iconURL = try container.decodeIfPresent(URL.self, forKey: .iconURL)

            if let releases = try container.decodeIfPresent([Version].self, forKey: .versions) {
                versions = releases
            } else if let number = try container.decodeIfPresent(String.self, forKey: .version) {
                let downloadURL = try container.decodeIfPresent(URL.self, forKey: .downloadURL)
                let sha256 = try container.decodeIfPresent(String.self, forKey: .sha256)
                versions = [Version(version: number, downloadURL: downloadURL, sha256: sha256)]
            } else {
                versions = []
            }
        }
    }

    struct Version: Decodable {
        let version: String
        let downloadURL: URL?
        let sha256: String?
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
