import CryptoKit
import Foundation

enum CatalogInstaller {
    struct Download {
        let archive: URL
        let directory: URL
    }

    struct Installation {
        let expiration: Date?
        let releaseChecksum: String?
    }

    static func install(
        _ version: SourceCatalog.Version, bundleIdentifier: String, installedAs installedIdentifier: String,
        pairing: PairingConfiguration,
        signing: DeveloperSigning?, renewProfiles: Bool, download: Download? = nil, releaseChecksum: String? = nil
    ) async throws -> Installation {
        guard version.isCompatibleWithCurrentTV else { throw CatalogInstallError.unsupportedTVOS }
        let expectedChecksum = releaseChecksum ?? version.sha256
        if let releaseChecksum, let advertised = version.sha256,
           advertised.caseInsensitiveCompare(releaseChecksum) != .orderedSame {
            throw CatalogInstallError.invalidChecksum
        }

        func installRelease(_ download: Download, verifiedChecksum: String? = nil) async throws -> Installation {
            let checksum: String?
            if renewProfiles {
                let verified = try verifiedChecksum ?? IPAPackage.checksum(of: download.archive)
                guard expectedChecksum == nil || verified == expectedChecksum?.lowercased() else {
                    throw CatalogInstallError.invalidChecksum
                }
                checksum = verified
            } else {
                checksum = nil
            }
            let expiration = try await install(
                download, bundleIdentifier: bundleIdentifier, installedAs: installedIdentifier,
                sha256: checksum == nil ? expectedChecksum : nil, pairing: pairing, signing: signing, renewProfiles: renewProfiles
            )
            if let checksum, !Task.isCancelled {
                retain(download.archive, for: bundleIdentifier, checksum: checksum)
            }
            return Installation(expiration: expiration, releaseChecksum: checksum)
        }

        if let download {
            return try await installRelease(download)
        }
        if renewProfiles, let releaseChecksum,
           let cached = cachedRelease(for: bundleIdentifier, checksum: releaseChecksum) {
            return try await withWorkingDirectory { directory in
                try await installRelease(Download(archive: cached, directory: directory), verifiedChecksum: releaseChecksum)
            }
        }
        try Task.checkCancellation()
        guard let source = version.downloadURL else { throw CatalogInstallError.invalidDownloadURL }
        return try await withDownload(from: source) { try await installRelease($0) }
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

        return try await withWorkingDirectory { directory in
            let archive = directory.appendingPathComponent("Original.ipa")
            try fileManager.moveItem(at: download, to: archive)
            return try await use(Download(archive: archive, directory: directory))
        }
    }

    private static func withWorkingDirectory<Value>(_ use: (URL) async throws -> Value) async throws -> Value {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: directory) }
        return try await use(directory)
    }

    private static func cacheDirectory(for bundleIdentifier: String) throws -> URL {
        let identifier = SHA256.hash(data: Data(bundleIdentifier.utf8)).map { String(format: "%02x", $0) }.joined()
        let base = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        return base.appendingPathComponent("AltStoreReleases", isDirectory: true).appendingPathComponent(identifier, isDirectory: true)
    }

    private static func cachedRelease(for bundleIdentifier: String, checksum: String) -> URL? {
        guard checksum.utf8.count == 64, checksum.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let directory = try? cacheDirectory(for: bundleIdentifier) else { return nil }
        let archive = directory.appendingPathComponent(checksum).appendingPathExtension("ipa")
        let values = try? archive.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values?.isRegularFile == true, values?.isSymbolicLink == false,
              (try? IPAPackage.checksum(of: archive)) == checksum else { return nil }
        return archive
    }

    private static func retain(_ archive: URL, for bundleIdentifier: String, checksum: String) {
        guard let directory = try? cacheDirectory(for: bundleIdentifier) else { return }
        let destination = directory.appendingPathComponent(checksum).appendingPathExtension("ipa")
        guard archive != destination else { return }
        let fileManager = FileManager.default
        let staging = directory.appendingPathComponent(UUID().uuidString)
        defer { try? fileManager.removeItem(at: staging) }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try fileManager.copyItem(at: archive, to: staging)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: staging, to: destination)
        } catch {
            // The cache can be evicted or unavailable while the installed release remains valid.
        }
    }

    static func discardCachedReleases(for bundleIdentifier: String, preserving checksum: String? = nil) {
        let fileManager = FileManager.default
        guard let directory = try? cacheDirectory(for: bundleIdentifier) else { return }
        guard let checksum else {
            try? fileManager.removeItem(at: directory)
            return
        }
        let entries = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where entry.lastPathComponent != checksum + ".ipa" {
            try? fileManager.removeItem(at: entry)
        }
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
