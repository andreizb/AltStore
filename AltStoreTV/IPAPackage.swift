import Foundation
import CryptoKit
import ZIPFoundation

struct IPAPackage {
    private static let limit = 1024 * 1024

    static func verifySignedTVPackage(at url: URL, bundleIdentifier: String, sha256: String?) throws {
        if let sha256 { try verifyChecksum(of: url, expected: sha256) }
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
        }

        guard let info = try? PropertyListDecoder().decode(Manifest.self, from: manifestData) else {
            throw CatalogInstallError.invalidIPA
        }
        guard info.CFBundleSupportedPlatforms.contains("AppleTVOS"), info.UIDeviceFamily.contains(3) else {
            throw CatalogInstallError.wrongPlatform
        }
        guard info.CFBundleIdentifier == bundleIdentifier else { throw CatalogInstallError.wrongBundle }

        let appPath = manifest.path.dropLast("Info.plist".count)
        guard archive[appPath + "embedded.mobileprovision"]?.type == .file,
              archive[appPath + "_CodeSignature/CodeResources"]?.type == .file else {
            throw CatalogInstallError.missingSignature
        }
    }

    private static func verifyChecksum(of file: URL, expected: String) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 256 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == expected.lowercased() else { throw CatalogInstallError.invalidChecksum }
    }
}
