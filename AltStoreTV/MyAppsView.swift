import SwiftUI

struct AppIdentifiersView: View {
    @State private var identifiers: [AppleProvisioning.RegisteredAppIdentifier]?
    @State private var errorMessage: String?
    @State private var request = UUID()
    @State private var loading = true

    var body: some View {
        List {
            Button("Reload App IDs", systemImage: "arrow.clockwise") { request = UUID() }
                .disabled(loading)
            if loading { ProgressView("Contacting Apple") }
            if let errorMessage { Text(errorMessage).foregroundStyle(.secondary) }
            if let identifiers {
                if identifiers.isEmpty {
                    Text("This developer team has no registered App IDs.").foregroundStyle(.secondary)
                } else {
                    Section("\(identifiers.count) App IDs") {
                        ForEach(identifiers) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                if let name = item.name, !name.isEmpty {
                                    Text(name).font(.headline)
                                    Text(item.identifier).font(.callout).foregroundStyle(.secondary)
                                } else {
                                    Text(item.identifier).font(.headline)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("App IDs")
        .task(id: request) {
            loading = true
            errorMessage = nil
            defer { loading = false }
            do {
                guard let key = try DeviceKeychain.load(DeveloperSigning.self, account: .signing)?.provisioningKey else {
                    throw AppleProvisioningError.invalidKey
                }
                let current = try await AppleProvisioning(key: key).appIdentifiers()
                try Task.checkCancellation()
                identifiers = current
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }
}

struct MyAppsView: View {
    private enum RefreshRequest: Equatable {
        case apps([String])
        case altStore
        case checkInstalled
    }

    @EnvironmentObject private var library: AppLibrary
    @EnvironmentObject private var catalogs: CatalogLibrary
    @State private var refreshRequest: RefreshRequest?
    @State private var refreshErrors: [String: String] = [:]
    @State private var status: String?
    @State private var altStoreExpiration: Date?
    let showImport: () -> Void

    private var refreshable: [String] {
        library.apps.filter(\.canRefresh).map(\.id)
    }

    var body: some View {
        List {
            Button("Install IPA from URL", systemImage: "arrow.down.app", action: showImport)
                .disabled(library.isBusy)
            if let altStoreExpiration {
                Button {
                    refreshRequest = .altStore
                } label: {
                    HStack {
                        Image(systemName: "square.stack.3d.up.fill")
                            .frame(width: 68)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading) {
                            Text("AltStore").font(.headline)
                            expirationLabel(altStoreExpiration)
                        }
                        Spacer()
                        if refreshRequest == .altStore {
                            ProgressView()
                        } else {
                            Text("Refresh")
                        }
                    }
                }
                .disabled(library.isBusy || refreshRequest != nil)
            }
            if !refreshable.isEmpty {
                Button("Refresh All Apps", systemImage: "arrow.clockwise") { refreshRequest = .apps(refreshable) }
                    .disabled(library.isBusy || refreshRequest != nil)
            }
            if !library.apps.isEmpty {
                Button("Check Installed Apps", systemImage: "checkmark.circle") { refreshRequest = .checkInstalled }
                    .disabled(library.isBusy || refreshRequest != nil)
            }
            if refreshRequest == .checkInstalled {
                ProgressView("Checking Apple TV")
            }
            if let status {
                Text(status).foregroundStyle(.secondary)
            }
            if library.apps.isEmpty {
                Text("Apps you install from AltStore appear here.")
                    .foregroundStyle(.secondary)
            }
            ForEach(library.apps) { app in
                NavigationLink {
                    InstalledAppView(identifier: app.id)
                } label: {
                    HStack {
                        CatalogIcon(url: iconURL(for: app))
                        appDetails(app)
                        Spacer()
                        if library.activeApp == app.id {
                            ProgressView()
                        } else if library.isInstalledOnDevice(app) == false {
                            Text("Missing from Apple TV")
                        } else if catalogs.update(for: app) != nil {
                            Text("Update Available")
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .navigationTitle("My Apps")
        .onAppear { altStoreExpiration = DeveloperSigning.altStoreExpiration }
        .task(id: refreshRequest) {
            guard let request = refreshRequest else { return }
            defer { refreshRequest = nil }
            status = nil
            do {
                switch request {
                case .apps(let selection):
                    refreshErrors = refreshErrors.filter { !selection.contains($0.key) }
                    let result = try await library.refresh(selection)
                    try Task.checkCancellation()
                    refreshErrors.merge(result.failures) { _, new in new }
                    let refreshed = result.total - result.failures.count
                    status = String(localized: "Refreshed \(refreshed) of \(result.total) apps.")
                case .altStore:
                    try await library.refreshAltStore()
                    try Task.checkCancellation()
                    status = String(localized: "Reopen AltStore to check the new expiration date.")
                case .checkInstalled:
                    let count = try await library.checkInstalledApps()
                    try Task.checkCancellation()
                    status = String(localized: "Found \(count) of \(library.apps.count) apps on this Apple TV.")
                }
            } catch {
                guard !Task.isCancelled else { return }
                status = error.localizedDescription
            }
        }
    }

    private func appDetails(_ app: InstalledApp) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(app.name).font(.headline)
            Text(app.version.version).font(.caption)
                .foregroundStyle(.secondary)
            if let date = app.expiration {
                expirationLabel(date)
            }
            if let problem = refreshErrors[app.id] {
                Text(problem).font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func iconURL(for app: InstalledApp) -> URL? {
        guard let source = app.sourceURL else { return nil }
        return catalogs.loaded[source]?.apps.first { $0.bundleIdentifier == app.bundleIdentifier }?.iconURL
    }

    private func expirationLabel(_ date: Date) -> some View {
        Text("Provisioning expires \(date.formatted(date: .abbreviated, time: .omitted)).")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

private struct InstalledAppView: View {
    private enum Action: Equatable {
        case refresh, reinstall, remove
        case update(SourceCatalog.Version, URL)
    }

    @EnvironmentObject private var library: AppLibrary
    @EnvironmentObject private var catalogs: CatalogLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var action: Action?
    @State private var message: String?
    @State private var confirmRemoval = false
    let identifier: String

    private var app: InstalledApp? { library.apps.first { $0.id == identifier } }
    private var needsReinstall: Bool { app.map { library.isInstalledOnDevice($0) == false } ?? false }

    var body: some View {
        List {
            if let app {
                Section(needsReinstall ? "Last Installed Version" : "Installed Version") {
                    Text(app.version.version)
                    if let expiration = app.expiration {
                        Text("Provisioning expires \(expiration.formatted(date: .abbreviated, time: .omitted)).")
                    }
                }
                Section {
                    if needsReinstall {
                        Button("Reinstall") { action = .reinstall }
                            .disabled(library.isBusy || action != nil)
                    }
                    if let update = catalogs.update(for: app) {
                        Button("Update to \(update.version.version)") { action = .update(update.version, update.sourceURL) }
                            .disabled(library.isBusy || action != nil)
                    }
                    if app.canRefresh && !needsReinstall {
                        Button("Refresh") { action = .refresh }.disabled(library.isBusy || action != nil)
                    }
                    Button("Remove App", role: .destructive) { confirmRemoval = true }
                        .disabled(library.isBusy || action != nil)
                }
            }
            if action != nil { ProgressView() }
            if let message { Text(message).foregroundStyle(.secondary) }
        }
        .navigationTitle(app?.name ?? "Installed App")
        .alert("Remove App?", isPresented: $confirmRemoval) {
            Button("Remove", role: .destructive) { action = .remove }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removing this app also removes its local data from Apple TV.")
        }
        .task(id: action) {
            guard let action, let app else { return }
            defer { self.action = nil }
            message = nil
            do {
                switch action {
                case .refresh:
                    let result = try await library.refresh([identifier])
                    message = result.failures[identifier] ?? String(localized: "App refreshed.")
                case .update(let version, let sourceURL):
                    _ = try await library.install(version, bundleIdentifier: app.bundleIdentifier, name: app.name,
                                                  method: app.method, sourceURL: sourceURL)
                    message = String(localized: "App updated.")
                case .reinstall:
                    _ = try await library.install(app.version, bundleIdentifier: app.bundleIdentifier, name: app.name,
                                                  method: app.method, sourceURL: app.sourceURL, releaseChecksum: app.releaseChecksum)
                    message = String(localized: "App reinstalled.")
                case .remove:
                    try await library.remove(identifier)
                    dismiss()
                }
            } catch {
                guard !Task.isCancelled else { return }
                message = error.localizedDescription
            }
        }
    }
}

struct InstallIPAView: View {
    @EnvironmentObject private var library: AppLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var address: String
    @State private var request: InstallationMethod?
    @State private var errorMessage: String?

    init(address: String) {
        _address = State(initialValue: address)
    }

    var body: some View {
        List {
            Section("Install IPA from URL") {
                TextField("HTTPS URL to a tvOS IPA", text: $address).disabled(request != nil)
                Button("Renew Profile and Install") { request = .renew }.disabled(disabled)
                Button("Sign and Install") { request = .sign }.disabled(disabled)
                Button("Install Signed IPA") { request = .signedIPA }.disabled(disabled)
            }
            if request != nil { ProgressView("Downloading and installing") }
            if let errorMessage { Text(errorMessage).foregroundStyle(.secondary) }
            Button("Cancel") { dismiss() }.disabled(request != nil)
        }
        .task(id: request) {
            guard let request else { return }
            defer { self.request = nil }
            errorMessage = nil
            guard let url = SourceCatalog.url(from: address) else {
                errorMessage = CatalogInstallError.invalidDownloadURL.localizedDescription
                return
            }
            do {
                _ = try await library.sideload(from: url, method: request)
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private var disabled: Bool {
        address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || request != nil || library.isBusy
    }
}
