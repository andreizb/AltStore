import Foundation
import SwiftUI
import UIKit

@main
struct AltStoreTVApp: App {
    var body: some Scene {
        WindowGroup { IconCheckView() }
    }
}

private struct IconCheckView: View {
    var body: some View {
        Text("Home Screen Icon Check")
            .task {
                let directory = URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Library/Caches")
                let url = directory.appending(path: "icon-result.txt")
                func report(_ message: String) {
                    print("Icon check: \(message)")
                    do {
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        try message.write(to: url, atomically: true, encoding: .utf8)
                    } catch {
                        print("Icon check output error: \(error)")
                    }
                }
                let requested = ProcessInfo.processInfo.arguments.contains("--dark-icon") ? "DarkAppIcon" : nil
                let app = UIApplication.shared
                do {
                    for _ in 0..<40 where app.applicationState != .active {
                        try await Task.sleep(for: .milliseconds(250))
                    }
                    guard app.applicationState == .active else {
                        report("The app did not become active.")
                        return
                    }
                    guard app.supportsAlternateIcons else {
                        report("Simulator reports alternate icons are unavailable.")
                        return
                    }
                    let previous = app.alternateIconName ?? "standard"
                    try await app.setAlternateIconName(requested)
                    let current = app.alternateIconName ?? "standard"
                    let expected = requested ?? "standard"
                    report("\(previous) -> \(current) (expected \(expected))")
                } catch {
                    report("\(error)")
                }
            }
    }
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
    @State private var lastReloadID: UUID?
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
                NewsView(sources: sources, reload: { reloadID = UUID() }, addSource: showAddSource)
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
            let ignoringCache = lastReloadID != nil && lastReloadID != reloadID
            lastReloadID = reloadID
            await catalogs.reload(sources, ignoringCache: ignoringCache)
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
                    CatalogView(source: source, reload: { reloadID = UUID() }) {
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
    @State private var errorMessage: String?
    @State private var confirmingRemoval = false
    @State private var query = ""
    let source: SavedSource
    let reload: () -> Void
    let remove: () throws -> Void

    private var catalog: SourceCatalog? { catalogs.loaded[source.url] }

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
                if catalogs.loading {
                    ProgressView("Loading source")
                }
                if let catalog {
                    let matches = catalog.browsableApps.filter { $0.matches(query) }
                    if matches.isEmpty {
                        Text(query.isEmpty ? "This source lists no apps for Apple TV." : "No apps match your search.")
                    }
                    ForEach(matches, id: \.bundleIdentifier) { app in
                        NavigationLink {
                            AppDetailsView(app: app)
                        } label: {
                            CatalogAppRow(app: app)
                        }
                    }
                }
                if let errorMessage = errorMessage ?? catalogs.failures[source.url] {
                    Text(errorMessage).foregroundStyle(.secondary)
                }
            }
            Section("Source") {
                Button("Reload Sources", action: reload).disabled(catalogs.loading)
                Button("Remove Source", role: .destructive) { confirmingRemoval = true }
            }
        }
        .navigationTitle(catalog?.name ?? source.name)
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
            if !app.isDeclaredTVApp {
                Section("Compatibility") { Text("This source does not declare Apple TV support for this app.") }
            }
            if !app.tvReleases.isEmpty {
                Section("Versions") {
                    ForEach(app.tvReleases.indices, id: \.self) { index in
                        releaseDetails(app.tvReleases[index])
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
            if (version.platforms ?? app.platforms)?.supportsTV == true && !version.isCompatibleWithCurrentTV {
                Text("Incompatible with this version of tvOS").font(.caption).foregroundStyle(.secondary)
            }
            if let notes = version.notes, !notes.isEmpty {
                Text(notes).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
