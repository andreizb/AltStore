import Combine
import Foundation

enum InstallationMethod: String, Codable {
    case signedIPA
    case sign
    case renew
}

struct InstalledApp: Codable, Identifiable {
    let bundleIdentifier: String
    let signedBundleIdentifier: String?
    let name: String
    let version: SourceCatalog.Version
    let method: InstallationMethod
    let expiration: Date?
    var sourceURL: URL? = nil

    var id: String { bundleIdentifier }
    var installedBundleIdentifier: String { signedBundleIdentifier ?? bundleIdentifier }
    var canRefresh: Bool { method == .renew }
}

@MainActor
final class AppLibrary: ObservableObject {
    enum CertificateAction: Equatable {
        case check, renew, recover
    }

    private static let storageKey = "installedApps"
    private static let automaticRefreshWindow: TimeInterval = 48 * 60 * 60

    @Published private(set) var apps: [InstalledApp]
    @Published private(set) var isBusy = false
    @Published private(set) var activeApp: String?

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey) {
            apps = (try? PropertyListDecoder().decode([InstalledApp].self, from: data)) ?? []
        } else {
            apps = []
        }
    }

    func install(
        _ version: SourceCatalog.Version, bundleIdentifier: String, name: String, method: InstallationMethod, sourceURL: URL? = nil
    ) async throws -> InstalledApp {
        guard !isBusy else { throw CatalogInstallError.busy }
        isBusy = true
        defer { isBusy = false }
        return try await installWhileBusy(version, bundleIdentifier: bundleIdentifier, name: name, method: method, sourceURL: sourceURL)
    }

    func sideload(from url: URL, method: InstallationMethod) async throws -> InstalledApp {
        guard !isBusy else { throw CatalogInstallError.busy }
        isBusy = true
        defer { isBusy = false }
        return try await CatalogInstaller.withDownload(from: url) { download in
            let app = try IPAPackage.inspect(at: download.archive, sha256: nil)
            guard IPAPackage.isBundleIdentifier(app.bundleIdentifier) else { throw CatalogInstallError.invalidIPA }
            let version = SourceCatalog.Version(version: app.version, downloadURL: url,
                                                sha256: try IPAPackage.checksum(of: download.archive), buildVersion: app.buildVersion)
            return try await installWhileBusy(version, bundleIdentifier: app.bundleIdentifier, name: app.name,
                                              method: method, sourceURL: nil, download: download)
        }
    }

    private func installWhileBusy(
        _ version: SourceCatalog.Version, bundleIdentifier: String, name: String, method: InstallationMethod,
        sourceURL: URL?, download: CatalogInstaller.Download? = nil
    ) async throws -> InstalledApp {
        guard let pairing = try PairingKeychain.load() else { throw CatalogInstallError.missingPairing }

        let signing: DeveloperSigning?
        if method == .signedIPA {
            signing = nil
        } else {
            guard let identity = try DeviceKeychain.load(DeveloperSigning.self, account: .signing) else {
                throw DeveloperSigningError.missingIdentity
            }
            signing = identity
        }
        let previous = apps.first { $0.id == bundleIdentifier }
        let automaticIdentifier = method == .renew ? signing?.automaticBundleIdentifier(for: bundleIdentifier) : nil
        let installedIdentifier = previous?.installedBundleIdentifier ?? signing?.bundleIdentifiers?[bundleIdentifier] ??
            automaticIdentifier ?? bundleIdentifier
        if signing == nil, installedIdentifier != bundleIdentifier {
            throw CatalogInstallError.remappingRequiresSigning
        }
        return try await installVersion(
            version, bundleIdentifier: bundleIdentifier, installedAs: installedIdentifier, name: name,
            method: method, pairing: pairing, signing: signing,
            sourceURL: download == nil ? sourceURL ?? previous?.sourceURL : nil, download: download
        )
    }

    func refresh(_ identifiers: [String]) async throws -> (total: Int, failures: [String: String]) {
        guard !isBusy else { throw CatalogInstallError.busy }
        let selection = Set(identifiers)
        let selected = apps.filter { $0.canRefresh && selection.contains($0.id) }
        guard !selected.isEmpty else { return (0, [:]) }

        isBusy = true
        defer { isBusy = false }
        guard let pairing = try PairingKeychain.load() else { throw CatalogInstallError.missingPairing }
        let signing = try renewalSigning()

        var failures: [String: String] = [:]
        for app in selected {
            try Task.checkCancellation()
            do {
                _ = try await installVersion(
                    app.version, bundleIdentifier: app.bundleIdentifier, installedAs: app.installedBundleIdentifier, name: app.name,
                    method: .renew, pairing: pairing, signing: signing, sourceURL: app.sourceURL
                )
            } catch {
                try Task.checkCancellation()
                failures[app.id] = error.localizedDescription
            }
        }
        return (selected.count, failures)
    }

    func remove(_ identifier: String) async throws {
        guard !isBusy else { throw CatalogInstallError.busy }
        guard let app = apps.first(where: { $0.id == identifier }) else { return }
        guard Bundle.main.bundleIdentifier?.caseInsensitiveCompare(app.installedBundleIdentifier) != .orderedSame else {
            throw CatalogInstallError.bundleIdentifierInUse(app.installedBundleIdentifier)
        }
        guard let pairing = try PairingKeychain.load() else { throw CatalogInstallError.missingPairing }
        isBusy = true
        activeApp = identifier
        defer {
            isBusy = false
            activeApp = nil
        }
        let remaining = apps.filter { $0.id != identifier }
        let data = try PropertyListEncoder().encode(remaining)
        try await DeviceInstaller(pairingRecord: pairing.record, pairingPort: pairing.port)
            .removeApp(bundleIdentifier: app.installedBundleIdentifier)
        defaults.set(data, forKey: Self.storageKey)
        apps = remaining
    }

    func refreshAltStore() async throws {
        guard !isBusy else { throw CatalogInstallError.busy }
        isBusy = true
        defer { isBusy = false }
        guard let pairing = try PairingKeychain.load() else { throw CatalogInstallError.missingPairing }
        try await renewalSigning().refreshAltStore(in: .main, pairing: pairing)
    }

    func needsAutomaticRefresh() -> Bool {
        !appsDueForRefresh().isEmpty || needsAltStoreRefresh()
    }

    func appsDueForRefresh(at date: Date = Date()) -> [String] {
        let deadline = date.addingTimeInterval(Self.automaticRefreshWindow)
        return apps.filter { $0.canRefresh && ($0.expiration ?? .distantPast) <= deadline }.map(\.id)
    }

    func needsAltStoreRefresh(at date: Date = Date()) -> Bool {
        guard let expiration = DeveloperSigning.altStoreExpiration else { return false }
        return expiration > date && expiration <= date.addingTimeInterval(Self.automaticRefreshWindow)
    }

    func developmentCertificateExpiration(_ action: CertificateAction) async throws -> Date {
        guard !isBusy else { throw CatalogInstallError.busy }
        isBusy = true
        defer { isBusy = false }
        let signing = try renewalSigning()
        switch action {
        case .check:
            return try await signing.certificateExpiration()
        case .renew:
            return try await signing.renewCertificate()
        case .recover:
            return try await signing.renewCertificate(recoverOnly: true)
        }
    }

    private func renewalSigning() throws -> DeveloperSigning {
        guard let signing = try DeviceKeychain.load(DeveloperSigning.self, account: .signing) else {
            throw DeveloperSigningError.missingIdentity
        }
        guard signing.provisioningKey != nil else { throw AppleProvisioningError.invalidKey }
        return signing
    }

    private func installVersion(
        _ version: SourceCatalog.Version, bundleIdentifier: String, installedAs installedIdentifier: String,
        name: String, method: InstallationMethod,
        pairing: PairingConfiguration, signing: DeveloperSigning?, sourceURL: URL?, download: CatalogInstaller.Download? = nil
    ) async throws -> InstalledApp {
        guard Bundle.main.bundleIdentifier?.caseInsensitiveCompare(installedIdentifier) != .orderedSame,
              !apps.contains(where: { $0.id != bundleIdentifier &&
                  $0.installedBundleIdentifier.caseInsensitiveCompare(installedIdentifier) == .orderedSame }) else {
            throw CatalogInstallError.bundleIdentifierInUse(installedIdentifier)
        }
        activeApp = bundleIdentifier
        defer { activeApp = nil }
        let expiration = try await CatalogInstaller.install(
            version, bundleIdentifier: bundleIdentifier, installedAs: installedIdentifier, pairing: pairing,
            signing: signing, renewProfiles: method == .renew, download: download
        )
        let installed = InstalledApp(
            bundleIdentifier: bundleIdentifier, signedBundleIdentifier: installedIdentifier == bundleIdentifier ? nil : installedIdentifier,
            name: name, version: version, method: method, expiration: expiration, sourceURL: sourceURL
        )
        var updated = apps
        if let index = updated.firstIndex(where: { $0.id == installed.id }) {
            updated[index] = installed
        } else {
            updated.append(installed)
        }
        defaults.set(try PropertyListEncoder().encode(updated), forKey: Self.storageKey)
        apps = updated
        return installed
    }
}
