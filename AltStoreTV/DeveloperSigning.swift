import AltSign
import Foundation
import Security
import ZIPFoundation

struct DeveloperSigning: Codable {
    let certificate: Data
    let certificatePassword: String?
    let deviceIdentifier: String
    let profiles: [Data]
    let provisioningKey: AppleProvisioningKey?

    static func importFromAppData() throws {
        let documents = try FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        )
        let url = documents.appendingPathComponent("AltStoreSigning.plist")
        let configuration = try PropertyListDecoder().decode(DeveloperSigning.self, from: Data(contentsOf: url))
        let certificate = try configuration.signingCertificate()
        if let key = configuration.provisioningKey {
            _ = try key.authorization()
        } else {
            _ = try configuration.authorizedProfiles(configuration.profiles, for: certificate)
        }
        try DeviceKeychain.save(configuration, account: .signing)
        try FileManager.default.removeItem(at: url)
    }

    func sign(
        archive: URL, appPath: String, in directory: URL, renewProfiles: Bool
    ) async throws -> (archive: URL, expires: Date) {
        let certificate = try signingCertificate()
        var profileLookup = renewProfiles ? [:] : try authorizedProfiles(profiles, for: certificate)
        let fileManager = FileManager.default
        let extracted = directory.appendingPathComponent("Unpacked", isDirectory: true)
        let inputApp = extracted.appendingPathComponent(appPath, isDirectory: true)
        try fileManager.createDirectory(at: extracted, withIntermediateDirectories: false)
        try fileManager.unzipItem(at: archive, to: extracted, skipCRC32: false, symlinksValidWithin: inputApp)

        let payload = directory.appendingPathComponent("Payload", isDirectory: true)
        try fileManager.createDirectory(at: payload, withIntermediateDirectories: false)
        let appURL = payload.appendingPathComponent(inputApp.lastPathComponent, isDirectory: true)
        let values = try inputApp.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else {
            throw CatalogInstallError.invalidIPA
        }
        try fileManager.moveItem(at: inputApp, to: appURL)

        guard let app = ALTApplication(fileURL: appURL) else { throw CatalogInstallError.invalidIPA }
        let applications = [app] + Array(app.appExtensions)
        for application in applications {
            guard !application.hasPrivateEntitlements else { throw DeveloperSigningError.unsupportedEntitlements }
            if let groups = application.entitlements[.keychainAccessGroups] {
                guard let groups = groups as? [String],
                      groups.allSatisfy({ $0.split(separator: ".").count >= 2 }) else {
                    throw DeveloperSigningError.unsupportedEntitlements
                }
            }
        }
        let bundleIDs = applications.map(\.bundleIdentifier)
        guard Set(bundleIDs).count == bundleIDs.count else { throw CatalogInstallError.invalidIPA }
        if renewProfiles {
            guard let provisioningKey else { throw AppleProvisioningError.invalidKey }
            guard let der = Self.certificateDER(from: certificate.data) else {
                throw DeveloperSigningError.invalidCertificate
            }
            let profileData = try await AppleProvisioning(key: provisioningKey).profiles(
                for: bundleIDs, deviceIdentifier: deviceIdentifier, certificateSerial: certificate.serialNumber, certificate: der
            )
            profileLookup = try authorizedProfiles(profileData, for: certificate)
        }
        let appProfiles = try bundleIDs.map { identifier in
            guard let profile = profileLookup[identifier] else { throw DeveloperSigningError.noProfile(identifier) }
            return profile
        }

        guard let mainProfile = appProfiles.first, let expiration = appProfiles.map(\.expirationDate).min() else {
            throw CatalogInstallError.invalidIPA
        }
        let team = ALTTeam(name: mainProfile.teamName, identifier: mainProfile.teamIdentifier, type: .unknown, account: ALTAccount())
        let signer = ALTSigner(team: team, certificate: certificate)
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            _ = signer.signApp(at: appURL, provisioningProfiles: appProfiles) { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: DeveloperSigningError.signingFailed)
                }
            }
        }
        try Task.checkCancellation()

        let signed = directory.appendingPathComponent("Signed.ipa")
        try fileManager.zipItem(at: payload, to: signed)
        return (signed, expiration)
    }

    private func signingCertificate() throws -> ALTCertificate {
        let password = certificatePassword ?? ""
        let options = [kSecImportExportPassphrase as String: password] as CFDictionary
        var identities: CFArray?
        guard SecPKCS12Import(certificate as CFData, options, &identities) == errSecSuccess,
              let certificate = ALTCertificate(p12Data: certificate, password: password),
              Self.certificateDER(from: certificate.data) != nil,
              certificate.privateKey != nil else {
            throw DeveloperSigningError.invalidCertificate
        }
        return certificate
    }

    private func authorizedProfiles(_ profileData: [Data], for certificate: ALTCertificate) throws -> [String: ALTProvisioningProfile] {
        guard let certificateData = Self.certificateDER(from: certificate.data) else {
            throw DeveloperSigningError.invalidCertificate
        }

        var authorized: [String: ALTProvisioningProfile] = [:]
        for data in profileData {
            guard data.count > 32, let profile = ALTProvisioningProfile(data: data),
                  profile.expirationDate > Date(),
                  profile.deviceIDs.contains(where: { $0.caseInsensitiveCompare(deviceIdentifier) == .orderedSame }),
                  profile.certificates.contains(where: { Self.certificateDER(from: $0.data) == certificateData }) else {
                throw DeveloperSigningError.invalidProfile
            }
            guard authorized.updateValue(profile, forKey: profile.bundleIdentifier) == nil else {
                throw DeveloperSigningError.invalidProfile
            }
        }
        guard !authorized.isEmpty else { throw DeveloperSigningError.invalidProfile }
        return authorized
    }

    private static func certificateDER(from pem: Data?) -> Data? {
        guard let pem, let text = String(data: pem, encoding: .utf8) else { return nil }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.first == "-----BEGIN CERTIFICATE-----", lines.last == "-----END CERTIFICATE-----" else {
            return nil
        }
        return Data(base64Encoded: lines.dropFirst().dropLast().joined())
    }
}

enum DeveloperSigningError: LocalizedError {
    case invalidCertificate
    case invalidProfile
    case noProfile(String)
    case unsupportedEntitlements
    case missingIdentity
    case signingFailed

    var errorDescription: String? {
        switch self {
        case .invalidCertificate:
            return NSLocalizedString("The PKCS#12 file needs a valid signing certificate and private key.", comment: "Invalid signing certificate")
        case .invalidProfile:
            return NSLocalizedString("Each app needs a current profile for this Apple TV and the imported certificate.", comment: "Invalid provisioning profile")
        case .noProfile(let identifier):
            let format = NSLocalizedString("There is no provisioning profile for %@.", comment: "Missing app profile")
            return String(format: format, identifier)
        case .unsupportedEntitlements:
            return NSLocalizedString("This app contains entitlements that cannot be signed.", comment: "Unsupported entitlements")
        case .missingIdentity:
            return NSLocalizedString("Import a development signing identity in Setup first.", comment: "Missing signing identity")
        case .signingFailed:
            return NSLocalizedString("AltStore could not sign this app.", comment: "Signing process failed")
        }
    }
}
