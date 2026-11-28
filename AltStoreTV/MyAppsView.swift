import SwiftUI

struct MyAppsView: View {
    private enum RefreshRequest: Equatable {
        case apps([String])
        case altStore
    }

    @EnvironmentObject private var library: AppLibrary
    @State private var refreshRequest: RefreshRequest?
    @State private var refreshErrors: [String: String] = [:]
    @State private var status: String?
    @State private var altStoreExpiration: Date?

    private var refreshable: [String] {
        library.apps.filter(\.canRefresh).map(\.id)
    }

    var body: some View {
        List {
            if let altStoreExpiration {
                Button {
                    refreshRequest = .altStore
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("AltStore")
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
                Button("Refresh All Apps") { refreshRequest = .apps(refreshable) }
                    .disabled(library.isBusy || refreshRequest != nil)
            }
            if let status {
                Text(status).foregroundStyle(.secondary)
            }
            if library.apps.isEmpty {
                Text("Apps you install from AltStore appear here.")
                    .foregroundStyle(.secondary)
            }
            ForEach(library.apps) { app in
                if app.canRefresh {
                    Button {
                        refreshRequest = .apps([app.id])
                    } label: {
                        HStack {
                            appDetails(app)
                            Spacer()
                            if library.activeApp == app.id {
                                ProgressView()
                            } else {
                                Text("Refresh")
                            }
                        }
                    }
                    .disabled(library.isBusy || refreshRequest != nil)
                } else {
                    appDetails(app)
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
                }
            } catch {
                guard !Task.isCancelled else { return }
                status = error.localizedDescription
            }
        }
    }

    private func appDetails(_ app: InstalledApp) -> some View {
        VStack(alignment: .leading) {
            Text(app.name)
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

    private func expirationLabel(_ date: Date) -> some View {
        Text("Provisioning expires \(date.formatted(date: .abbreviated, time: .omitted)).")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}
