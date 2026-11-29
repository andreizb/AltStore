import AltSign
import Foundation
import UIKit
import ZIPFoundation

struct AppleTVInstalledApp: Codable, Identifiable {
    let source: UUID
    let deviceIdentifier: String
    let teamIdentifier: String
    let bundleIdentifier: String
    let name: String
    let expiration: Date

    var id: String { bundleIdentifier }
}

enum AppleTVInstall {
    struct SigningSession {
        let team: ALTTeam
        let certificate: ALTCertificate
        let session: ALTAppleAPISession

        @MainActor
        static func authenticate(presenter: UIViewController) async throws -> Self {
            try await withCheckedThrowingContinuation { continuation in
                let context = AuthenticatedOperationContext()
                context.allowsCertificateRevocation = false
                AppManager.shared.authenticate(presentingViewController: presenter, context: context) { result in
                    continuation.resume(with: result.map { Self(team: $0.0, certificate: $0.1, session: $0.2) })
                }
            }
        }

        func register(_ tv: AppleTVConnection) async throws {
            let api = ALTAppleAPI.shared
            let devices = try await api.fetchDevices(for: team, types: .appletv, session: session)
            if !devices.contains(where: { $0.identifier.caseInsensitiveCompare(tv.deviceIdentifier) == .orderedSame }) {
                let device = try await api.registerDevice(name: tv.name, identifier: tv.deviceIdentifier, type: .appletv,
                                                          team: team, session: session)
                guard device.identifier.caseInsensitiveCompare(tv.deviceIdentifier) == .orderedSame else {
                    throw AppleTVConnectionError.wrongDevice
                }
            }
        }

        func profiles(for apps: [ALTApplication], deviceIdentifier: String) async throws -> [ALTProvisioningProfile] {
            let api = ALTAppleAPI.shared
            let appIDs = try await api.fetchAppIDs(for: team, session: session)
            var profiles: [ALTProvisioningProfile] = []
            for app in apps {
                try Task.checkCancellation()
                let appID: ALTAppID
                if let existing = appIDs.first(where: { $0.bundleIdentifier == app.bundleIdentifier }) {
                    appID = existing
                } else {
                    appID = try await api.addAppID(withName: app.name, bundleIdentifier: app.bundleIdentifier, team: team, session: session)
                }
                let profile = try await api.fetchProvisioningProfile(for: appID, deviceType: .appletv, team: team, session: session)
                guard let data = certificate.data, profile.teamIdentifier == team.identifier,
                      profile.bundleIdentifier == app.bundleIdentifier, profile.expirationDate > Date(),
                      profile.deviceIDs.contains(where: { $0.caseInsensitiveCompare(deviceIdentifier) == .orderedSame }),
                      profile.certificates.contains(where: { $0.data == data }) else {
                    throw AppleTVSigningError.invalidProfile(app.bundleIdentifier)
                }
                profiles.append(profile)
            }
            return profiles
        }
    }

    static func apps(for tv: AppleTVConnection) throws -> [AppleTVInstalledApp] {
        try readLibrary().filter { $0.deviceIdentifier.caseInsensitiveCompare(tv.deviceIdentifier) == .orderedSame }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func install(
        _ input: URL, bundleIdentifier: String, on tv: AppleTVConnection,
        at endpoint: AppleTVEndpoint, signing: SigningSession
    ) async throws -> AppleTVInstalledApp {
        let records = try readLibrary()
        let previous = records.first { isSameApp($0, on: tv, bundleIdentifier: bundleIdentifier) }
        try checkTeam(signing, replacing: previous)

        let source = UUID()
        let archive = try archiveURL(for: source)
        let didAccess = input.startAccessingSecurityScopedResource()
        defer { if didAccess { input.stopAccessingSecurityScopedResource() } }
        try FileManager.default.copyItem(at: input, to: archive)
        var installed = false
        defer { if !installed { try? FileManager.default.removeItem(at: archive) } }

        let app = try await signAndInstall(
            archive, source: source, bundleIdentifier: bundleIdentifier, on: tv, at: endpoint,
            signing: signing, previousExpiration: nil
        )
        installed = true
        try save(app, replacing: previous, in: records)
        return app
    }

    static func refresh(
        _ app: AppleTVInstalledApp, on tv: AppleTVConnection, at endpoint: AppleTVEndpoint, signing: SigningSession
    ) async throws -> AppleTVInstalledApp {
        guard isSameApp(app, on: tv, bundleIdentifier: app.bundleIdentifier) else { throw AppleTVConnectionError.wrongDevice }
        try checkTeam(signing, replacing: app)
        let records = try readLibrary()
        let refreshed = try await signAndInstall(
            archiveURL(for: app.source), source: app.source, bundleIdentifier: app.bundleIdentifier, on: tv, at: endpoint,
            signing: signing, previousExpiration: app.expiration
        )
        try save(refreshed, replacing: app, in: records)
        return refreshed
    }

    private static func signAndInstall(
        _ archive: URL, source: UUID, bundleIdentifier: String, on tv: AppleTVConnection,
        at endpoint: AppleTVEndpoint, signing: SigningSession, previousExpiration: Date?
    ) async throws -> AppleTVInstalledApp {
        guard IPAPackage.isBundleIdentifier(bundleIdentifier) else { throw CatalogInstallError.invalidBundleIdentifierMapping }
        let contents = try IPAPackage.inspect(at: archive)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundlePath = directory.appendingPathComponent(contents.appPath, isDirectory: true)
        try FileManager.default.unzipItem(at: archive, to: directory, skipCRC32: false, symlinksValidWithin: bundlePath)
        let values = try bundlePath.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else { throw CatalogInstallError.invalidIPA }

        if contents.bundleIdentifier != bundleIdentifier {
            try IPAPackage.remapBundleIdentifiers(at: bundlePath, from: contents.bundleIdentifier, to: bundleIdentifier)
        }
        guard let app = ALTApplication(fileURL: bundlePath), app.bundleIdentifier == bundleIdentifier else {
            throw CatalogInstallError.invalidIPA
        }
        let apps = [app] + Array(app.appExtensions)
        let identifiers = apps.map(\.bundleIdentifier)
        guard identifiers.allSatisfy(IPAPackage.isBundleIdentifier), Set(identifiers).count == apps.count,
              !apps.contains(where: \.hasPrivateEntitlements) else { throw AppleTVSigningError.unsupportedApp }
        if contents.bundleIdentifier != bundleIdentifier,
           apps.contains(where: { $0.entitlements[.keychainAccessGroups] != nil || $0.entitlements[.appGroups] != nil }) {
            throw AppleTVSigningError.unsupportedApp
        }

        try await signing.register(tv)
        let profiles = try await signing.profiles(for: apps, deviceIdentifier: tv.deviceIdentifier)
        guard let expiration = profiles.map(\.expirationDate).min() else {
            throw AppleTVSigningError.invalidProfile(bundleIdentifier)
        }
        if let previousExpiration, expiration <= previousExpiration { throw AppleTVSigningError.profileNotExtended }

        let signer = ALTSigner(team: signing.team, certificate: signing.certificate)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            _ = signer.signApp(at: bundlePath, provisioningProfiles: profiles) { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: AppleTVSigningError.signingFailed)
                }
            }
        }
        let signed = directory.appendingPathComponent("Signed.ipa")
        try FileManager.default.zipItem(at: directory.appendingPathComponent("Payload"), to: signed)
        try IPAPackage.verifySignedTVPackage(at: signed, bundleIdentifier: bundleIdentifier, sha256: nil)
        try Task.checkCancellation()
        try await tv.install(signed, at: endpoint)

        return AppleTVInstalledApp(source: source, deviceIdentifier: tv.deviceIdentifier, teamIdentifier: signing.team.identifier,
                                  bundleIdentifier: bundleIdentifier, name: contents.name, expiration: expiration)
    }

    private static func isSameApp(_ app: AppleTVInstalledApp, on tv: AppleTVConnection, bundleIdentifier: String) -> Bool {
        app.deviceIdentifier.caseInsensitiveCompare(tv.deviceIdentifier) == .orderedSame &&
            app.bundleIdentifier.caseInsensitiveCompare(bundleIdentifier) == .orderedSame
    }

    private static func checkTeam(_ signing: SigningSession, replacing app: AppleTVInstalledApp?) throws {
        if let app, app.teamIdentifier != signing.team.identifier { throw AppleTVSigningError.wrongTeam }
    }

    private static func save(_ app: AppleTVInstalledApp, replacing previous: AppleTVInstalledApp?, in records: [AppleTVInstalledApp]) throws {
        var updated = records.filter { $0.source != previous?.source }
        updated.append(app)
        try JSONEncoder().encode(updated).write(to: libraryURL(), options: [.atomic, .completeFileProtection])
        if let previous, previous.source != app.source {
            try? FileManager.default.removeItem(at: archiveURL(for: previous.source))
        }
    }

    private static func readLibrary() throws -> [AppleTVInstalledApp] {
        do {
            return try JSONDecoder().decode([AppleTVInstalledApp].self, from: Data(contentsOf: libraryURL()))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private static func libraryURL() throws -> URL {
        try directory().appendingPathComponent("InstalledApps.json")
    }

    private static func archiveURL(for source: UUID) throws -> URL {
        try directory().appendingPathComponent(source.uuidString).appendingPathExtension("ipa")
    }

    private static func directory() throws -> URL {
        let fileManager = FileManager.default
        let root = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let directory = root.appendingPathComponent("AppleTV", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

private enum AppleTVSigningError: LocalizedError {
    case invalidProfile(String)
    case wrongTeam
    case unsupportedApp
    case profileNotExtended
    case signingFailed

    var errorDescription: String? {
        switch self {
        case .invalidProfile(let identifier):
            String(localized: "Apple returned no valid Apple TV profile for \(identifier) and this development certificate.")
        case .wrongTeam:
            String(localized: "Sign in to the developer team that installed this app before refreshing it.")
        case .unsupportedApp:
            String(localized: "This app has unsupported identifiers or entitlements.")
        case .profileNotExtended:
            String(localized: "Apple returned a profile with the same or an earlier expiration date. Try again later.")
        case .signingFailed:
            String(localized: "AltStore could not sign the Apple TV app.")
        }
    }
}
