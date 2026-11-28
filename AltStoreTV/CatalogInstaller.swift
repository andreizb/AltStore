import Foundation

enum CatalogInstaller {
    struct Download {
        let archive: URL
        let directory: URL
    }

    static func install(
        _ version: SourceCatalog.Version, bundleIdentifier: String, installedAs installedIdentifier: String,
        pairing: PairingConfiguration,
        signing: DeveloperSigning?, renewProfiles: Bool, download: Download? = nil
    ) async throws -> Date? {
        guard version.isCompatibleWithCurrentTV else { throw CatalogInstallError.unsupportedTVOS }
        if let download {
            return try await install(download, bundleIdentifier: bundleIdentifier, installedAs: installedIdentifier,
                                     sha256: version.sha256, pairing: pairing, signing: signing, renewProfiles: renewProfiles)
        }
        guard let source = version.downloadURL else { throw CatalogInstallError.invalidDownloadURL }
        return try await withDownload(from: source) { download in
            try await install(download, bundleIdentifier: bundleIdentifier, installedAs: installedIdentifier,
                              sha256: version.sha256, pairing: pairing, signing: signing, renewProfiles: renewProfiles)
        }
    }

    static func withDownload<Value>(from source: URL, _ use: (Download) async throws -> Value) async throws -> Value {
        guard accepts(source) else {
            throw CatalogInstallError.invalidDownloadURL
        }

        let (download, response) = try await URLSession.shared.download(from: source)
        let fileManager = FileManager.default
        defer { try? fileManager.removeItem(at: download) }
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              let finalURL = response.url, accepts(finalURL) else {
            throw CatalogInstallError.downloadFailed
        }

        let directory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: directory) }
        let archive = directory.appendingPathComponent("Original.ipa")
        try fileManager.moveItem(at: download, to: archive)
        return try await use(Download(archive: archive, directory: directory))
    }

    private static func install(
        _ download: Download, bundleIdentifier: String, installedAs installedIdentifier: String, sha256: String?,
        pairing: PairingConfiguration, signing: DeveloperSigning?, renewProfiles: Bool
    ) async throws -> Date? {
        let archive = download.archive
        let signedArchive: URL
        let expiration: Date?
        if let signing {
            let input = try IPAPackage.inspect(at: archive, bundleIdentifier: bundleIdentifier, sha256: sha256)
            try Task.checkCancellation()
            let replacement = installedIdentifier == bundleIdentifier ? nil : (original: bundleIdentifier, installed: installedIdentifier)
            let signed = try await signing.sign(
                archive: archive, appPath: input.appPath, in: download.directory, renewProfiles: renewProfiles,
                replacingBundleIdentifier: replacement
            )
            signedArchive = signed.archive
            expiration = signed.expires
            try IPAPackage.verifySignedTVPackage(at: signedArchive, bundleIdentifier: installedIdentifier, sha256: nil)
        } else {
            try IPAPackage.verifySignedTVPackage(at: archive, bundleIdentifier: bundleIdentifier, sha256: sha256)
            signedArchive = archive
            expiration = nil
        }
        try Task.checkCancellation()
        let installer = DeviceInstaller(pairingRecord: pairing.record, pairingPort: pairing.port)
        try await installer.installSignedIPA(at: signedArchive)
        return expiration
    }

    private static func accepts(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return parts.scheme?.lowercased() == "https" && !(parts.host ?? "").isEmpty &&
            parts.user == nil && parts.password == nil
    }
}

enum CatalogInstallError: LocalizedError {
    case busy
    case missingPairing
    case invalidDownloadURL
    case downloadFailed
    case invalidChecksum
    case invalidIPA
    case wrongPlatform
    case unsupportedTVOS
    case wrongBundle
    case missingSignature
    case bundleIdentifierInUse(String)
    case remappingRequiresSigning

    var errorDescription: String? {
        switch self {
        case .busy:
            return NSLocalizedString("Wait for the current installation or refresh to finish.", comment: "Another app operation is running")
        case .missingPairing:
            return NSLocalizedString("Verify your pairing in Settings before installing apps.", comment: "Install needs pairing")
        case .invalidDownloadURL:
            return NSLocalizedString("This version needs an HTTPS download URL.", comment: "Invalid IPA download URL")
        case .downloadFailed:
            return NSLocalizedString("The server did not return an IPA over HTTPS.", comment: "IPA download error")
        case .invalidChecksum:
            return NSLocalizedString("The IPA checksum differs from the source.", comment: "IPA hash mismatch")
        case .invalidIPA:
            return NSLocalizedString("Could not read the app information in this IPA.", comment: "IPA format error")
        case .wrongPlatform:
            return NSLocalizedString("This IPA does not target an Apple TV device.", comment: "IPA platform mismatch")
        case .unsupportedTVOS:
            return NSLocalizedString("This version is incompatible with the version of tvOS on this Apple TV.", comment: "App operating system requirement")
        case .wrongBundle:
            return NSLocalizedString("The app in this IPA differs from the app listed in the source.", comment: "IPA bundle ID mismatch")
        case .missingSignature:
            return NSLocalizedString("This IPA needs a signature and provisioning profile for your Apple TV.", comment: "IPA signature missing")
        case .bundleIdentifierInUse(let identifier):
            let format = NSLocalizedString("The bundle identifier %@ is already used by AltStore or another app.", comment: "Install bundle identifier collision")
            return String(format: format, identifier)
        case .remappingRequiresSigning:
            return NSLocalizedString("Choose a signing option to keep this app's installed bundle identifier.", comment: "Install update for a renamed app")
        }
    }
}
