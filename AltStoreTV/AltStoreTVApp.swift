import Foundation
import SwiftUI

@main
struct AltStoreTVApp: App {
    var body: some Scene {
        WindowGroup { StoreView() }
    }
}

struct SavedSource: Codable, Identifiable, Sendable {
    let name: String
    let url: URL

    var id: URL { url }
}

private struct StoreView: View {
    private enum Tab: Hashable { case browse, news, sources }

    private enum StoreSheet: Identifiable {
        case source(URL?)

        var id: String {
            switch self {
            case .source: "source"
            }
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("savedSources") private var savedSources = Data()
    @State private var sheet: StoreSheet?
    @State private var browsePath: [BrowseAppRoute] = []
    @State private var query = ""
    @State private var category: String?
    @State private var reloadID = UUID()
    @State private var tab = Tab.browse
    @StateObject private var catalogs = CatalogLibrary()

    private var sources: [SavedSource] {
        (try? JSONDecoder().decode([SavedSource].self, from: savedSources)) ?? []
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
                sourcesList
            }
            .tabItem { Label("Sources", systemImage: "shippingbox") }
            .tag(Tab.sources)
        }
        .tint(StoreColors.accent(for: colorScheme))
        .environmentObject(catalogs)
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
        guard sheet == nil, let link = StoreLink(url: url) else { return }
        switch link {
        case .source(let url):
            tab = .sources
            sheet = .source(url)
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
                            AppDetailsView(app: app)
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
            catalog = catalogs.loaded[source.url]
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

struct AppDetailsView: View {
    let app: SourceCatalog.App

    var body: some View {
        List {
            Section {
                AppShowcase(app: app)
                    .clipShape(RoundedRectangle(cornerRadius: 28))
                    .listRowBackground(Color.clear)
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
                        releaseDetails(app.versions[index])
                    }
                }
            }
        }
        .navigationTitle(app.name)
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
}
