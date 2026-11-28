import Foundation
import CryptoKit

struct AppleProvisioningKey: Codable {
    let issuerID: String
    let keyID: String
    let privateKeyPEM: String

    func authorization(now: Date = Date()) throws -> String {
        guard UUID(uuidString: issuerID) != nil, !keyID.isEmpty,
              let key = try? P256.Signing.PrivateKey(pemRepresentation: privateKeyPEM) else {
            throw AppleProvisioningError.invalidKey
        }
        let issued = Int(now.timeIntervalSince1970)
        let header = ["alg": "ES256", "kid": keyID, "typ": "JWT"]
        let claims: [String: Any] = ["iss": issuerID, "aud": "appstoreconnect-v1", "iat": issued, "exp": issued + 5 * 60]
        let message = try [header, claims].map { try Self.base64URL(JSONSerialization.data(withJSONObject: $0)) }
            .joined(separator: ".")
        let signature = try key.signature(for: Data(message.utf8))
        return "Bearer " + message + "." + Self.base64URL(signature.rawRepresentation)
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

struct AppleProvisioning {
    private final class RejectRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let appleHost = "api.appstoreconnect.apple.com"
    private static let appleSession = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
    private static let profileType = "TVOS_APP_DEVELOPMENT"

    let key: AppleProvisioningKey
    private let session: URLSession

    init(key: AppleProvisioningKey, session: URLSession? = nil) {
        self.key = key
        self.session = session ?? Self.appleSession
    }

    func profiles(
        for bundleIdentifiers: [String], deviceIdentifier: String, certificateSerial: String,
        certificate: Data, registerMissingBundleIdentifiers: Bool = false
    ) async throws -> [Data] {
        let devices: List<Device> = try await request("devices", filters: [
            "filter[udid]": deviceIdentifier, "fields[devices]": "deviceClass,status,udid"
        ])
        guard let device = devices.data.first(where: {
            $0.attributes.deviceClass == "APPLE_TV" && $0.attributes.status == "ENABLED" &&
            $0.attributes.udid.caseInsensitiveCompare(deviceIdentifier) == .orderedSame
        }) else {
            throw AppleProvisioningError.deviceUnavailable
        }

        let signingCertificate = try await registeredCertificate(serial: certificateSerial, matching: certificate)

        var appIDs: [String] = []
        for identifier in bundleIdentifiers {
            appIDs.append(try await appID(for: identifier, registerIfMissing: registerMissingBundleIdentifiers))
        }

        var profiles: [Data] = []
        for id in appIDs {
            profiles.append(try await profile(bundle: id, certificate: signingCertificate.id, device: device.id))
        }
        return profiles
    }

    func certificateExpiration(serial: String, matching certificate: Data) async throws -> Date {
        let result = try await registeredCertificate(serial: serial, matching: certificate)
        guard let expiration = result.attributes.expiration else { throw AppleProvisioningError.invalidResponse }
        return expiration
    }

    func appIdentifiers() async throws -> [RegisteredAppIdentifier] {
        var page: List<BundleID> = try await request("bundleIds", filters: [
            "fields[bundleIds]": "identifier,name", "limit": "200"
        ])
        var visited = Set<URL>()
        var identifiers: [String: RegisteredAppIdentifier] = [:]
        while true {
            try Task.checkCancellation()
            for item in page.data {
                identifiers[item.id] = RegisteredAppIdentifier(id: item.id, identifier: item.attributes.identifier, name: item.attributes.name)
            }
            guard let next = page.links?.next else { break }
            guard next.path == "/v1/bundleIds", visited.insert(next).inserted else {
                throw AppleProvisioningError.invalidResponse
            }
            page = try await request(next)
        }
        return identifiers.values.sorted {
            let order = ($0.name ?? $0.identifier).localizedStandardCompare($1.name ?? $1.identifier)
            if order != .orderedSame { return order == .orderedAscending }
            if $0.identifier != $1.identifier { return $0.identifier < $1.identifier }
            return $0.id < $1.id
        }
    }

    func issueDevelopmentCertificate(csr: String) async throws -> IssuedCertificate {
        let data = ["type": "certificates", "attributes": ["certificateType": "DEVELOPMENT", "csrContent": csr]] as [String: Any]
        let created: Single<Certificate> = try await request("certificates", body: ["data": data])
        guard let certificate = created.data.attributes.issuedDevelopmentCertificate else {
            throw AppleProvisioningError.invalidResponse
        }
        return certificate
    }

    func findDevelopmentCertificate(matching matchesKey: (Data) -> Bool) async throws -> IssuedCertificate? {
        let filters = ["filter[certificateType]": "DEVELOPMENT", "fields[certificates]": "certificateContent,expirationDate,certificateType",
                       "limit": "200"]
        var page: List<Certificate> = try await request("certificates", filters: filters)
        var seen: Set<URL> = []
        while true {
            if let found = page.data.lazy.compactMap({ $0.attributes.issuedDevelopmentCertificate })
                .first(where: { $0.expiration > Date() && matchesKey($0.data) }) {
                return found
            }
            guard let next = page.links?.next else { return nil }
            guard next.path == "/v1/certificates", seen.insert(next).inserted else {
                throw AppleProvisioningError.invalidResponse
            }
            page = try await request(next)
        }
    }

    private func registeredCertificate(serial: String, matching certificate: Data) async throws -> Resource<Certificate> {
        let certificates: List<Certificate> = try await request("certificates", filters: [
            "filter[serialNumber]": serial, "fields[certificates]": "certificateContent,expirationDate"
        ])
        guard let match = certificates.data.first(where: { $0.attributes.certificateContent == certificate }) else {
            throw AppleProvisioningError.certificateUnavailable
        }
        return match
    }

    private func appID(for identifier: String, registerIfMissing: Bool) async throws -> String {
        let filters = ["filter[identifier]": identifier, "fields[bundleIds]": "identifier"]
        let listing: List<BundleID> = try await request("bundleIds", filters: filters)
        let matches = listing.data.filter { $0.attributes.identifier == identifier }
        if matches.count == 1, let bundle = matches.first { return bundle.id }
        guard matches.isEmpty, registerIfMissing else { throw AppleProvisioningError.bundleUnavailable(identifier) }

        let suffix = SHA256.hash(data: Data(identifier.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let body = ["data": ["type": "bundleIds", "attributes": [
            "identifier": identifier, "name": "AltStore TV \(suffix)", "platform": "UNIVERSAL"
        ]] as [String: Any]]
        do {
            let created: Single<BundleID> = try await request("bundleIds", body: body)
            guard created.data.attributes.identifier == identifier else { throw AppleProvisioningError.invalidResponse }
            return created.data.id
        } catch AppleProvisioningError.httpStatus(409) {
            let refreshed: List<BundleID> = try await request("bundleIds", filters: filters)
            let matching = refreshed.data.filter { $0.attributes.identifier == identifier }
            guard matching.count == 1, let bundle = matching.first else { throw AppleProvisioningError.bundleUnavailable(identifier) }
            return bundle.id
        }
    }

    private func profile(bundle: String, certificate: String, device: String) async throws -> Data {
        let day = Int(Date().timeIntervalSince1970 / 86_400)
        let identity = [bundle, certificate, device].joined(separator: ":")
        let suffix = SHA256.hash(data: Data(identity.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let name = "AltStore TV \(suffix) \(day)"
        let filters = ["filter[name]": name, "filter[profileType]": Self.profileType,
                       "filter[profileState]": "ACTIVE", "fields[profiles]": "profileContent"]
        let existing: List<Profile> = try await request("profiles", filters: filters)
        if let match = existing.data.first { return match.attributes.profileContent }

        let body: [String: Any] = ["data": [
            "type": "profiles",
            "attributes": ["name": name, "profileType": Self.profileType],
            "relationships": [
                "bundleId": ["data": ["type": "bundleIds", "id": bundle]],
                "certificates": ["data": [["type": "certificates", "id": certificate]]],
                "devices": ["data": [["type": "devices", "id": device]]]
            ]
        ]]
        do {
            let created: Single<Profile> = try await request("profiles", body: body)
            return created.data.attributes.profileContent
        } catch AppleProvisioningError.httpStatus(409) {
            let refreshed: List<Profile> = try await request("profiles", filters: filters)
            guard let match = refreshed.data.first else { throw AppleProvisioningError.httpStatus(409) }
            return match.attributes.profileContent
        }
    }

    private func request<Response: Decodable>(
        _ resource: String, filters: [String: String] = [:], body: [String: Any]? = nil
    ) async throws -> Response {
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.appleHost
        components.path = "/v1/" + resource
        if !filters.isEmpty {
            components.queryItems = filters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else { throw AppleProvisioningError.invalidResponse }
        return try await request(url, body: body)
    }

    private func request<Response: Decodable>(_ url: URL, body: [String: Any]? = nil) async throws -> Response {
        guard url.scheme == "https", url.host == Self.appleHost, url.port == nil || url.port == 443,
              url.user == nil, url.password == nil else { throw AppleProvisioningError.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue(try key.authorization(), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse,
              response.url?.scheme == "https", response.url?.host == Self.appleHost else {
            throw AppleProvisioningError.invalidResponse
        }
        guard (200..<300).contains(response.statusCode) else {
            throw AppleProvisioningError.httpStatus(response.statusCode)
        }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    private struct List<Attributes: Decodable>: Decodable {
        let data: [Resource<Attributes>]
        let links: PageLinks?
    }
    private struct PageLinks: Decodable { let next: URL? }
    private struct Single<Attributes: Decodable>: Decodable { let data: Resource<Attributes> }
    private struct Resource<Attributes: Decodable>: Decodable { let id: String; let attributes: Attributes }
    private struct Device: Decodable { let deviceClass: String; let status: String; let udid: String }
    struct IssuedCertificate {
        let data: Data
        let expiration: Date
    }
    struct RegisteredAppIdentifier: Identifiable, Sendable {
        let id: String
        let identifier: String
        let name: String?
    }
    private struct Certificate: Decodable {
        let certificateContent: Data
        let certificateType: String?
        let expirationDate: String?

        var expiration: Date? {
            guard let expirationDate else { return nil }
            let formatter = ISO8601DateFormatter()
            if let date = formatter.date(from: expirationDate) { return date }
            formatter.formatOptions.insert(.withFractionalSeconds)
            return formatter.date(from: expirationDate)
        }

        var issuedDevelopmentCertificate: IssuedCertificate? {
            guard certificateType == "DEVELOPMENT", let expiration else { return nil }
            return IssuedCertificate(data: certificateContent, expiration: expiration)
        }
    }
    private struct BundleID: Decodable {
        let identifier: String
        let name: String?
    }
    private struct Profile: Decodable { let profileContent: Data }
}

enum AppleProvisioningError: LocalizedError {
    case invalidKey
    case deviceUnavailable
    case certificateUnavailable
    case bundleUnavailable(String)
    case invalidResponse
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidKey:
            return NSLocalizedString("Import an App Store Connect team API key to renew profiles.", comment: "Provisioning key missing or invalid")
        case .deviceUnavailable:
            return NSLocalizedString("This Apple TV is unavailable in the developer team's device list.", comment: "Provisioning device unavailable")
        case .certificateUnavailable:
            return NSLocalizedString("The development certificate is unavailable in this developer team.", comment: "Provisioning certificate unavailable")
        case .bundleUnavailable(let identifier):
            let format = NSLocalizedString("The developer team needs a registered bundle ID for %@.", comment: "Provisioning App ID unavailable")
            return String(format: format, identifier)
        case .invalidResponse:
            return NSLocalizedString("App Store Connect did not return provisioning information.", comment: "Invalid provisioning response")
        case .httpStatus(let status):
            let format = NSLocalizedString("App Store Connect rejected the request (HTTP %ld).", comment: "Provisioning HTTP error")
            return String(format: format, status)
        }
    }
}
