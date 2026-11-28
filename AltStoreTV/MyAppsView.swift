import SwiftUI

struct MyAppsView: View {
    @EnvironmentObject private var library: AppLibrary
    @State private var refreshRequest: [String]?
    @State private var refreshErrors: [String: String] = [:]
    @State private var status: String?

    private var refreshable: [String] {
        library.apps.filter(\.canRefresh).map(\.id)
    }

    var body: some View {
        List {
            if !refreshable.isEmpty {
                Button("Refresh All") { refreshRequest = refreshable }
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
                        refreshRequest = [app.id]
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
        .task(id: refreshRequest) {
            guard let selection = refreshRequest else { return }
            defer { refreshRequest = nil }
            status = nil
            refreshErrors = refreshErrors.filter { !selection.contains($0.key) }
            do {
                let result = try await library.refresh(selection)
                try Task.checkCancellation()
                refreshErrors.merge(result.failures) { _, new in new }
                let refreshed = result.total - result.failures.count
                status = String(localized: "Refreshed \(refreshed) of \(result.total) apps.")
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
                Text("Provisioning expires \(date.formatted(date: .abbreviated, time: .omitted)).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let problem = refreshErrors[app.id] {
                Text(problem).font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
