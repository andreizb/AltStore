import Foundation
import CryptoKit
import ZIPFoundation

struct IPAPackage {
    struct Contents {
        let appPath: String
        let hasSigningFiles: Bool
        let bundleIdentifier: String
        let name: String
        let version: String
        let buildVersion: String?
    }

    private static let limit = 1024 * 1024
    private static let bundleIdentifierCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-.")

    static func isBundleIdentifier(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count > 1 && parts.allSatisfy { !$0.isEmpty } &&
            value.unicodeScalars.allSatisfy(bundleIdentifierCharacters.contains)
    }

    static func remapBundleIdentifiers(at app: URL, from original: String, to installed: String) throws {
        guard isBundleIdentifier(original), isBundleIdentifier(installed) else {
            throw DeveloperSigningError.invalidBundleIdentifierMapping
        }
        let fileManager = FileManager.default
        let plugins = app.appendingPathComponent("PlugIns", isDirectory: true)
        var bundles = [app]
        if fileManager.fileExists(atPath: plugins.path) {
            let values = try plugins.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else { throw CatalogInstallError.invalidIPA }
            bundles += try fileManager.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension.lowercased() == "appex" }
        }

        var manifests: [(url: URL, data: Data)] = []
        var identifiers: Set<String> = []
        for bundle in bundles {
            let url = bundle.appendingPathComponent("Info.plist")
            let bundleValues = try bundle.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let manifestValues = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard bundleValues.isDirectory == true, bundleValues.isSymbolicLink == false,
                  manifestValues.isRegularFile == true, manifestValues.isSymbolicLink == false,
                  let size = manifestValues.fileSize, size <= limit,
                  var info = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any],
                  let identifier = info["CFBundleIdentifier"] as? String,
                  isBundleIdentifier(identifier), identifiers.insert(identifier).inserted else {
                throw CatalogInstallError.invalidIPA
            }
            guard bundle == app ? identifier == original : identifier.hasPrefix(original + ".") else {
                throw DeveloperSigningError.invalidBundleIdentifierMapping
            }
            let newIdentifier = installed + identifier.dropFirst(original.count)
            info["CFBundleIdentifier"] = newIdentifier
            if let tasks = info["BGTaskSchedulerPermittedIdentifiers"] as? [String] {
                info["BGTaskSchedulerPermittedIdentifiers"] = tasks.map { task in
                    task.hasPrefix(identifier + ".") ? newIdentifier + task.dropFirst(identifier.count) : task
                }
            }
            manifests.append((url, try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)))
        }
        for manifest in manifests {
            try manifest.data.write(to: manifest.url, options: .atomic)
        }
    }

    static func verifySignedTVPackage(at url: URL, bundleIdentifier: String, sha256: String?) throws {
        guard try inspect(at: url, bundleIdentifier: bundleIdentifier, sha256: sha256).hasSigningFiles else {
            throw CatalogInstallError.missingSignature
        }
    }

    static func inspect(at url: URL, bundleIdentifier: String? = nil, sha256: String?) throws -> Contents {
        if let sha256, try checksum(of: url) != sha256.lowercased() { throw CatalogInstallError.invalidChecksum }
        guard let archive = try? Archive(url: url, accessMode: .read, pathEncoding: nil) else {
            throw CatalogInstallError.invalidIPA
        }
        var appManifest: Entry?
        for entry in archive {
            let parts = entry.path.split(separator: "/", omittingEmptySubsequences: false)
            if parts.count == 3 && parts[0] == "Payload" && parts[1].hasSuffix(".app") && parts[2] == "Info.plist" {
                guard appManifest == nil else { throw CatalogInstallError.invalidIPA }
                appManifest = entry
            }
        }
        guard let manifest = appManifest, manifest.type == .file, manifest.uncompressedSize <= limit else {
            throw CatalogInstallError.invalidIPA
        }

        var manifestData = Data()
        let checksum = try archive.extract(manifest) { chunk in
            guard chunk.count <= limit - manifestData.count else { throw CatalogInstallError.invalidIPA }
            manifestData.append(chunk)
        }
        guard checksum == manifest.checksum else { throw CatalogInstallError.invalidIPA }

        struct Manifest: Decodable {
            let CFBundleIdentifier: String
            let CFBundleSupportedPlatforms: [String]
            let UIDeviceFamily: [Int]
            let CFBundleDisplayName: String?
            let CFBundleName: String?
            let CFBundleShortVersionString: String?
            let CFBundleVersion: String?
            let MinimumOSVersion: String?
        }

        guard let info = try? PropertyListDecoder().decode(Manifest.self, from: manifestData) else {
            throw CatalogInstallError.invalidIPA
        }
        guard info.CFBundleSupportedPlatforms.contains("AppleTVOS"), info.UIDeviceFamily.contains(3) else {
            throw CatalogInstallError.wrongPlatform
        }
        #if os(tvOS)
        guard SourceCatalog.Version.supports(ProcessInfo.processInfo.operatingSystemVersion, minimum: info.MinimumOSVersion) else {
            throw CatalogInstallError.unsupportedTVOS
        }
        #endif
        guard bundleIdentifier == nil || info.CFBundleIdentifier == bundleIdentifier else { throw CatalogInstallError.wrongBundle }

        let appPath = String(manifest.path.dropLast("/Info.plist".count))
        let hasSigningFiles = archive[appPath + "/embedded.mobileprovision"]?.type == .file &&
            archive[appPath + "/_CodeSignature/CodeResources"]?.type == .file
        return Contents(appPath: appPath, hasSigningFiles: hasSigningFiles, bundleIdentifier: info.CFBundleIdentifier,
                        name: info.CFBundleDisplayName ?? info.CFBundleName ?? info.CFBundleIdentifier,
                        version: info.CFBundleShortVersionString ?? info.CFBundleVersion ?? "1.0",
                        buildVersion: info.CFBundleVersion)
    }

    static func checksum(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 256 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
