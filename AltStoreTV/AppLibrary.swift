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
    var releaseChecksum: String? = nil

    var id: String { bundleIdentifier }
    var installedBundleIdentifier: String { signedBundleIdentifier ?? bundleIdentifier }
    var canRefresh: Bool { method == .renew }
}

struct StoreActivity: Codable, Identifiable {
    enum Operation: String, Codable {
        case install, sideload, refresh, refreshAltStore, remove, certificate, checkApps, pairing

        var isRefresh: Bool { self == .refresh || self == .refreshAltStore }
    }

    enum Outcome: String, Codable {
        case running, succeeded, failed, cancelled, interrupted

        var isError: Bool { self == .failed || self == .interrupted }
    }

    let id: UUID
    let date: Date
    let operation: Operation
    let subject: String?
    let automatic: Bool
    let previousExpiration: Date?
    var outcome: Outcome
    var error: Diagnostic?

    struct Diagnostic: Codable {
        let domain: String
        let code: Int
        let detail: String?

        init(error: Error) {
            let native = error as NSError
            domain = String(native.domain.prefix(120))
            code = native.code
            // Only show diagnostics with messages owned by this app. Network and POSIX errors can include URLs and paths.
            switch error {
            case CatalogInstallError.invalidDownloadURL, CatalogInstallError.downloadFailed,
                 CatalogInstallError.invalidChecksum, CatalogInstallError.wrongPlatform, CatalogInstallError.unsupportedTVOS,
                 CatalogInstallError.missingPairing,
                 CatalogInstallError.invalidIPA, CatalogInstallError.missingSignature,
                 DeveloperSigningError.missingIdentity, DeveloperSigningError.invalidProfile,
                 DeveloperSigningError.signingFailed, DeveloperSigningError.altStoreTeamMismatch,
                 DeveloperSigningError.altStoreProfileNotExtended, DeveloperSigningError.certificateRequestPending,
                 AppleProvisioningError.invalidKey, AppleProvisioningError.deviceUnavailable,
                 AppleProvisioningError.certificateUnavailable, AppleProvisioningError.httpStatus,
                 DeviceInstallError.connectionFailed, DeviceInstallError.serviceFailed, DeviceInstallError.missingService,
                 DeviceInstallError.invalidAppList:
                detail = native.localizedDescription
            default:
                detail = nil
            }
        }
    }
}

@MainActor
final class AppLibrary: ObservableObject {
    enum CertificateAction: Equatable {
        case check, renew, recover
    }

    private static let storageKey = "installedApps"
    private static let activityKey = "storeActivity"
    private static let activityLimit = 50
    private static let automaticRefreshWindow: TimeInterval = 48 * 60 * 60

    @Published private(set) var apps: [InstalledApp]
    @Published private(set) var isBusy = false
    @Published private(set) var activeApp: String?
    @Published private(set) var activity: [StoreActivity]
    @Published private var deviceApps: Set<String>?

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey) {
            apps = (try? PropertyListDecoder().decode([InstalledApp].self, from: data)) ?? []
        } else {
            apps = []
        }
        if let data = defaults.data(forKey: Self.activityKey) {
            let history = (try? PropertyListDecoder().decode([StoreActivity].self, from: data)) ?? []
            activity = Array(history.prefix(Self.activityLimit))
        } else {
            activity = []
        }
        resolveInterruptedActivities()
    }

    func install(
        _ version: SourceCatalog.Version, bundleIdentifier: String, name: String, method: InstallationMethod,
        sourceURL: URL? = nil, releaseChecksum: String? = nil
    ) async throws -> InstalledApp {
        guard !isBusy else { throw CatalogInstallError.busy }
        isBusy = true
        defer { isBusy = false }
        return try await track(.install, subject: name) {
            try await installWhileBusy(version, bundleIdentifier: bundleIdentifier, name: name, method: method,
                                      sourceURL: sourceURL, releaseChecksum: releaseChecksum)
        }
    }

    func sideload(from url: URL, method: InstallationMethod) async throws -> InstalledApp {
        guard !isBusy else { throw CatalogInstallError.busy }
        isBusy = true
        defer { isBusy = false }
        return try await track(.sideload) {
            try await CatalogInstaller.withDownload(from: url) { download in
                let app = try IPAPackage.inspect(at: download.archive, sha256: nil)
                guard IPAPackage.isBundleIdentifier(app.bundleIdentifier) else { throw CatalogInstallError.invalidIPA }
                let version = SourceCatalog.Version(version: app.version, downloadURL: url,
                                                    sha256: try IPAPackage.checksum(of: download.archive), buildVersion: app.buildVersion)
                return try await installWhileBusy(version, bundleIdentifier: app.bundleIdentifier, name: app.name,
                                                  method: method, sourceURL: nil, download: download)
            }
        }
    }

    private func installWhileBusy(
        _ version: SourceCatalog.Version, bundleIdentifier: String, name: String, method: InstallationMethod,
        sourceURL: URL?, download: CatalogInstaller.Download? = nil, releaseChecksum: String? = nil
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
            sourceURL: download == nil ? sourceURL ?? previous?.sourceURL : nil, download: download,
            releaseChecksum: releaseChecksum
        )
    }

    func refresh(_ identifiers: [String], automatic: Bool = false) async throws -> (total: Int, failures: [String: String]) {
        guard !isBusy else { throw CatalogInstallError.busy }
        let selection = Set(identifiers)
        let selected = apps.filter { $0.canRefresh && selection.contains($0.id) }
        guard !selected.isEmpty else { return (0, [:]) }

        isBusy = true
        defer { isBusy = false }
        let pairing: PairingConfiguration
        let signing: DeveloperSigning
        do {
            guard let configured = try PairingKeychain.load() else { throw CatalogInstallError.missingPairing }
            pairing = configured
            signing = try renewalSigning()
        } catch {
            recordFailure(.refresh, automatic: automatic, error: error)
            throw error
        }

        var failures: [String: String] = [:]
        for app in selected {
            try Task.checkCancellation()
            do {
                _ = try await track(.refresh, subject: app.name, automatic: automatic) {
                    try await installVersion(
                        app.version, bundleIdentifier: app.bundleIdentifier, installedAs: app.installedBundleIdentifier, name: app.name,
                        method: .renew, pairing: pairing, signing: signing, sourceURL: app.sourceURL,
                        releaseChecksum: app.releaseChecksum
                    )
                }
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
        isBusy = true
        activeApp = identifier
        defer {
            isBusy = false
            activeApp = nil
        }
        try await track(.remove, subject: app.name) {
            guard let pairing = try PairingKeychain.load() else { throw CatalogInstallError.missingPairing }
            let remaining = apps.filter { $0.id != identifier }
            let data = try PropertyListEncoder().encode(remaining)
            try await DeviceInstaller(pairingRecord: pairing.record, pairingPort: pairing.port)
                .removeApp(bundleIdentifier: app.installedBundleIdentifier)
            defaults.set(data, forKey: Self.storageKey)
            apps = remaining
            deviceApps?.remove(app.installedBundleIdentifier.lowercased())
            CatalogInstaller.discardCachedReleases(for: identifier)
        }
    }

    func checkInstalledApps() async throws -> Int {
        guard !isBusy else { throw CatalogInstallError.busy }
        guard !apps.isEmpty else { return 0 }
        isBusy = true
        defer { isBusy = false }
        deviceApps = nil
        return try await track(.checkApps) {
            guard let pairing = try PairingKeychain.load() else { throw CatalogInstallError.missingPairing }
            let identifiers = Set(apps.map { $0.installedBundleIdentifier.lowercased() })
            let found = try await DeviceInstaller(pairingRecord: pairing.record, pairingPort: pairing.port)
                .installedApps(matching: identifiers)
            try Task.checkCancellation()
            deviceApps = found
            return found.count
        }
    }

    func isInstalledOnDevice(_ app: InstalledApp) -> Bool? {
        deviceApps?.contains(app.installedBundleIdentifier.lowercased())
    }

    func refreshAltStore(automatic: Bool = false) async throws {
        guard !isBusy else { throw CatalogInstallError.busy }
        isBusy = true
        defer { isBusy = false }
        try await track(.refreshAltStore, automatic: automatic, previousExpiration: DeveloperSigning.altStoreExpiration) {
            guard let pairing = try PairingKeychain.load() else { throw CatalogInstallError.missingPairing }
            try await renewalSigning().refreshAltStore(in: .main, pairing: pairing)
        }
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
        return try await track(.certificate) {
            let signing = try renewalSigning()
            switch action {
            case .check: return try await signing.certificateExpiration()
            case .renew: return try await signing.renewCertificate()
            case .recover: return try await signing.renewCertificate(recoverOnly: true)
            }
        }
    }

    func recordFailure(_ operation: StoreActivity.Operation, automatic: Bool = false, error: Error) {
        guard !(error is CancellationError), !Task.isCancelled else { return }
        let entry = StoreActivity(id: UUID(), date: Date(), operation: operation, subject: nil, automatic: automatic,
                                  previousExpiration: nil, outcome: .failed, error: .init(error: error))
        appendActivity(entry)
    }

    func clearActivity(_ isIncluded: (StoreActivity) -> Bool) {
        activity.removeAll { $0.outcome != .running && isIncluded($0) }
        saveActivity()
    }

    private func track<Value>(
        _ operation: StoreActivity.Operation, subject: String? = nil, automatic: Bool = false, previousExpiration: Date? = nil,
        _ action: () async throws -> Value
    ) async throws -> Value {
        let id = UUID()
        appendActivity(StoreActivity(id: id, date: Date(), operation: operation, subject: subject.map { String($0.prefix(120)) },
                                     automatic: automatic, previousExpiration: previousExpiration, outcome: .running, error: nil))
        do {
            let result = try await action()
            completeActivity(id, outcome: .succeeded)
            return result
        } catch {
            if error is CancellationError || Task.isCancelled {
                completeActivity(id, outcome: .cancelled)
            } else {
                completeActivity(id, outcome: .failed, error: .init(error: error))
            }
            throw error
        }
    }

    private func appendActivity(_ entry: StoreActivity) {
        activity.insert(entry, at: 0)
        if activity.count > Self.activityLimit { activity.removeLast(activity.count - Self.activityLimit) }
        saveActivity()
    }

    private func completeActivity(_ id: UUID, outcome: StoreActivity.Outcome, error: StoreActivity.Diagnostic? = nil) {
        guard let index = activity.firstIndex(where: { $0.id == id }) else { return }
        activity[index].outcome = outcome
        activity[index].error = error
        saveActivity()
    }

    private func resolveInterruptedActivities() {
        guard activity.contains(where: { $0.outcome == .running }) else { return }
        let expiration = DeveloperSigning.altStoreExpiration
        for index in activity.indices where activity[index].outcome == .running {
            let entry = activity[index]
            if entry.operation == .refreshAltStore, let previous = entry.previousExpiration, let expiration, expiration > previous {
                activity[index].outcome = .succeeded
            } else {
                activity[index].outcome = .interrupted
            }
        }
        saveActivity()
    }

    private func saveActivity() {
        if let data = try? PropertyListEncoder().encode(activity) { defaults.set(data, forKey: Self.activityKey) }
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
        pairing: PairingConfiguration, signing: DeveloperSigning?, sourceURL: URL?,
        download: CatalogInstaller.Download? = nil, releaseChecksum: String? = nil
    ) async throws -> InstalledApp {
        guard Bundle.main.bundleIdentifier?.caseInsensitiveCompare(installedIdentifier) != .orderedSame,
              !apps.contains(where: { $0.id != bundleIdentifier &&
                  $0.installedBundleIdentifier.caseInsensitiveCompare(installedIdentifier) == .orderedSame }) else {
            throw CatalogInstallError.bundleIdentifierInUse(installedIdentifier)
        }
        activeApp = bundleIdentifier
        defer { activeApp = nil }
        let result = try await CatalogInstaller.install(
            version, bundleIdentifier: bundleIdentifier, installedAs: installedIdentifier, pairing: pairing,
            signing: signing, renewProfiles: method == .renew, download: download, releaseChecksum: releaseChecksum
        )
        let installed = InstalledApp(
            bundleIdentifier: bundleIdentifier, signedBundleIdentifier: installedIdentifier == bundleIdentifier ? nil : installedIdentifier,
            name: name, version: version, method: method, expiration: result.expiration, sourceURL: sourceURL,
            releaseChecksum: result.releaseChecksum
        )
        var updated = apps
        if let index = updated.firstIndex(where: { $0.id == installed.id }) {
            updated[index] = installed
        } else {
            updated.append(installed)
        }
        defaults.set(try PropertyListEncoder().encode(updated), forKey: Self.storageKey)
        apps = updated
        deviceApps?.insert(installedIdentifier.lowercased())
        CatalogInstaller.discardCachedReleases(for: bundleIdentifier, preserving: result.releaseChecksum)
        return installed
    }
}
