import Foundation
import SwiftUI

@MainActor
final class CatalogLibrary: ObservableObject {
    @Published private(set) var loaded: [URL: SourceCatalog] = [:]
    @Published private(set) var failures: [URL: String] = [:]
    @Published private(set) var loading = false
    private var generation = UUID()

    func reload(_ sources: [SavedSource], ignoringCache: Bool) async {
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
                    do { return (url, .success(try await SourceCatalog.fetch(from: url, ignoringCache: ignoringCache))) }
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

}

private struct CatalogEntryID: Hashable {
    let source: URL
    let bundleIdentifier: String
}

struct BrowseAppRoute: Hashable {
    let bundleIdentifier: String
    var sourceURL: URL? = nil
}

struct BrowseAppDestination: View {
    @EnvironmentObject private var catalogs: CatalogLibrary
    let route: BrowseAppRoute
    let sources: [SavedSource]

    var body: some View {
        let matches = sources.filter { source in
            (route.sourceURL == nil || route.sourceURL == source.url) && app(in: source) != nil
        }
        if catalogs.loading && (route.sourceURL == nil || matches.isEmpty) {
            ProgressView("Looking up app")
        } else if matches.count == 1, let source = matches.first, let app = app(in: source) {
            AppDetailsView(app: app)
        } else if matches.isEmpty && sources.contains(where: {
            (route.sourceURL == nil || route.sourceURL == $0.url) && catalogs.failures[$0.url] != nil
        }) {
            ContentUnavailableView("Could Not Load App", systemImage: "exclamationmark.triangle",
                                   description: Text("Return to Browse to retry the source."))
        } else if matches.isEmpty {
            ContentUnavailableView("App Unavailable", systemImage: "app.dashed",
                                   description: Text("Add an AltStore source that lists this app for Apple TV."))
        } else {
            List(matches) { source in
                NavigationLink(source.name, value: BrowseAppRoute(bundleIdentifier: route.bundleIdentifier, sourceURL: source.url))
            }
            .navigationTitle("Choose a Source")
        }
    }

    private func app(in source: SavedSource) -> SourceCatalog.App? {
        catalogs.loaded[source.url]?.browsableApps.first {
            $0.bundleIdentifier.caseInsensitiveCompare(route.bundleIdentifier) == .orderedSame
        }
    }
}

struct BrowseView: View {
    private enum Sort: String, CaseIterable {
        case name = "Name", developer = "Developer", latest = "Recently Updated"
    }

    private struct Entry: Identifiable {
        let app: SourceCatalog.App
        let source: SavedSource
        var id: CatalogEntryID { CatalogEntryID(source: source.url, bundleIdentifier: app.bundleIdentifier.lowercased()) }
    }

    @EnvironmentObject private var catalogs: CatalogLibrary
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var query: String
    @Binding var category: String?
    @AppStorage("catalogSort") private var sort = Sort.name
    let sources: [SavedSource]
    let reload: () -> Void
    let addSource: () -> Void

    private var entries: [Entry] {
        sources.flatMap { source in
            (catalogs.loaded[source.url]?.browsableApps ?? []).map {
                Entry(app: $0, source: source)
            }
        }
    }

    var body: some View {
        let entries = entries
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let categories = Set(entries.compactMap(\.app.category)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let matches = entries.filter { entry in
            (category == nil || entry.app.category == category) && entry.app.matches(search)
        }.sorted(by: sortsBefore)
        let featured = search.isEmpty && category == nil ? entries.filter { entry in
            catalogs.loaded[entry.source.url]?.featuredApps.contains(entry.app.bundleIdentifier) == true
        } : []
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 34) {
                if sources.isEmpty {
                    ContentUnavailableView {
                        Label("Add a Source", systemImage: "shippingbox")
                    } description: {
                        Text("Add a catalog that publishes apps for Apple TV.")
                    } actions: {
                        Button("Add Source", action: addSource).buttonStyle(.borderedProminent)
                    }
                    .padding(.vertical, 80)
                } else {
                    BrowseControls(query: $query, category: $category, sort: $sort, categories: categories,
                                   loading: catalogs.loading, reload: reload)
                    if catalogs.loading {
                        ProgressView("Loading sources").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let lead = featured.first {
                        VStack(alignment: .leading, spacing: 20) {
                            Text("Featured").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            NavigationLink(value: BrowseAppRoute(bundleIdentifier: lead.app.bundleIdentifier, sourceURL: lead.source.url)) {
                                AppShowcase(app: lead.app, sourceName: lead.source.name, showsLink: true)
                            }
                            .buttonStyle(.card)
                            if featured.count > 1 {
                                LazyVGrid(columns: columns, spacing: 26) {
                                    ForEach(featured.dropFirst(), content: appLink)
                                }
                            }
                        }
                    }
                    if !matches.isEmpty {
                        VStack(alignment: .leading, spacing: 20) {
                            Text(search.isEmpty ? "Apps" : "Search Results").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 26) {
                                ForEach(matches, content: appLink)
                            }
                        }
                    } else if !catalogs.loading {
                        if !search.isEmpty || category != nil {
                            ContentUnavailableView("No Matches", systemImage: "magnifyingglass",
                                                   description: Text("Try a different search or category."))
                        } else if catalogs.failures.isEmpty {
                            ContentUnavailableView("No Apps", systemImage: "square.grid.2x2",
                                                   description: Text("Your sources list no apps for Apple TV."))
                        }
                    }
                    ForEach(sources) { source in
                        if let error = catalogs.failures[source.url] {
                            Label("\(source.name): \(error)", systemImage: "exclamationmark.triangle")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 20)
            .padding(.bottom, 56)
        }
        .navigationTitle("Browse")
        .background(StoreCanvas())
        .tint(StoreColors.accent(for: colorScheme))
        .onChange(of: categories) { _, updated in
            if let category, !updated.contains(category) { self.category = nil }
        }
    }

    private var columns: [GridItem] {
        let count = dynamicTypeSize.isAccessibilitySize ? 2 : 3
        return Array(repeating: GridItem(.flexible(), spacing: 26), count: count)
    }

    private func appLink(_ entry: Entry) -> some View {
        NavigationLink(value: BrowseAppRoute(bundleIdentifier: entry.app.bundleIdentifier, sourceURL: entry.source.url)) {
            CatalogAppTile(app: entry.app, sourceName: entry.source.name)
        }
        .buttonStyle(.card)
    }

    private func sortsBefore(_ lhs: Entry, _ rhs: Entry) -> Bool {
        switch sort {
        case .name:
            break
        case .developer:
            let comparison = (lhs.app.developerName ?? "").localizedStandardCompare(rhs.app.developerName ?? "")
            if comparison != .orderedSame { return comparison == .orderedAscending }
        case .latest:
            let first = lhs.app.tvReleases.compactMap(\.date).max() ?? .distantPast
            let second = rhs.app.tvReleases.compactMap(\.date).max() ?? .distantPast
            if first != second { return first > second }
        }
        let comparison = lhs.app.name.localizedStandardCompare(rhs.app.name)
        if comparison != .orderedSame { return comparison == .orderedAscending }
        if lhs.source.url != rhs.source.url { return lhs.source.url.absoluteString < rhs.source.url.absoluteString }
        return lhs.app.bundleIdentifier.lowercased() < rhs.app.bundleIdentifier.lowercased()
    }

    private struct BrowseControls: View {
        @Binding var query: String
        @Binding var category: String?
        @Binding var sort: Sort
        let categories: [String]
        let loading: Bool
        let reload: () -> Void

        var body: some View {
            HStack(spacing: 22) {
                TextField("Search apps", text: $query)
                    .accessibilityLabel("Search apps across sources")
                    .frame(maxWidth: .infinity)
                if !query.isEmpty {
                    Button("Clear Search", systemImage: "xmark.circle") { query = "" }
                        .labelStyle(.iconOnly)
                }
                Menu {
                    if !categories.isEmpty {
                        Picker("Category", selection: $category) {
                            Text("All Categories").tag(nil as String?)
                            ForEach(categories, id: \.self) { Text($0.capitalized).tag(Optional($0)) }
                        }
                    }
                    Picker("Sort", selection: $sort) {
                        ForEach(Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Button("Reload Sources", systemImage: "arrow.clockwise", action: reload).disabled(loading)
                } label: {
                    Label(category?.capitalized ?? String(localized: "Filters"), systemImage: "line.3.horizontal.decrease")
                }
                .accessibilityLabel("Browse filters and sorting")
                .accessibilityValue(category?.capitalized ?? String(localized: "All Categories"))
            }
        }
    }
}

struct NewsView: View {
    @EnvironmentObject private var catalogs: CatalogLibrary
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let sources: [SavedSource]
    let reload: () -> Void
    let addSource: () -> Void

    var body: some View {
        let state = CatalogNews(sources: sources, catalogs: catalogs.loaded, failures: catalogs.failures, loading: catalogs.loading)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                if !sources.isEmpty {
                    Button("Reload Sources", systemImage: "arrow.clockwise", action: reload)
                        .disabled(state.isLoading)
                }
                if sources.isEmpty {
                    ContentUnavailableView {
                        Label("Add a Source", systemImage: "newspaper")
                    } description: {
                        Text("Add a source that publishes news for Apple TV.")
                    } actions: {
                        Button("Add Source", action: addSource).buttonStyle(.borderedProminent)
                    }
                } else if state.isLoading {
                    ProgressView("Loading news")
                } else if state.showsEmptyState {
                    ContentUnavailableView("No Apple TV News", systemImage: "newspaper",
                                           description: Text("Your sources have no announcements for Apple TV."))
                        .padding(.vertical, 60)
                }
                if !state.failedSources.isEmpty || !state.sourcesWithInvalidNews.isEmpty {
                    ForEach(state.failedSources) { source in
                        if let error = catalogs.failures[source.url] {
                            Label("\(source.name): \(error)", systemImage: "exclamationmark.triangle")
                        }
                    }
                    ForEach(state.sourcesWithInvalidNews) { source in
                        Label("\(source.name) returned unreadable news.", systemImage: "exclamationmark.triangle")
                    }
                }
                let columns = Array(repeating: GridItem(.flexible(), spacing: 26), count: dynamicTypeSize.isAccessibilitySize ? 1 : 2)
                LazyVGrid(columns: columns, alignment: .leading, spacing: 26) {
                    ForEach(state.articles) { article in
                        NavigationLink {
                            articleDetails(article)
                        } label: {
                            NewsTile(news: article.news, sourceName: article.source.name)
                        }
                        .buttonStyle(.card)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 20)
            .padding(.bottom, 56)
        }
        .navigationTitle("News")
        .background(StoreCanvas())
    }

    private func articleDetails(_ article: CatalogNews.Article) -> some View {
        List {
            if let image = article.news.imageURL, image.scheme?.lowercased() == "https" {
                CatalogScreenshot(url: image).frame(height: 270)
            }
            Text(article.source.name).foregroundStyle(.secondary)
            if let date = article.news.date { Text(date, style: .date).foregroundStyle(.secondary) }
            if let caption = article.news.caption { Text(caption) }
            if let appID = article.news.appID, let app = catalogs.loaded[article.source.url]?.tvApp(withIdentifier: appID) {
                NavigationLink {
                    AppDetailsView(app: app)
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

enum StoreColors {
    static func accent(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.59, green: 0.92, blue: 0.83) : Color(red: 0.02, green: 0.32, blue: 0.30)
    }

    static func panel(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.10, green: 0.16, blue: 0.17) : Color(red: 0.96, green: 0.98, blue: 0.97)
    }

    static func title(for scheme: ColorScheme) -> Color {
        scheme == .dark ? .white : Color(red: 0.06, green: 0.13, blue: 0.14)
    }

    static func metadata(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.72, green: 0.82, blue: 0.82) : Color(red: 0.24, green: 0.37, blue: 0.38)
    }
}

private struct StoreFocusOutline: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isFocused) private var focused

    var body: some View {
        RoundedRectangle(cornerRadius: 20)
            .strokeBorder(focused ? StoreColors.accent(for: colorScheme) : .clear, lineWidth: 4)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct StoreCanvas: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        RadialGradient(
            colors: dark ? [Color(red: 0.08, green: 0.18, blue: 0.19), Color(red: 0.035, green: 0.065, blue: 0.075)] :
                [Color(red: 0.84, green: 0.92, blue: 0.89), Color(red: 0.94, green: 0.96, blue: 0.95)],
            center: .topLeading, startRadius: 24, endRadius: 1300
        )
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

struct CatalogIcon: View {
    @Environment(\.colorScheme) private var colorScheme
    let url: URL?
    var size: CGFloat = 68

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.20)
                .fill(StoreColors.accent(for: colorScheme).opacity(0.13))
            if let url, url.scheme?.lowercased() == "https" {
                AsyncImage(url: url) { phase in
                    if let image = phase.image { image.resizable().scaledToFit() }
                    else { fallback }
                }
            } else {
                fallback
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.20))
        .accessibilityHidden(true)
    }

    private var fallback: some View {
        Image(systemName: "app.fill")
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(StoreColors.accent(for: colorScheme))
    }
}

struct CatalogScreenshot: View {
    @Environment(\.colorScheme) private var colorScheme
    let url: URL

    var body: some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case .empty:
                ProgressView()
            case .success(let image):
                image.resizable().scaledToFit()
            default:
                Image(systemName: "photo").foregroundStyle(.secondary).accessibilityLabel("Image unavailable")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(StoreColors.panel(for: colorScheme))
    }
}

struct AppShowcase: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let app: SourceCatalog.App
    var sourceName: String? = nil
    var showsLink = false

    var body: some View {
        let stacked = dynamicTypeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 28)) : AnyLayout(HStackLayout(spacing: 50))
        layout {
            VStack(alignment: .leading, spacing: 12) {
                Text(app.name).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                if let developer = app.developerName {
                    Text(developer).font(.title3).foregroundStyle(.white.opacity(0.82))
                }
                if let subtitle = app.subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.body).foregroundStyle(.white.opacity(0.82)).lineLimit(3)
                }
                if let sourceName {
                    Text(sourceName).font(.caption).foregroundStyle(.white.opacity(0.78))
                }
                if showsLink {
                    Label("View App", systemImage: "arrow.right")
                        .font(.headline)
                        .foregroundStyle(StoreColors.accent(for: .dark))
                        .padding(.top, 12)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            AppShowcaseArtwork(app: app, height: stacked ? 180 : 280)
                .frame(maxWidth: stacked ? .infinity : 700)
        }
        .padding(38)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.white)
        .background {
            LinearGradient(colors: [Color(red: 0.045, green: 0.13, blue: 0.14), Color(red: 0.11, green: 0.26, blue: 0.25)],
                           startPoint: .leading, endPoint: .trailing)
        }
        .overlay { if showsLink { StoreFocusOutline() } }
        .environment(\.colorScheme, .dark)
    }
}

private struct AppShowcaseArtwork: View {
    let app: SourceCatalog.App
    let height: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22).fill(.black.opacity(0.24))
            if let screenshot = app.screenshots.first(where: { $0.scheme?.lowercased() == "https" }) {
                AsyncImage(url: screenshot) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFit().padding(12)
                    } else {
                        CatalogIcon(url: app.iconURL, size: 140)
                    }
                }
            } else {
                CatalogIcon(url: app.iconURL, size: 156)
            }
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .accessibilityHidden(true)
    }
}

private struct CatalogAppTile: View {
    @Environment(\.colorScheme) private var colorScheme
    let app: SourceCatalog.App
    let sourceName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            CatalogIcon(url: app.iconURL, size: 96)
            VStack(alignment: .leading, spacing: 6) {
                Text(app.name).font(.title3.bold()).foregroundStyle(StoreColors.title(for: colorScheme)).lineLimit(2)
                Text(app.developerName ?? sourceName).font(.callout).foregroundStyle(StoreColors.metadata(for: colorScheme)).lineLimit(1)
                if app.developerName != nil {
                    Text(sourceName).font(.caption).foregroundStyle(StoreColors.metadata(for: colorScheme)).lineLimit(1)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, minHeight: 216, alignment: .topLeading)
        .background(StoreColors.panel(for: colorScheme))
        .overlay { StoreFocusOutline() }
    }
}

private struct NewsTile: View {
    @Environment(\.colorScheme) private var colorScheme
    let news: SourceCatalog.NewsItem
    let sourceName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let url = news.imageURL, url.scheme?.lowercased() == "https" {
                Color.clear.aspectRatio(2.5, contentMode: .fit)
                    .overlay {
                        AsyncImage(url: url) { phase in
                            if let image = phase.image { image.resizable().scaledToFill() }
                            else { StoreColors.accent(for: colorScheme).opacity(0.13) }
                        }
                    }
                    .clipped()
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(news.title).font(.title3.bold()).foregroundStyle(StoreColors.title(for: colorScheme)).lineLimit(3)
                Text(sourceName).font(.callout).foregroundStyle(StoreColors.metadata(for: colorScheme))
                if let date = news.date { Text(date, style: .date).font(.caption).foregroundStyle(StoreColors.metadata(for: colorScheme)) }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(StoreColors.panel(for: colorScheme))
        .overlay { StoreFocusOutline() }
    }
}

struct CatalogAppRow: View {
    let app: SourceCatalog.App
    var sourceName: String? = nil

    var body: some View {
        HStack(spacing: 24) {
            CatalogIcon(url: app.iconURL)
            VStack(alignment: .leading, spacing: 6) {
                Text(app.name).font(.headline)
                if let developer = app.developerName { Text(developer).font(.caption).foregroundStyle(.secondary) }
                if let sourceName { Text(sourceName).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .padding(.vertical, 6)
    }
}
