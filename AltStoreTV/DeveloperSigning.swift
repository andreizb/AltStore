import AltSign
import CryptoKit
import Foundation
import Security
import ZIPFoundation

struct DeveloperSigning: Codable {
    let certificate: Data
    let certificatePassword: String?
    let deviceIdentifier: String
    let profiles: [Data]
    let provisioningKey: AppleProvisioningKey?
    let bundleIdentifiers: [String: String]?
    let bundleIdentifierPrefix: String?

    static var altStoreExpiration: Date? { installedProfile(in: .main)?.expirationDate }

    private static func installedProfile(in bundle: Bundle) -> ALTProvisioningProfile? {
        let url = bundle.bundleURL.appendingPathComponent("embedded.mobileprovision")
        guard let data = try? Data(contentsOf: url), data.count > 32,
              let profile = ALTProvisioningProfile(data: data),
              profile.bundleIdentifier == bundle.bundleIdentifier else { return nil }
        return profile
    }

    static func importFromAppData() throws {
        let url = try SetupAppData.file(named: "AltStoreSigning.plist")
        let configuration = try PropertyListDecoder().decode(DeveloperSigning.self, from: Data(contentsOf: url))
        if let identifiers = configuration.bundleIdentifiers {
            guard identifiers.keys.allSatisfy(IPAPackage.isBundleIdentifier),
                  identifiers.values.allSatisfy(IPAPackage.isBundleIdentifier),
                  Set(identifiers.keys.map { $0.lowercased() }).count == identifiers.count,
                  Set(identifiers.values.map { $0.lowercased() }).count == identifiers.count,
                  !identifiers.values.contains(where: { Bundle.main.bundleIdentifier?.caseInsensitiveCompare($0) == .orderedSame }) else {
                throw DeveloperSigningError.invalidBundleIdentifierMapping
            }
        }
        if let prefix = configuration.bundleIdentifierPrefix {
            guard IPAPackage.isBundleIdentifier(prefix), configuration.provisioningKey != nil else {
                throw DeveloperSigningError.invalidBundleIdentifierMapping
            }
        }
        let certificate = try configuration.signingCertificate()
        if let key = configuration.provisioningKey {
            _ = try key.authorization()
        } else {
            _ = try configuration.authorizedProfiles(configuration.profiles, for: certificate)
        }
        try DeviceKeychain.save(configuration, account: .signing)
        try FileManager.default.removeItem(at: url)
    }

    func automaticBundleIdentifier(for original: String) -> String? {
        guard let prefix = bundleIdentifierPrefix, IPAPackage.isBundleIdentifier(original) else { return nil }
        let suffix = SHA256.hash(data: Data(original.lowercased().utf8)).prefix(12)
            .map { String(format: "%02x", $0) }.joined()
        return "\(prefix).app-\(suffix)"
    }

    func sign(
        archive: URL, appPath: String, in directory: URL, renewProfiles: Bool,
        replacingBundleIdentifier: (original: String, installed: String)? = nil
    ) async throws -> (archive: URL, expires: Date) {
        let certificate = try signingCertificate()
        let importedProfiles = renewProfiles ? nil : try authorizedProfiles(profiles, for: certificate)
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

        if let identifiers = replacingBundleIdentifier {
            try IPAPackage.remapBundleIdentifiers(at: appURL, from: identifiers.original, to: identifiers.installed)
        }
        let registerBundleIdentifiers = renewProfiles && replacingBundleIdentifier.map {
            automaticBundleIdentifier(for: $0.original) == $0.installed
        } == true
        let expiration = try await signApp(
            at: appURL, certificate: certificate, importedProfiles: importedProfiles,
            remappedBundleIdentifier: replacingBundleIdentifier != nil, registerBundleIdentifiers: registerBundleIdentifiers
        )
        return (try Self.package(payload, in: directory), expiration)
    }

    func refreshAltStore(in bundle: Bundle, pairing: PairingConfiguration) async throws {
        guard let installedProfile = Self.installedProfile(in: bundle) else {
            throw DeveloperSigningError.missingAltStoreProfile
        }
        let certificate = try signingCertificate()
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let payload = directory.appendingPathComponent("Payload", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: directory) }
        try fileManager.createDirectory(at: payload, withIntermediateDirectories: false)
        let app = payload.appendingPathComponent(bundle.bundleURL.lastPathComponent, isDirectory: true)
        try fileManager.copyItem(at: bundle.bundleURL, to: app)

        _ = try await signApp(at: app, certificate: certificate, replacing: installedProfile)
        let archive = try Self.package(payload, in: directory)
        try IPAPackage.verifySignedTVPackage(at: archive, bundleIdentifier: installedProfile.bundleIdentifier, sha256: nil)
        try Task.checkCancellation()
        let installer = DeviceInstaller(pairingRecord: pairing.record, pairingPort: pairing.port)
        try await installer.installSignedIPA(at: archive)
    }

    private func signApp(
        at appURL: URL, certificate: ALTCertificate, importedProfiles: [String: ALTProvisioningProfile]? = nil,
        replacing installedProfile: ALTProvisioningProfile? = nil, remappedBundleIdentifier: Bool = false,
        registerBundleIdentifiers: Bool = false
    ) async throws -> Date {
        guard let app = ALTApplication(fileURL: appURL) else { throw CatalogInstallError.invalidIPA }
        let applications = [app] + Array(app.appExtensions)
        for application in applications {
            guard !application.hasPrivateEntitlements else { throw DeveloperSigningError.unsupportedEntitlements }
            if remappedBundleIdentifier,
               application.entitlements[.keychainAccessGroups] != nil || application.entitlements[.appGroups] != nil {
                throw DeveloperSigningError.unsupportedRemappedEntitlements
            }
            if let groups = application.entitlements[.keychainAccessGroups] {
                guard let groups = groups as? [String],
                      groups.allSatisfy({ $0.split(separator: ".").count >= 2 }) else {
                    throw DeveloperSigningError.unsupportedEntitlements
                }
            }
        }
        let bundleIDs = applications.map(\.bundleIdentifier)
        guard Set(bundleIDs).count == bundleIDs.count else { throw CatalogInstallError.invalidIPA }
        let profileLookup: [String: ALTProvisioningProfile]
        if let importedProfiles {
            profileLookup = importedProfiles
        } else {
            guard let provisioningKey else { throw AppleProvisioningError.invalidKey }
            guard let der = Self.certificateDER(from: certificate.data) else {
                throw DeveloperSigningError.invalidCertificate
            }
            let profileData = try await AppleProvisioning(key: provisioningKey).profiles(
                for: bundleIDs, deviceIdentifier: deviceIdentifier, certificateSerial: certificate.serialNumber,
                certificate: der, registerMissingBundleIdentifiers: registerBundleIdentifiers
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
        if let installedProfile {
            guard let currentIdentifier = installedProfile.entitlements[.applicationIdentifier] as? String,
                  mainProfile.entitlements[.applicationIdentifier] as? String == currentIdentifier,
                  mainProfile.teamIdentifier == installedProfile.teamIdentifier else {
                throw DeveloperSigningError.altStoreTeamMismatch
            }
            guard expiration > installedProfile.expirationDate else {
                throw DeveloperSigningError.altStoreProfileNotExtended
            }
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
        if installedProfile != nil {
            let embeddedProfile = appURL.appendingPathComponent("embedded.mobileprovision")
            guard try Data(contentsOf: embeddedProfile) == mainProfile.data else {
                throw DeveloperSigningError.signingFailed
            }
        }
        return expiration
    }

    private static func package(_ payload: URL, in directory: URL) throws -> URL {
        let signed = directory.appendingPathComponent("Signed.ipa")
        try FileManager.default.zipItem(at: payload, to: signed)
        return signed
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
    case missingAltStoreProfile
    case altStoreTeamMismatch
    case altStoreProfileNotExtended
    case invalidBundleIdentifierMapping
    case unsupportedRemappedEntitlements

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
        case .missingAltStoreProfile:
            return NSLocalizedString("The installed AltStore is missing a matching development profile.", comment: "AltStore self refresh")
        case .altStoreTeamMismatch:
            return NSLocalizedString("Use the same Apple Developer team that signed this copy of AltStore.", comment: "AltStore self refresh")
        case .altStoreProfileNotExtended:
            return NSLocalizedString("Apple did not issue a profile with a later expiration date for AltStore.", comment: "AltStore self refresh")
        case .invalidBundleIdentifierMapping:
            return NSLocalizedString("Check the bundle identifiers in the signing setup file.", comment: "Invalid signing bundle identifiers")
        case .unsupportedRemappedEntitlements:
            return NSLocalizedString("This app needs its original bundle identifier for App Groups or Keychain groups.", comment: "Signing with a different bundle identifier")
        }
    }
}
