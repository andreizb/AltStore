import SwiftUI

struct AddSourceView: View {
    private struct Preview {
        let url: URL
        let catalog: SourceCatalog
    }

    @Environment(\.dismiss) private var dismiss
    @State private var address: String
    @State private var request: URL?
    @State private var preview: Preview?
    @State private var errorMessage: String?
    @FocusState private var addSourceFocused: Bool
    let save: (SavedSource, SourceCatalog) throws -> Void

    init(address: String, save: @escaping (SavedSource, SourceCatalog) throws -> Void) {
        _address = State(initialValue: address)
        self.save = save
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Source URL", text: $address)
                        .disabled(request != nil)
                    if preview == nil {
                        Button("Preview Source", systemImage: "doc.text.magnifyingglass", action: load)
                            .disabled(request != nil || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if request != nil { ProgressView("Loading source") }
                    if let errorMessage { Text(errorMessage).foregroundStyle(.secondary) }
                }
                if let preview {
                    Section {
                        HStack(spacing: 24) {
                            CatalogIcon(url: preview.catalog.iconURL)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(preview.catalog.name).font(.headline)
                                if let host = preview.url.host { Text(host).foregroundStyle(.secondary) }
                            }
                        }
                        if let subtitle = preview.catalog.subtitle { Text(subtitle) }
                        if let description = preview.catalog.description, !description.isEmpty {
                            Text(description).foregroundStyle(.secondary).lineLimit(4)
                        }
                        Button("Add Source", systemImage: "plus", action: { addSource(preview) })
                            .focused($addSourceFocused)
                    }
                    let apps = preview.catalog.browsableApps
                    if !apps.isEmpty {
                        Section("\(apps.count) Apps") {
                            ForEach(apps.prefix(5).indices, id: \.self) { index in
                                CatalogAppRow(app: apps[index])
                            }
                        }
                    }
                }
                Button("Cancel", role: .cancel) { dismiss() }
            }
            .navigationTitle("Add Source")
        }
        .onChange(of: address) { _, _ in
            preview = nil
            errorMessage = nil
        }
        .onChange(of: preview != nil) { _, ready in
            if ready { addSourceFocused = true }
        }
        .task(id: request) {
            guard let request else { return }
            defer { self.request = nil }
            do {
                let catalog = try await SourceCatalog.fetch(from: request)
                try Task.checkCancellation()
                preview = Preview(url: request, catalog: catalog)
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error is DecodingError
                    ? String(localized: "This URL did not return a valid AltStore source.")
                    : error.localizedDescription
            }
        }
    }

    private func load() {
        guard let url = SourceCatalog.url(from: address) else {
            errorMessage = SourceError.invalidURL.localizedDescription
            return
        }
        errorMessage = nil
        request = url
    }

    private func addSource(_ preview: Preview) {
        do {
            try save(SavedSource(name: preview.catalog.name, url: preview.url), preview.catalog)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct RecommendedSourcesView: View {
    @State private var recommendations: [SourceDirectory.Recommendation]?
    @State private var failed = false
    @State private var request = UUID()
    let added: Set<URL>
    let preview: (URL) -> Void

    var body: some View {
        List {
            if let recommendations {
                if recommendations.isEmpty {
                    Text("No recommended sources are available.").foregroundStyle(.secondary)
                } else {
                    Section {
                        ForEach(recommendations) { entry in
                            Button {
                                preview(entry.url)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(entry.identifier).font(.headline)
                                        if let host = entry.url.host, host.caseInsensitiveCompare(entry.identifier) != .orderedSame {
                                            Text(host).font(.callout).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if added.contains(entry.url) {
                                        Label("Added", systemImage: "checkmark.circle")
                                    }
                                }
                            }
                            .disabled(added.contains(entry.url))
                        }
                    } footer: {
                        Text("AltStore Classic recommends these sources. App availability varies on Apple TV.")
                    }
                }
            } else if failed {
                Text("Could not load recommended sources.").foregroundStyle(.secondary)
                Button("Retry", systemImage: "arrow.clockwise") { request = UUID() }
            } else {
                ProgressView("Loading recommendations")
            }
        }
        .navigationTitle("Recommended Sources")
        .task(id: request) {
            failed = false
            do {
                let directory = try await SourceDirectory.fetch()
                try Task.checkCancellation()
                recommendations = directory.recommendations
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}
