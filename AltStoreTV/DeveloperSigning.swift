import AltStoreTVSigning
import CryptoKit
import Foundation
import Security
import ZIPFoundation

struct DeveloperSigning: Codable {
    struct RenewalCertificate: Codable {
        let data: Data
        let privateKey: Data
    }

    private struct PendingCertificateRequest: Codable {
        let issuerID: String
        let privateKey: Data
    }

    let certificate: Data
    let certificatePassword: String?
    let deviceIdentifier: String
    let profiles: [Data]
    let provisioningKey: AppleProvisioningKey?
    let bundleIdentifiers: [String: String]?
    let bundleIdentifierPrefix: String?
    let renewalCertificate: RenewalCertificate?

    static var altStoreExpiration: Date? { installedProfile(in: .main)?.expirationDate }

    private static func installedProfile(in bundle: Bundle) -> ALTProvisioningProfile? {
        let url = bundle.bundleURL.appendingPathComponent("embedded.mobileprovision")
        guard let data = try? Data(contentsOf: url), data.count > 32,
              let profile = ALTProvisioningProfile(data: data),
              profile.bundleIdentifier == bundle.bundleIdentifier else { return nil }
        return profile
    }

    static func importFromAppData() throws -> SetupAppData.Cleanup {
        let file = try SetupAppData.read(named: "AltStoreSigning.plist")
        var configuration = try PropertyListDecoder().decode(DeveloperSigning.self, from: file.data)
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
        if configuration.renewalCertificate != nil {
            _ = try configuration.signingCertificate(renewingProfiles: true)
        } else {
            configuration = configuration.retainingRenewedCertificate()
        }
        if let key = configuration.provisioningKey {
            _ = try key.authorization()
        } else {
            _ = try configuration.authorizedProfiles(configuration.profiles, for: certificate)
        }
        try DeviceKeychain.save(configuration, account: .signing)
        return file.removeIfUnchanged()
    }

    private func retainingRenewedCertificate() -> DeveloperSigning {
        guard let provisioningKey,
              let saved = try? DeviceKeychain.load(DeveloperSigning.self, account: .signing),
              let savedKey = saved.provisioningKey,
              let renewal = saved.renewalCertificate,
              savedKey.issuerID.caseInsensitiveCompare(provisioningKey.issuerID) == .orderedSame,
              saved.deviceIdentifier.caseInsensitiveCompare(deviceIdentifier) == .orderedSame,
              saved.certificate == certificate, saved.certificatePassword == certificatePassword else {
            return self
        }
        let restored = withRenewalCertificate(renewal)
        return (try? restored.signingCertificate(renewingProfiles: true)) == nil ? self : restored
    }

    private func withRenewalCertificate(_ renewal: RenewalCertificate) -> DeveloperSigning {
        DeveloperSigning(certificate: certificate, certificatePassword: certificatePassword, deviceIdentifier: deviceIdentifier,
                         profiles: profiles, provisioningKey: provisioningKey, bundleIdentifiers: bundleIdentifiers,
                         bundleIdentifierPrefix: bundleIdentifierPrefix, renewalCertificate: renewal)
    }

    func automaticBundleIdentifier(for original: String) -> String? {
        guard let prefix = bundleIdentifierPrefix, IPAPackage.isBundleIdentifier(original) else { return nil }
        let suffix = SHA256.hash(data: Data(original.lowercased().utf8)).prefix(12)
            .map { String(format: "%02x", $0) }.joined()
        return "\(prefix).app-\(suffix)"
    }

    func certificateExpiration() async throws -> Date {
        guard let provisioningKey else { throw AppleProvisioningError.invalidKey }
        let signing = try signingCertificate(renewingProfiles: true)
        guard let der = Self.certificateDER(from: signing.data) else { throw DeveloperSigningError.invalidCertificate }
        return try await AppleProvisioning(key: provisioningKey).certificateExpiration(serial: signing.serialNumber, matching: der)
    }

    static func hasPendingCertificateRequest() throws -> Bool {
        try DeviceKeychain.load(PendingCertificateRequest.self, account: .certificateRequest) != nil
    }

    func renewCertificate(recoverOnly: Bool = false) async throws -> Date {
        guard let provisioningKey else { throw AppleProvisioningError.invalidKey }
        let api = AppleProvisioning(key: provisioningKey)
        _ = try await certificateExpiration()
        if let pending = try DeviceKeychain.load(PendingCertificateRequest.self, account: .certificateRequest) {
            guard pending.issuerID.caseInsensitiveCompare(provisioningKey.issuerID) == .orderedSame else {
                throw DeveloperSigningError.certificateRequestTeamMismatch
            }
            guard let publicKey = Self.publicKey(forRSAPrivateKey: pending.privateKey) else {
                throw DeveloperSigningError.invalidCertificate
            }
            guard let issued = try await api.findDevelopmentCertificate(matching: { Self.publicKey(forCertificate: $0) == publicKey }) else {
                throw DeveloperSigningError.certificateRequestPending
            }
            return try saveRenewedCertificate(issued, privateKey: pending.privateKey)
        }
        guard !recoverOnly else { throw DeveloperSigningError.certificateRequestMissing }

        let request = try Self.makeCertificateRequest()
        let pending = PendingCertificateRequest(issuerID: provisioningKey.issuerID, privateKey: request.privateKey)
        try DeviceKeychain.save(pending, account: .certificateRequest)
        let issued: AppleProvisioning.IssuedCertificate
        do {
            issued = try await api.issueDevelopmentCertificate(csr: request.csr)
        } catch AppleProvisioningError.httpStatus(let status) where [400, 401, 403, 404, 422, 429].contains(status) {
            try DeviceKeychain.delete(.certificateRequest)
            throw AppleProvisioningError.httpStatus(status)
        }
        guard Self.publicKey(forCertificate: issued.data) == request.publicKey else {
            throw DeveloperSigningError.invalidCertificate
        }
        return try saveRenewedCertificate(issued, privateKey: request.privateKey)
    }

    private func saveRenewedCertificate(_ issued: AppleProvisioning.IssuedCertificate, privateKey: Data) throws -> Date {
        guard issued.expiration > Date(), ALTCertificate(data: issued.data) != nil else {
            throw DeveloperSigningError.invalidCertificate
        }
        let updated = withRenewalCertificate(RenewalCertificate(data: issued.data, privateKey: privateKey))
        try DeviceKeychain.save(updated, account: .signing)
        try DeviceKeychain.delete(.certificateRequest)
        return issued.expiration
    }

    func sign(
        archive: URL, appPath: String, in directory: URL, renewProfiles: Bool,
        replacingBundleIdentifier: (original: String, installed: String)? = nil
    ) async throws -> (archive: URL, expires: Date) {
        let certificate = try signingCertificate(renewingProfiles: renewProfiles)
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
        let certificate = try signingCertificate(renewingProfiles: true)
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

    private func signingCertificate(renewingProfiles: Bool = false) throws -> ALTCertificate {
        if renewingProfiles, let renewalCertificate {
            guard let certificate = ALTCertificate(data: renewalCertificate.data),
                  let publicKey = Self.publicKey(forRSAPrivateKey: renewalCertificate.privateKey),
                  publicKey == Self.publicKey(forCertificate: renewalCertificate.data) else {
                throw DeveloperSigningError.invalidCertificate
            }
            certificate.privateKey = renewalCertificate.privateKey
            return certificate
        }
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
        der(fromPEM: pem, label: "CERTIFICATE")
    }

    private static func der(fromPEM pem: Data?, label: String) -> Data? {
        guard let pem, let text = String(data: pem, encoding: .utf8) else { return nil }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.first == "-----BEGIN \(label)-----", lines.last == "-----END \(label)-----" else {
            return nil
        }
        return Data(base64Encoded: lines.dropFirst().dropLast().joined())
    }

    private static func publicKey(forRSAPrivateKey pem: Data) -> Data? {
        let attributes = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPrivate]
        guard let der = der(fromPEM: pem, label: "RSA PRIVATE KEY"),
              let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil),
              let publicKey = SecKeyCopyPublicKey(key),
              let encoded = SecKeyCopyExternalRepresentation(publicKey, nil) else { return nil }
        return encoded as Data
    }

    private static func publicKey(forCertificate der: Data) -> Data? {
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let key = SecCertificateCopyKey(certificate), let data = SecKeyCopyExternalRepresentation(key, nil) else { return nil }
        return data as Data
    }

    private static func makeCertificateRequest() throws -> (csr: String, privateKey: Data, publicKey: Data) {
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
              let keyData = SecKeyCopyExternalRepresentation(key, nil),
              let publicKey = SecKeyCopyPublicKey(key), let publicKeyData = SecKeyCopyExternalRepresentation(publicKey, nil) else {
            throw DeveloperSigningError.certificateRequestFailed
        }

        // PKCS #10 request with a common name and an RSA subject public key.
        let commonNameOID = Data([0x06, 0x03, 0x55, 0x04, 0x03])
        let commonName = derElement(0x30, commonNameOID + derElement(0x0c, Data("AltStore TV".utf8)))
        let subject = derElement(0x30, derElement(0x31, commonName))
        let subjectKey = derElement(0x30, rsaAlgorithm(0x01) + derElement(0x03, Data([0]) + (publicKeyData as Data)))
        let information = derElement(0x30, Data([0x02, 0x01, 0x00]) + subject + subjectKey + Data([0xa0, 0x00]))
        guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, information as CFData, nil) else {
            throw DeveloperSigningError.certificateRequestFailed
        }
        let request = derElement(0x30, information + rsaAlgorithm(0x0b) + derElement(0x03, Data([0]) + (signature as Data)))
        let csr = pem(request, label: "CERTIFICATE REQUEST")
        return (csr, Data(pem(keyData as Data, label: "RSA PRIVATE KEY").utf8), publicKeyData as Data)
    }

    private static func rsaAlgorithm(_ identifier: UInt8) -> Data {
        let oid = Data([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, identifier])
        return derElement(0x30, oid + Data([0x05, 0x00]))
    }

    private static func derElement(_ tag: UInt8, _ value: Data) -> Data {
        if value.count < 128 { return Data([tag, UInt8(value.count)]) + value }
        let length = withUnsafeBytes(of: value.count.bigEndian) { Data($0.drop(while: { $0 == 0 })) }
        return Data([tag, 0x80 | UInt8(length.count)]) + length + value
    }

    private static func pem(_ data: Data, label: String) -> String {
        let text = data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(text)\n-----END \(label)-----\n"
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
    case certificateRequestFailed
    case certificateRequestPending
    case certificateRequestTeamMismatch
    case certificateRequestMissing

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
            return NSLocalizedString("Import a development signing identity in Settings first.", comment: "Missing signing identity")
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
        case .certificateRequestFailed:
            return NSLocalizedString("Could not prepare a new Apple Development certificate request.", comment: "Development certificate renewal")
        case .certificateRequestPending:
            return NSLocalizedString("The certificate request is still pending. Check again after Apple lists the new certificate.", comment: "Development certificate renewal")
        case .certificateRequestTeamMismatch:
            return NSLocalizedString("The pending certificate request belongs to a different Apple Developer team.", comment: "Development certificate renewal")
        case .certificateRequestMissing:
            return NSLocalizedString("There is no pending certificate request on this Apple TV.", comment: "Development certificate renewal")
        }
    }
}
