import Foundation
import SwiftUI

@main
struct AltStoreTVApp: App {
    var body: some Scene {
        WindowGroup {
            SourcesView()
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

private struct AppDetailsView: View {
    let app: SourceCatalog.App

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
                        Text(app.versions[index].version)
                    }
                }
            }
        }
        .navigationTitle(app.name)
    }
}
