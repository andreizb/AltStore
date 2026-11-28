import Foundation
import SwiftUI

@MainActor
final class CatalogLibrary: ObservableObject {
    @Published private(set) var loaded: [URL: SourceCatalog] = [:]
    @Published private(set) var failures: [URL: String] = [:]
    @Published private(set) var loading = false
    private var generation = UUID()

    func reload(_ sources: [SavedSource]) async {
        let generation = UUID()
        self.generation = generation
        let urls = Set(sources.map(\.url))
        loaded = loaded.filter { urls.contains($0.key) }
        failures = [:]
        loading = !urls.isEmpty
        defer { if self.generation == generation { loading = false } }

        await withTaskGroup(of: (URL, Result<SourceCatalog, Error>).self) { group in
            for url in urls {
                group.addTask {
                    do { return (url, .success(try await SourceCatalog.fetch(from: url))) }
                    catch { return (url, .failure(error)) }
                }
            }
            for await (url, result) in group {
                guard self.generation == generation, !Task.isCancelled else { return }
                switch result {
                case .success(let catalog): store(catalog, for: url)
                case .failure(let error): failures[url] = error.localizedDescription
                }
            }
        }
    }

    func store(_ catalog: SourceCatalog, for url: URL) {
        loaded[url] = catalog
        failures[url] = nil
    }

    func remove(_ url: URL) {
        loaded[url] = nil
        failures[url] = nil
    }

    func update(for installed: InstalledApp) -> (version: SourceCatalog.Version, sourceURL: URL)? {
        let sourceURL: URL
        if let url = installed.sourceURL {
            sourceURL = url
        } else {
            let matches = loaded.filter { _, catalog in
                catalog.apps.contains { app in
                    app.bundleIdentifier == installed.bundleIdentifier && app.versions.contains { version in
                        version.downloadURL != nil && version.downloadURL == installed.version.downloadURL &&
                            version.sha256 == installed.version.sha256
                    }
                }
            }
            guard matches.count == 1, let source = matches.keys.first else { return nil }
            sourceURL = source
        }
        let version = loaded[sourceURL]?.apps.first { $0.bundleIdentifier == installed.bundleIdentifier }?
            .versions.filter { $0.downloadURL != nil && $0.isNewer(than: installed.version) }
            .max { $1.isNewer(than: $0) }
        return version.map { ($0, sourceURL) }
    }
}

private struct CatalogEntryID: Hashable {
    let source: URL
    let index: Int
}

struct BrowseView: View {
    private enum Sort: String, CaseIterable {
        case name = "Name", developer = "Developer", latest = "Recently Updated"
    }

    private struct Entry: Identifiable {
        let index: Int
        let app: SourceCatalog.App
        let source: SavedSource
        var id: CatalogEntryID { CatalogEntryID(source: source.url, index: index) }
    }

    @EnvironmentObject private var catalogs: CatalogLibrary
    @State private var query = ""
    @State private var category: String?
    @AppStorage("catalogSort") private var sort = Sort.name
    let sources: [SavedSource]
    let reload: () -> Void

    private var entries: [Entry] {
        sources.flatMap { source in
            (catalogs.loaded[source.url]?.apps ?? []).enumerated().map {
                Entry(index: $0.offset, app: $0.element, source: source)
            }
        }
    }

    var body: some View {
        let entries = entries
        let categories = Set(entries.compactMap(\.app.category)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let matches = entries.filter { entry in
            (category == nil || entry.app.category == category) && entry.app.matches(query)
        }.sorted(by: sortsBefore)
        List {
            Section {
                TextField("Search apps", text: $query)
                if !categories.isEmpty {
                    Picker("Category", selection: $category) {
                        Text("All Categories").tag(nil as String?)
                        ForEach(categories, id: \.self) { Text($0.capitalized).tag(Optional($0)) }
                    }
                }
                Picker("Sort", selection: $sort) {
                    ForEach(Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
            if catalogs.loading {
                ProgressView("Loading sources")
            }
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, category == nil {
                let featured = entries.filter { entry in
                    catalogs.loaded[entry.source.url]?.featuredApps.contains(entry.app.bundleIdentifier) == true
                }
                if !featured.isEmpty {
                    Section("Featured") { ForEach(featured, content: appLink) }
                }
            }
            Section("Apps") {
                if sources.isEmpty {
                    Text("Add a catalog in Sources to browse apps.")
                } else if matches.isEmpty && !catalogs.loading {
                    Text("No apps match the current search and category.")
                }
                ForEach(matches, content: appLink)
            }
            if !sources.isEmpty {
                Section {
                    Button("Reload Sources", action: reload).disabled(catalogs.loading)
                    ForEach(sources) { source in
                        if let error = catalogs.failures[source.url] {
                            Text("\(source.name): \(error)").foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Browse")
        .onChange(of: categories) { _, updated in
            if let category, !updated.contains(category) { self.category = nil }
        }
    }

    private func appLink(_ entry: Entry) -> some View {
        NavigationLink {
            AppDetailsView(app: entry.app, sourceURL: entry.source.url)
        } label: {
            CatalogAppRow(app: entry.app, sourceName: entry.source.name)
        }
    }

    private func sortsBefore(_ lhs: Entry, _ rhs: Entry) -> Bool {
        switch sort {
        case .name:
            break
        case .developer:
            let comparison = (lhs.app.developerName ?? "").localizedStandardCompare(rhs.app.developerName ?? "")
            if comparison != .orderedSame { return comparison == .orderedAscending }
        case .latest:
            let first = lhs.app.versions.compactMap(\.date).max() ?? .distantPast
            let second = rhs.app.versions.compactMap(\.date).max() ?? .distantPast
            if first != second { return first > second }
        }
        let comparison = lhs.app.name.localizedStandardCompare(rhs.app.name)
        if comparison != .orderedSame { return comparison == .orderedAscending }
        if lhs.source.url != rhs.source.url { return lhs.source.url.absoluteString < rhs.source.url.absoluteString }
        return lhs.index < rhs.index
    }
}

struct NewsView: View {
    private struct Article: Identifiable {
        let index: Int
        let news: SourceCatalog.NewsItem
        let source: SavedSource
        var id: CatalogEntryID { CatalogEntryID(source: source.url, index: index) }
    }

    @EnvironmentObject private var catalogs: CatalogLibrary
    let sources: [SavedSource]

    private var articles: [Article] {
        sources.flatMap { source in
            (catalogs.loaded[source.url]?.news ?? []).enumerated().map {
                Article(index: $0.offset, news: $0.element, source: source)
            }
        }
        .sorted { ($0.news.date ?? .distantPast) > ($1.news.date ?? .distantPast) }
    }

    var body: some View {
        let articles = articles
        List {
            if catalogs.loading { ProgressView("Loading news") }
            if articles.isEmpty && !catalogs.loading { Text("Your sources have no news yet.") }
            ForEach(articles) { article in
                NavigationLink {
                    articleDetails(article)
                } label: {
                    VStack(alignment: .leading) {
                        Text(article.news.title)
                        Text(article.source.name).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("News")
    }

    private func articleDetails(_ article: Article) -> some View {
        List {
            if let image = article.news.imageURL, image.scheme?.lowercased() == "https" {
                AsyncImage(url: image) { $0.resizable().scaledToFit() } placeholder: { Color.clear }
                    .frame(height: 270)
            }
            Text(article.source.name).foregroundStyle(.secondary)
            if let date = article.news.date { Text(date, style: .date).foregroundStyle(.secondary) }
            if let caption = article.news.caption { Text(caption) }
            if let app = catalogs.loaded[article.source.url]?.apps.first(where: { $0.bundleIdentifier == article.news.appID }) {
                NavigationLink {
                    AppDetailsView(app: app, sourceURL: article.source.url)
                } label: {
                    CatalogAppRow(app: app)
                }
            }
            if let url = article.news.url, url.scheme?.lowercased() == "https" {
                Text(url.absoluteString).font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(article.news.title)
    }
}

struct CatalogAppRow: View {
    let app: SourceCatalog.App
    var sourceName: String? = nil

    var body: some View {
        HStack(spacing: 24) {
            if let icon = app.iconURL, icon.scheme?.lowercased() == "https" {
                AsyncImage(url: icon) { $0.resizable().scaledToFit() } placeholder: { Image(systemName: "app") }
                    .frame(width: 68, height: 68)
                    .clipShape(RoundedRectangle(cornerRadius: 13))
            } else {
                Image(systemName: "app").frame(width: 68, height: 68)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(app.name).font(.headline)
                if let developer = app.developerName { Text(developer).font(.caption).foregroundStyle(.secondary) }
                if let sourceName { Text(sourceName).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .padding(.vertical, 6)
    }
}
