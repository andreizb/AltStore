import Foundation
import SwiftUI

@main
struct AltStoreTVApp: App {
    @StateObject private var library = AppLibrary()

    var body: some Scene {
        WindowGroup {
            SourcesView()
                .environmentObject(library)
        }
    }
}

private struct SavedSource: Codable, Identifiable {
    let name: String
    let url: URL

    var id: URL { url }
}

private struct SourcesView: View {
    @AppStorage("savedSources") private var savedSources = Data()
    @State private var addingSource = false

    private var sources: [SavedSource] {
        (try? JSONDecoder().decode([SavedSource].self, from: savedSources)) ?? []
    }

    var body: some View {
        NavigationStack {
            List {
                NavigationLink("My Apps") {
                    MyAppsView()
                }
                Section("Sources") {
                    Button("Add Source") {
                        addingSource = true
                    }
                    if sources.isEmpty {
                        Text("Add an AltStore source that publishes apps for Apple TV.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(sources) { source in
                        NavigationLink {
                            CatalogView(source: source) {
                                try save(sources.filter { $0.id != source.id })
                            }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(source.name)
                                Text(source.url.host ?? source.url.absoluteString)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("Setup") {
                    NavigationLink("Apple TV Pairing") {
                        PairingSettingsView()
                    }
                    NavigationLink("Developer Signing") {
                        DeveloperSigningSettingsView()
                    }
                }
            }
            .navigationTitle("AltStore")
            .sheet(isPresented: $addingSource) {
                AddSourceView { source in
                    try save(sources.filter { $0.id != source.id } + [source])
                }
            }
        }
    }

    private func save(_ sources: [SavedSource]) throws {
        savedSources = try JSONEncoder().encode(sources)
    }
}

private struct PairingSettingsView: View {
    private struct Verification {
        let id = UUID()
        let configuration: PairingConfiguration
        let file: URL?
    }

    @State private var savedPairing: PairingConfiguration?
    @State private var pendingPairing: Verification?
    @State private var record = ""
    @State private var port = ""
    @State private var errorMessage: String?
    @State private var confirmRemoval = false
    @State private var detectingPort = false

    var body: some View {
        List {
            Section("Pairing Record") {
                if savedPairing != nil {
                    Text("Pairing saved. Leave the record field empty to keep it when updating the port.")
                } else {
                    Text("Connect LocalDevVPN, then import your setup file or enter the pairing record and port.")
                }
                Button("Import from App Data", action: importPairing)
                    .disabled(pendingPairing != nil || detectingPort)
                SecureField("Base64 pairing record", text: $record)
                    .disabled(pendingPairing != nil)
                TextField("Pairing port", text: $port)
                    .disabled(pendingPairing != nil || detectingPort)
                Button("Detect Pairing Port") { detectingPort = true }
                    .disabled(pendingPairing != nil || detectingPort)
                Button("Verify and Save", action: verifyAndSave)
                    .disabled(pendingPairing != nil || detectingPort || port.isEmpty || (record.isEmpty && savedPairing == nil))
                if pendingPairing != nil {
                    ProgressView("Verifying pairing")
                }
                if detectingPort {
                    ProgressView("Detecting pairing port")
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.secondary)
                }
                if savedPairing != nil {
                    Button("Forget Pairing", role: .destructive) { confirmRemoval = true }
                        .disabled(pendingPairing != nil || detectingPort)
                }
            }
        }
        .navigationTitle("Apple TV Pairing")
        .onAppear {
            do {
                savedPairing = try PairingKeychain.load()
                port = savedPairing.map { String($0.port) } ?? ""
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        .task(id: detectingPort) {
            guard detectingPort else { return }
            defer { detectingPort = false }
            errorMessage = nil
            let discovered = await PairingPortDiscovery.localPort()
            guard !Task.isCancelled else { return }
            if let discovered {
                port = String(discovered)
            } else {
                errorMessage = String(localized: "No pairing port found on this Apple TV. Enter the port from your setup computer.")
            }
        }
        .task(id: pendingPairing?.id) {
            guard let request = pendingPairing else { return }
            defer {
                if pendingPairing?.id == request.id { pendingPairing = nil }
            }
            let candidate = request.configuration
            do {
                let verifiedPort = try await DeviceInstaller(pairingRecord: candidate.record, pairingPort: candidate.port).verifyPairing()
                try Task.checkCancellation()
                guard pendingPairing?.id == request.id else { return }
                let verified = try PairingConfiguration(record: candidate.record, port: verifiedPort)
                try PairingKeychain.save(verified)
                savedPairing = verified
                port = String(verified.port)
                record = ""
                if let file = request.file, let data = try? Data(contentsOf: file),
                   (try? PropertyListDecoder().decode(PairingConfiguration.self, from: data)) == candidate {
                    try FileManager.default.removeItem(at: file)
                }
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
        .onDisappear {
            record = ""
            pendingPairing = nil
        }
        .alert("Forget Pairing?", isPresented: $confirmRemoval) {
            Button("Forget", role: .destructive, action: forgetPairing)
            Button("Cancel", role: .cancel) {}
        }
    }

    private func verifyAndSave() {
        do {
            guard let port = UInt16(port.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
                throw PairingConfigurationError.invalidPort
            }
            let candidate: PairingConfiguration
            if record.isEmpty, let savedPairing {
                candidate = try PairingConfiguration(record: savedPairing.record, port: port)
            } else {
                candidate = try PairingConfiguration(base64Record: record, port: port)
            }
            errorMessage = nil
            pendingPairing = Verification(configuration: candidate, file: nil)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func importPairing() {
        do {
            let file = try SetupAppData.file(named: "AltStorePairing.plist")
            let configuration = try PropertyListDecoder().decode(
                PairingConfiguration.self, from: Data(contentsOf: file)
            )
            errorMessage = nil
            pendingPairing = Verification(configuration: configuration, file: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            errorMessage = String(localized: "Prepare AltStorePairing.plist in the app container using the setup instructions.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func forgetPairing() {
        do {
            try PairingKeychain.delete()
            savedPairing = nil
            record = ""
            port = ""
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct AddSourceView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var requestedURL: URL?
    @State private var errorMessage: String?
    let save: (SavedSource) throws -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            Text("Add Source").font(.title)
            TextField("Source URL", text: $address)
                .disabled(requestedURL != nil)
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.secondary)
            }
            HStack {
                Button("Cancel") { dismiss() }
                Button("Add Source", action: addSource)
                    .disabled(requestedURL != nil || address.isEmpty)
                if requestedURL != nil {
                    ProgressView()
                }
            }
        }
        .frame(maxWidth: 1000)
        .padding(60)
        .task(id: requestedURL) {
            guard let url = requestedURL else { return }
            do {
                let catalog = try await SourceCatalog.fetch(from: url)
                try Task.checkCancellation()
                try save(SavedSource(name: catalog.name, url: url))
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error is DecodingError
                    ? String(localized: "This URL did not return a valid AltStore source.")
                    : error.localizedDescription
                requestedURL = nil
            }
        }
    }

    private func addSource() {
        guard let url = SourceCatalog.url(from: address) else {
            errorMessage = SourceError.invalidURL.localizedDescription
            return
        }
        errorMessage = nil
        requestedURL = url
    }
}

private struct CatalogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var catalog: SourceCatalog?
    @State private var errorMessage: String?
    @State private var loadID = UUID()
    @State private var loading = true
    @State private var confirmingRemoval = false
    let source: SavedSource
    let remove: () throws -> Void

    var body: some View {
        List {
            Section("Apps") {
                if loading {
                    ProgressView("Loading source")
                }
                if let catalog {
                    if catalog.apps.isEmpty {
                        Text("This source has no apps.")
                    }
                    ForEach(catalog.apps.indices, id: \.self) { index in
                        let app = catalog.apps[index]
                        NavigationLink {
                            AppDetailsView(app: app)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(app.name)
                                if let developer = app.developerName {
                                    Text(developer).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.secondary)
                }
            }
            Section("Source") {
                Button("Reload Source") {
                    loading = true
                    loadID = UUID()
                }
                .disabled(loading)
                Button("Remove Source", role: .destructive) { confirmingRemoval = true }
            }
        }
        .navigationTitle(catalog?.name ?? source.name)
        .task(id: loadID) {
            loading = true
            errorMessage = nil
            do {
                let updated = try await SourceCatalog.fetch(from: source.url)
                try Task.checkCancellation()
                catalog = updated
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error is DecodingError
                    ? String(localized: "This URL did not return a valid AltStore source.")
                    : error.localizedDescription
            }
            loading = false
        }
        .alert("Remove Source?", isPresented: $confirmingRemoval) {
            Button("Remove", role: .destructive) {
                do {
                    try remove()
                    dismiss()
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

private struct DeveloperSigningSettingsView: View {
    @EnvironmentObject private var library: AppLibrary
    @State private var signingConfigured = false
    @State private var hasTeamKey = false
    @State private var hasPendingCertificate = false
    @State private var checkingCertificate = false
    @State private var message: String?
    @State private var confirmRemoval = false
    @State private var confirmRenewal = false
    @State private var confirmDiscard = false

    var body: some View {
        List {
            Section("Signing Identity") {
                if signingConfigured {
                    Text("A development certificate is saved in the Keychain.")
                } else {
                    Text("Use a development certificate and provisioning profiles for your Apple TV.")
                }
                Button("Import from App Data", action: importIdentity)
                    .disabled(library.isBusy)
                if signingConfigured {
                    Button("Remove Signing Identity", role: .destructive) { confirmRemoval = true }
                        .disabled(library.isBusy)
                }
                if hasTeamKey {
                    Button("Check Certificate Expiration") { checkCertificate(.check) }
                        .disabled(library.isBusy || checkingCertificate)
                    if hasPendingCertificate {
                        Button("Check Pending Request") { checkCertificate(.recover) }
                            .disabled(library.isBusy || checkingCertificate)
                        Button("Discard Pending Request", role: .destructive) { confirmDiscard = true }
                            .disabled(library.isBusy)
                    } else {
                        Button("Renew Signing Certificate") { confirmRenewal = true }
                            .disabled(library.isBusy || checkingCertificate)
                    }
                }
                if checkingCertificate {
                    ProgressView("Contacting Apple")
                }
                if let message {
                    Text(message).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Developer Signing")
        .onAppear(perform: loadStatus)
        .onChange(of: library.isBusy) { _, busy in
            if !busy { loadStatus() }
        }
        .alert("Remove Signing Identity?", isPresented: $confirmRemoval) {
            Button("Remove", role: .destructive, action: removeIdentity)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Renew Signing Certificate?", isPresented: $confirmRenewal) {
            Button("Request Certificate") { checkCertificate(.renew) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Apple will issue a new development certificate if your team has an available slot. Refresh AltStore and your apps afterward to sign them with it.")
        }
        .alert("Discard Pending Request?", isPresented: $confirmDiscard) {
            Button("Discard", role: .destructive, action: discardPendingRequest)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the private key for the pending certificate request from this Apple TV.")
        }
    }

    private func loadStatus() {
        do {
            let signing = try DeviceKeychain.load(DeveloperSigning.self, account: .signing)
            signingConfigured = signing != nil
            hasTeamKey = signing?.provisioningKey != nil
            hasPendingCertificate = try DeveloperSigning.hasPendingCertificateRequest()
        } catch {
            message = error.localizedDescription
        }
    }

    private func checkCertificate(_ action: AppLibrary.CertificateAction) {
        guard !library.isBusy, !checkingCertificate else { return }
        checkingCertificate = true
        message = nil
        Task {
            defer {
                checkingCertificate = false
                loadStatus()
            }
            do {
                let date = try await library.developmentCertificateExpiration(action)
                let expiration = date.formatted(date: .abbreviated, time: .omitted)
                message = action == .check ? String(localized: "Signing certificate expires \(expiration).") :
                    String(localized: "New certificate expires \(expiration). Refresh AltStore and your apps.")
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func discardPendingRequest() {
        do {
            try DeviceKeychain.delete(.certificateRequest)
            message = nil
        } catch {
            message = error.localizedDescription
        }
        loadStatus()
    }

    private func importIdentity() {
        do {
            try DeveloperSigning.importFromAppData()
            message = nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            message = String(localized: "Prepare AltStoreSigning.plist in the app container using the setup instructions.")
        } catch {
            message = error.localizedDescription
        }
        loadStatus()
    }

    private func removeIdentity() {
        do {
            try DeviceKeychain.delete(.certificateRequest)
            try DeviceKeychain.delete(.signing)
            message = nil
        } catch {
            message = error.localizedDescription
        }
        loadStatus()
    }
}

private struct AppDetailsView: View {
    private struct Installation: Equatable {
        let index: Int
        let method: InstallationMethod
    }

    let app: SourceCatalog.App
    @EnvironmentObject private var library: AppLibrary
    @State private var selectedVersion: Int?
    @State private var installation: Installation?
    @State private var confirmInstall = false
    @State private var installStatus: String?

    var body: some View {
        List {
            Section {
                if let url = app.iconURL, url.scheme?.lowercased() == "https" {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFit()
                    } placeholder: {
                        Image(systemName: "app")
                    }
                    .frame(width: 96, height: 96)
                }
                if let developer = app.developerName {
                    Text(developer)
                }
                if let description = app.localizedDescription {
                    Text(description)
                }
            }
            if !app.versions.isEmpty {
                Section("Versions") {
                    ForEach(app.versions.indices, id: \.self) { index in
                        let version = app.versions[index]
                        if version.downloadURL != nil {
                            Button {
                                selectedVersion = index
                                confirmInstall = true
                            } label: {
                                HStack {
                                    Text(version.version)
                                    Spacer()
                                    Text("Install")
                                }
                            }
                            .disabled(installation != nil || library.isBusy)
                        } else {
                            Text(version.version)
                        }
                    }
                }
            }
            if installation != nil {
                ProgressView("Installing")
            }
            if let installStatus {
                Text(installStatus).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(app.name)
        .alert("Install App?", isPresented: $confirmInstall) {
            Button("Sign and Install") { startInstallation(method: .sign) }
            Button("Renew Profile and Install") { startInstallation(method: .renew) }
            Button("Install Signed IPA") { startInstallation(method: .signedIPA) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Renewal uses the App Store Connect key from Setup.")
        }
        .task(id: installation) {
            guard let request = installation else { return }
            defer { installation = nil }
            do {
                let installed = try await library.install(
                    app.versions[request.index], bundleIdentifier: app.bundleIdentifier, name: app.name,
                    method: request.method
                )
                try Task.checkCancellation()
                if let expiration = installed.expiration {
                    let expires = expiration.formatted(date: .abbreviated, time: .omitted)
                    installStatus = String(localized: "App installed. Provisioning expires \(expires).")
                } else {
                    installStatus = String(localized: "App installed.")
                }
            } catch {
                guard !Task.isCancelled else { return }
                installStatus = error.localizedDescription
            }
        }
    }

    private func startInstallation(method: InstallationMethod) {
        guard let index = selectedVersion else { return }
        installStatus = nil
        installation = Installation(index: index, method: method)
    }
}
