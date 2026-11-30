import BackgroundTasks
import Foundation
import SwiftUI
import UIKit

@main
struct AltStoreTVApp: App {
    private static let refreshTask = "io.altstore.tvos.refresh"
    private static let refreshRetryInterval: TimeInterval = 15 * 60

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("backgroundRefresh") private var backgroundRefresh = false
    @AppStorage("backgroundRefreshStatus") private var backgroundRefreshStatus = ""
    @StateObject private var library = AppLibrary()

    private var monitorVPN: Bool { backgroundRefresh && scenePhase == .active }

    var body: some Scene {
        WindowGroup {
            StoreView()
                .environmentObject(library)
                .task(id: monitorVPN) {
                    if monitorVPN { await refreshWhenConnected() }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background && backgroundRefresh { scheduleRefresh() }
        }
        .onChange(of: backgroundRefresh) { _, enabled in
            if enabled {
                scheduleRefresh()
            } else {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTask)
                backgroundRefreshStatus = ""
            }
        }
        .backgroundTask(.appRefresh(Self.refreshTask)) {
            await runScheduledRefresh()
        }
    }

    private func scheduleRefresh() {
        do {
            let request = BGAppRefreshTaskRequest(identifier: Self.refreshTask)
            request.earliestBeginDate = Date().addingTimeInterval(Self.refreshRetryInterval)
            try BGTaskScheduler.shared.submit(request)
        } catch {
            backgroundRefreshStatus = error.localizedDescription
        }
    }

    @MainActor
    private func runScheduledRefresh() async {
        guard backgroundRefresh else { return }
        scheduleRefresh()
        guard PairingPortDiscovery.hasLocalDevVPNInterface else { return }
        await refreshAutomatically()
    }

    @MainActor
    private func refreshWhenConnected() async {
        let clock = ContinuousClock()
        var retryAt = clock.now
        while !Task.isCancelled {
            if !PairingPortDiscovery.hasLocalDevVPNInterface {
                retryAt = clock.now
            } else if !library.isBusy && clock.now >= retryAt && library.needsAutomaticRefresh() {
                await refreshAutomatically()
                retryAt = clock.now.advanced(by: .seconds(Self.refreshRetryInterval))
            }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    @MainActor
    private func refreshAutomatically() async {
        guard !library.isBusy, !Task.isCancelled else { return }
        var messages: [String] = []
        let due = library.appsDueForRefresh()
        if !due.isEmpty {
            do {
                let result = try await library.refresh(due, automatic: true)
                let count = result.total - result.failures.count
                messages.append(String(localized: "Refreshed \(count) of \(result.total) apps."))
                if !result.failures.isEmpty {
                    messages.append(String(localized: "See Refresh Attempts for details."))
                }
            } catch {
                messages.append(String(localized: "Automatic app refresh failed. See Refresh Attempts for details."))
            }
        }

        guard !Task.isCancelled else { return }
        if !messages.isEmpty { backgroundRefreshStatus = messages.joined(separator: " ") }
        // Replacing AltStore can terminate this process, so finish refreshing other apps first.
        if library.needsAltStoreRefresh(), PairingPortDiscovery.hasLocalDevVPNInterface {
            do {
                try await library.refreshAltStore(automatic: true)
                messages.append(String(localized: "AltStore refreshed. Reopen it to check the new expiration date."))
            } catch {
                messages.append(String(localized: "AltStore refresh failed. See Refresh Attempts for details."))
            }
            if !Task.isCancelled { backgroundRefreshStatus = messages.joined(separator: " ") }
        }
    }
}

struct SavedSource: Codable, Identifiable, Sendable {
    let name: String
    let url: URL

    var id: URL { url }
}

private struct StoreView: View {
    private enum Tab: Hashable { case browse, news, apps, sources, settings }

    private enum StoreSheet: Identifiable {
        case source(URL?)
        case install(URL?)

        var id: String {
            switch self {
            case .source: "source"
            case .install: "install"
            }
        }
    }

    @EnvironmentObject private var library: AppLibrary
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("savedSources") private var savedSources = Data()
    @AppStorage("homeScreenIconStyle") private var homeScreenIconStyle = HomeScreenIconStyle.standard
    @AppStorage("backgroundRefresh") private var backgroundRefresh = false
    @AppStorage("backgroundRefreshStatus") private var backgroundRefreshStatus = ""
    @State private var sheet: StoreSheet?
    @State private var browsePath: [BrowseAppRoute] = []
    @State private var query = ""
    @State private var category: String?
    @State private var reloadID = UUID()
    @State private var tab = Tab.browse
    @StateObject private var catalogs = CatalogLibrary()
    @StateObject private var homeScreenIcon = HomeScreenIconController()

    private var sources: [SavedSource] {
        (try? JSONDecoder().decode([SavedSource].self, from: savedSources)) ?? []
    }

    private var useDarkHomeScreenIcon: Bool? {
        guard scenePhase == .active else { return nil }
        switch homeScreenIconStyle {
        case .standard: return false
        case .dark: return true
        case .system: return colorScheme == .dark
        }
    }

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack(path: $browsePath) {
                BrowseView(query: $query, category: $category, sources: sources, reload: { reloadID = UUID() },
                           addSource: showAddSource)
                    .navigationDestination(for: BrowseAppRoute.self) { route in
                        BrowseAppDestination(route: route, sources: sources)
                    }
            }
            .tabItem { Label("Browse", systemImage: "square.grid.2x2") }
            .tag(Tab.browse)
            NavigationStack {
                NewsView(sources: sources)
            }
            .tabItem { Label("News", systemImage: "newspaper") }
            .tag(Tab.news)
            NavigationStack {
                MyAppsView { sheet = .install(nil) }
            }
            .tabItem { Label("My Apps", systemImage: "app.badge") }
            .tag(Tab.apps)
            NavigationStack {
                sourcesList
            }
            .tabItem { Label("Sources", systemImage: "shippingbox") }
            .tag(Tab.sources)
            NavigationStack {
                List {
                    NavigationLink("Apple TV Pairing") { PairingSettingsView() }
                    NavigationLink("Developer Signing") { DeveloperSigningSettingsView() }
                    Section("Appearance") {
                        Picker("Home Screen Icon", selection: $homeScreenIconStyle) {
                            Text("Standard").tag(HomeScreenIconStyle.standard)
                            Text("Dark").tag(HomeScreenIconStyle.dark)
                            Text("Follow Apple TV Appearance").tag(HomeScreenIconStyle.system)
                        }
                        if let error = homeScreenIcon.errorMessage {
                            Text(error).foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        Toggle("Background Refresh", isOn: $backgroundRefresh)
                        if backgroundRefresh, !backgroundRefreshStatus.isEmpty {
                            Text(backgroundRefreshStatus).foregroundStyle(.secondary)
                        }
                    } footer: {
                        Text("Requires LocalDevVPN. AltStore may close when it refreshes itself.")
                    }
                    Section("Diagnostics") {
                        NavigationLink("Refresh Attempts") { ActivityView(mode: .refreshAttempts) }
                        NavigationLink("Error Log") { ActivityView(mode: .errorLog) }
                    }
                }
                .navigationTitle("Settings")
            }
            .tabItem { Label("Settings", systemImage: "gearshape") }
            .tag(Tab.settings)
        }
        .tint(StoreColors.accent(for: colorScheme))
        .environmentObject(catalogs)
        .onChange(of: useDarkHomeScreenIcon, initial: true) { _, useDark in
            homeScreenIcon.update(useDarkIcon: useDark)
        }
        .task(id: CatalogLoadID(urls: sources.map(\.url), reloadID: reloadID)) {
            await catalogs.reload(sources)
        }
        .sheet(item: $sheet) { destination in
            switch destination {
            case .source(let url):
                AddSourceView(address: url?.absoluteString ?? "") { source, catalog in
                    try save(sources.filter { $0.id != source.id } + [source])
                    catalogs.store(catalog, for: source.url)
                }
            case .install(let url):
                InstallIPAView(address: url?.absoluteString ?? "")
            }
        }
        .onOpenURL(perform: openLink)
    }

    private var sourcesList: some View {
        List {
            Button("Add Source", action: showAddSource)
            NavigationLink("Recommended Sources") {
                RecommendedSourcesView(added: Set(sources.map(\.url))) { url in
                    sheet = .source(url)
                }
            }
            if sources.isEmpty {
                Text("Add an AltStore source that publishes apps for Apple TV.")
                    .foregroundStyle(.secondary)
            }
            ForEach(sources) { source in
                NavigationLink {
                    CatalogView(source: source) {
                        try save(sources.filter { $0.id != source.id })
                        catalogs.remove(source.url)
                    }
                } label: {
                    HStack(spacing: 24) {
                        CatalogIcon(url: catalogs.loaded[source.url]?.iconURL)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(source.name).font(.headline)
                            Text(catalogs.loaded[source.url]?.subtitle ?? source.url.host ?? source.url.absoluteString)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .navigationTitle("Sources")
    }

    private func showAddSource() {
        tab = .sources
        sheet = .source(nil)
    }

    private func openLink(_ url: URL) {
        guard sheet == nil, !library.isBusy, let link = StoreLink(url: url) else { return }
        switch link {
        case .source(let url):
            tab = .sources
            sheet = .source(url)
        case .install(let url):
            tab = .apps
            sheet = .install(url)
        case .search(let text):
            tab = .browse
            browsePath = []
            query = text
            category = nil
        case .app(let bundleIdentifier):
            tab = .browse
            browsePath = [BrowseAppRoute(bundleIdentifier: bundleIdentifier)]
        }
    }

    private struct CatalogLoadID: Equatable {
        let urls: [URL]
        let reloadID: UUID
    }

    private func save(_ sources: [SavedSource]) throws {
        savedSources = try JSONEncoder().encode(sources)
    }
}

private enum HomeScreenIconStyle: String {
    case standard, dark, system
}

@MainActor
private final class HomeScreenIconController: ObservableObject {
    @Published private(set) var errorMessage: String?
    private var useDarkIcon: Bool?
    private var isChangingIcon = false

    func update(useDarkIcon: Bool?) {
        self.useDarkIcon = useDarkIcon
        applyIcon()
    }

    private func applyIcon() {
        guard let useDarkIcon, !isChangingIcon else { return }
        let app = UIApplication.shared
        let iconName = useDarkIcon ? "DarkAppIcon" : nil
        guard app.alternateIconName != iconName else {
            errorMessage = nil
            return
        }
        guard app.supportsAlternateIcons else {
            errorMessage = String(localized: "This Apple TV can’t change the Home Screen icon.")
            return
        }

        isChangingIcon = true
        Task {
            do {
                try await app.setAlternateIconName(iconName)
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
            isChangingIcon = false
            if self.useDarkIcon != useDarkIcon { applyIcon() }
        }
    }
}

private struct PairingSettingsView: View {
    private struct Verification {
        let id = UUID()
        let configuration: PairingConfiguration
        let file: SetupAppData.StagedFile?
    }

    @EnvironmentObject private var library: AppLibrary
    @State private var savedPairing: PairingConfiguration?
    @State private var pendingPairing: Verification?
    @State private var record = ""
    @State private var port = ""
    @State private var message: String?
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
                if let message {
                    Text(message).foregroundStyle(.secondary)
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
                message = error.localizedDescription
            }
        }
        .task(id: detectingPort) {
            guard detectingPort else { return }
            defer { detectingPort = false }
            message = nil
            let discovered = await PairingPortDiscovery.localPort()
            guard !Task.isCancelled else { return }
            if let discovered {
                port = String(discovered)
            } else {
                message = String(localized: "No pairing port found on this Apple TV. Enter the port from your setup computer.")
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
                message = request.file?.removeIfUnchanged().message
            } catch {
                guard !Task.isCancelled else { return }
                library.recordFailure(.pairing, error: error)
                message = error.localizedDescription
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
            message = nil
            pendingPairing = Verification(configuration: candidate, file: nil)
        } catch {
            message = error.localizedDescription
        }
    }

    private func importPairing() {
        do {
            let file = try SetupAppData.read(named: "AltStorePairing.plist")
            let configuration = try PropertyListDecoder().decode(PairingConfiguration.self, from: file.data)
            message = nil
            pendingPairing = Verification(configuration: configuration, file: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            message = String(localized: "Prepare AltStorePairing.plist in the app container using the setup instructions.")
        } catch {
            message = error.localizedDescription
        }
    }

    private func forgetPairing() {
        do {
            try PairingKeychain.delete()
            savedPairing = nil
            record = ""
            port = ""
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }
}

private struct CatalogView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var catalogs: CatalogLibrary
    @State private var catalog: SourceCatalog?
    @State private var errorMessage: String?
    @State private var loadID = UUID()
    @State private var loading = true
    @State private var confirmingRemoval = false
    @State private var query = ""
    let source: SavedSource
    let remove: () throws -> Void

    var body: some View {
        List {
            if let catalog {
                Section {
                    if let header = catalog.headerURL, header.scheme?.lowercased() == "https" {
                        CatalogScreenshot(url: header).frame(height: 235)
                    }
                    if let subtitle = catalog.subtitle { Text(subtitle) }
                    if let description = catalog.description { Text(description).foregroundStyle(.secondary) }
                }
            }
            Section("Apps") {
                TextField("Search this source", text: $query)
                if loading {
                    ProgressView("Loading source")
                }
                if let catalog {
                    let matches = catalog.apps.indices.filter { catalog.apps[$0].matches(query) }
                    if matches.isEmpty {
                        Text(query.isEmpty ? "This source has no apps." : "No apps match your search.")
                    }
                    ForEach(matches, id: \.self) { index in
                        let app = catalog.apps[index]
                        NavigationLink {
                            AppDetailsView(app: app, sourceURL: source.url)
                        } label: {
                            CatalogAppRow(app: app)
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
                catalogs.store(updated, for: source.url)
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
                    NavigationLink("View App IDs") { AppIdentifiersView() }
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
            message = try DeveloperSigning.importFromAppData().message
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

struct AppDetailsView: View {
    private struct Installation: Equatable {
        let version: SourceCatalog.Version
        let method: InstallationMethod
    }

    let app: SourceCatalog.App
    var sourceURL: URL? = nil
    @EnvironmentObject private var library: AppLibrary
    @State private var selectedVersion: SourceCatalog.Version?
    @State private var installation: Installation?
    @State private var confirmInstall = false
    @State private var installStatus: String?

    var body: some View {
        List {
            Section {
                AppShowcase(app: app)
                    .clipShape(RoundedRectangle(cornerRadius: 28))
                    .listRowBackground(Color.clear)
                if let version = app.versions.first(where: { $0.downloadURL != nil && $0.isCompatibleWithCurrentTV }) {
                    Button {
                        selectedVersion = version
                        confirmInstall = true
                    } label: {
                        Label(installLabel(for: version), systemImage: "arrow.down.app")
                            .font(.headline)
                    }
                    .disabled(installation != nil || library.isBusy)
                } else if app.versions.contains(where: { $0.downloadURL != nil }) {
                    Text("No release supports this version of tvOS.").foregroundStyle(.secondary)
                }
                if installation != nil { ProgressView("Installing") }
                if let installStatus { Text(installStatus).foregroundStyle(.secondary) }
            }
            if let description = app.localizedDescription, !description.isEmpty {
                Section("About") { Text(description) }
            }
            let images = app.screenshots.filter { $0.scheme?.lowercased() == "https" }
            if !images.isEmpty {
                Section("Screenshots") {
                    ForEach(images.indices, id: \.self) { index in
                        NavigationLink {
                            CatalogScreenshot(url: images[index]).padding(32).background(StoreCanvas())
                                .navigationTitle(app.name)
                        } label: {
                            HStack(spacing: 28) {
                                CatalogScreenshot(url: images[index])
                                    .frame(width: 288, height: 162)
                                    .clipShape(RoundedRectangle(cornerRadius: 14))
                                    .accessibilityHidden(true)
                                Text("Screenshot \(index + 1)")
                            }
                        }
                    }
                }
            }
            if let permissions = app.permissions, !permissions.privacy.isEmpty || !permissions.entitlements.isEmpty {
                Section("Permissions Listed by the Source") {
                    ForEach(permissions.privacy.keys.sorted(), id: \.self) { key in
                        VStack(alignment: .leading) {
                            Text(key)
                            if let usage = permissions.privacy[key], !usage.isEmpty {
                                Text(usage).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    ForEach(Array(Set(permissions.entitlements)).sorted(), id: \.self) { entitlement in
                        Text(entitlement)
                    }
                }
            }
            if !app.versions.isEmpty {
                Section("Versions") {
                    ForEach(app.versions.indices, id: \.self) { index in
                        let version = app.versions[index]
                        if version.downloadURL != nil && version.isCompatibleWithCurrentTV {
                            Button {
                                selectedVersion = version
                                confirmInstall = true
                            } label: {
                                HStack {
                                    releaseDetails(version)
                                    Spacer()
                                    Text(installLabel(for: version))
                                }
                            }
                            .disabled(installation != nil || library.isBusy)
                        } else {
                            releaseDetails(version)
                        }
                    }
                }
            }
        }
        .alert("Install App?", isPresented: $confirmInstall) {
            Button("Sign and Install") { startInstallation(method: .sign) }
            Button("Renew Profile and Install") { startInstallation(method: .renew) }
            Button("Install Signed IPA") { startInstallation(method: .signedIPA) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Renewal uses the App Store Connect key from Settings.")
        }
        .task(id: installation) {
            guard let request = installation else { return }
            defer { installation = nil }
            do {
                let installed = try await library.install(
                    request.version, bundleIdentifier: app.bundleIdentifier, name: app.name,
                    method: request.method, sourceURL: sourceURL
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

    private func installLabel(for version: SourceCatalog.Version) -> String {
        if library.apps.contains(where: { $0.id == app.bundleIdentifier && version.isNewer(than: $0.version) }) {
            return String(localized: "Update to \(version.version)")
        }
        return String(localized: "Install \(version.version)")
    }

    private func releaseDetails(_ version: SourceCatalog.Version) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(version.version)
            if let date = version.date {
                Text(date.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary)
            }
            if !version.isCompatibleWithCurrentTV {
                Text("Incompatible with this version of tvOS").font(.caption).foregroundStyle(.secondary)
            }
            if let notes = version.notes, !notes.isEmpty {
                Text(notes).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func startInstallation(method: InstallationMethod) {
        guard let selectedVersion else { return }
        installStatus = nil
        installation = Installation(version: selectedVersion, method: method)
    }
}
