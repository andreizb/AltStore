import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct AppleTVSettingsView: View {
    @StateObject private var discovery = AppleTVDiscovery()
    @ObservedObject private var model: AppleTVSettingsModel
    @State private var showingPicker = false
    @State private var showingInstall = false
    @State private var pendingIPA: URL?
    @State private var bundleIdentifier = ""
    @State private var pin = ""
    @State private var confirmForget = false

    static func makeViewController() -> UIViewController {
        let model = AppleTVSettingsModel.shared
        let controller = UIHostingController(rootView: AppleTVSettingsView(model: model))
        model.presenter = controller
        return controller
    }

    private init(model: AppleTVSettingsModel) {
        self.model = model
    }

    private var pairedEndpoint: AppleTVEndpoint? {
        guard let saved = model.tv else { return nil }
        let matches = discovery.endpoints.filter { $0.hostName.caseInsensitiveCompare(saved.hostName) == .orderedSame }
        return matches.first(where: { !$0.canPair }) ?? matches.first
    }

    var body: some View {
        Form {
            if let tv = model.tv {
                Section {
                    LabeledContent("Paired Apple TV", value: tv.name)
                    if pairedEndpoint == nil {
                        Text("Apple TV is out of reach. Check Wi-Fi or open Remote App and Devices on the Apple TV.")
                            .foregroundStyle(.secondary)
                    }
                    Button("Choose tvOS IPA…") { showingPicker = true }
                        .disabled(pairedEndpoint == nil || model.activity != nil)
                    Button("Forget Apple TV", role: .destructive) { confirmForget = true }
                        .disabled(model.activity != nil)
                }
                if !model.apps.isEmpty {
                    Section("Installed from this iPhone") {
                        if let endpoint = pairedEndpoint {
                            Button("Refresh All") { model.refresh(model.apps, at: endpoint) }
                                .disabled(model.activity != nil)
                        }
                        ForEach(model.apps) { app in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(app.name)
                                    Text("Expires \(app.expiration.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let endpoint = pairedEndpoint {
                                    Button("Refresh") { model.refresh([app], at: endpoint) }
                                        .buttonStyle(.borderless)
                                        .disabled(model.activity != nil)
                                }
                            }
                        }
                    }
                }
            } else {
                Section {
                    ForEach(discovery.endpoints.filter(\.canPair)) { endpoint in
                        Button(endpoint.name) { model.pair(endpoint) }
                            .disabled(model.activity != nil)
                    }
                    if discovery.endpoints.filter(\.canPair).isEmpty {
                        Text("Open Settings → Remotes and Devices → Remote App and Devices on your Apple TV.")
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Pair Apple TV")
                } footer: {
                    Text("Use the same local network on both devices.")
                }
            }

            if let activity = model.activity {
                Section { ProgressView(activity) }
            }
            if let message = model.message {
                Section { Text(message).foregroundStyle(.secondary) }
            }
            if let error = discovery.error, pairedEndpoint == nil {
                Section { Text(error.localizedDescription).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Apple TV")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            model.load()
            discovery.start()
        }
        .onDisappear {
            discovery.stop()
            if model.requestingPIN { model.submitPIN(nil) }
        }
        .fileImporter(isPresented: $showingPicker, allowedContentTypes: [.init(filenameExtension: "ipa") ?? .data]) { result in
            do {
                let url = try result.get()
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let contents = try IPAPackage.inspect(at: url)
                pendingIPA = url
                bundleIdentifier = contents.bundleIdentifier
                showingInstall = true
            } catch {
                model.message = error.localizedDescription
            }
        }
        .alert("Install on Apple TV?", isPresented: $showingInstall) {
            TextField("Bundle identifier", text: $bundleIdentifier)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Install") {
                if let url = pendingIPA, let endpoint = pairedEndpoint {
                    model.install(url, bundleIdentifier: bundleIdentifier, at: endpoint)
                }
                pendingIPA = nil
            }
            .disabled(!IPAPackage.isBundleIdentifier(bundleIdentifier))
            Button("Cancel", role: .cancel) { pendingIPA = nil }
        } message: {
            Text("Keep the installed app’s bundle identifier when replacing or refreshing it.")
        }
        .alert("Enter the Apple TV Code", isPresented: $model.requestingPIN) {
            TextField("Six-digit code", text: $pin)
                .keyboardType(.asciiCapableNumberPad)
            Button("Pair") {
                model.submitPIN(pin)
                pin = ""
            }
            .disabled(pin.utf8.count != 6 || !pin.utf8.allSatisfy { (48...57).contains($0) })
            Button("Cancel", role: .cancel) {
                model.submitPIN(nil)
                pin = ""
            }
        }
        .alert("Forget Apple TV?", isPresented: $confirmForget) {
            Button("Forget", role: .destructive) { model.forget() }
            Button("Cancel", role: .cancel) {}
        }
    }
}

@MainActor
private final class AppleTVSettingsModel: ObservableObject {
    static let shared = AppleTVSettingsModel()

    weak var presenter: UIViewController?
    @Published private(set) var tv: AppleTVConnection?
    @Published private(set) var apps: [AppleTVInstalledApp] = []
    @Published private(set) var activity: String?
    @Published var requestingPIN = false
    @Published var message: String?
    private var pendingPIN: CheckedContinuation<String?, Never>?

    func load() {
        do {
            tv = try AppleTVConnection.saved()
            apps = try tv.map(AppleTVInstall.apps(for:)) ?? []
        } catch {
            message = error.localizedDescription
        }
    }

    func forget() {
        do {
            try AppleTVConnection.forget()
            load()
        } catch {
            message = error.localizedDescription
        }
    }

    func pair(_ endpoint: AppleTVEndpoint) {
        run(String(localized: "Pairing Apple TV…")) {
            let tv = try await AppleTVConnection.pair(endpoint) { [weak self] in
                await self?.requestPIN()
            }
            try tv.save()
            self.load()
        }
    }

    func install(_ url: URL, bundleIdentifier: String, at endpoint: AppleTVEndpoint) {
        guard let tv, let presenter else { return }
        run(String(localized: "Signing and installing…")) {
            let signing = try await AppleTVInstall.SigningSession.authenticate(presenter: presenter)
            let app = try await AppleTVInstall.install(url, bundleIdentifier: bundleIdentifier, on: tv, at: endpoint, signing: signing)
            self.load()
            self.message = String(localized: "Installed \(app.name).")
        }
    }

    func refresh(_ apps: [AppleTVInstalledApp], at endpoint: AppleTVEndpoint) {
        guard let tv, let presenter else { return }
        run(String(localized: "Refreshing apps…")) {
            let signing = try await AppleTVInstall.SigningSession.authenticate(presenter: presenter)
            var failures: [String] = []
            for app in apps {
                do {
                    _ = try await AppleTVInstall.refresh(app, on: tv, at: endpoint, signing: signing)
                } catch {
                    failures.append("\(app.name) — \(error.localizedDescription)")
                }
            }
            self.load()
            let count = apps.count - failures.count
            let result = String(localized: "Refreshed \(count) of \(apps.count) apps.")
            self.message = ([result] + failures).joined(separator: "\n")
        }
    }

    func submitPIN(_ pin: String?) {
        let continuation = pendingPIN
        pendingPIN = nil
        requestingPIN = false
        continuation?.resume(returning: pin)
    }

    private func requestPIN() async -> String? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                pendingPIN = continuation
                requestingPIN = true
            }
        } onCancel: {
            Task { @MainActor in self.submitPIN(nil) }
        }
    }

    private func run(_ label: String, work: @escaping @MainActor () async throws -> Void) {
        guard activity == nil else { return }
        activity = label
        message = nil
        Task {
            defer { activity = nil }
            do {
                try await work()
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
