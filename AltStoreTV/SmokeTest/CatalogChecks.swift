import Foundation

@main
struct CatalogChecks {
    static func main() throws {
        try checkReleases()
        try checkRecommendations()
        try checkNews()
        if CommandLine.arguments.count == 2 { try inspectFeed(at: CommandLine.arguments[1]) }
        checkClassicLinks()
        print("Passed Classic catalog, recommendations and link checks.")
    }

    private static func checkReleases() throws {
        let data = Data(#"""
        {
          "name": "Test Catalog",
          "featuredApps": ["example.player"],
          "news": [{"title": "Player Update", "date": "2026-11-28T12:00:00.123Z", "appID": "example.player"}],
          "apps": [
            {"name": "Écran", "bundleIdentifier": "example.player", "developerName": "Libre Studio",
             "versions": [
               {"version": "2", "minOSVersion": "26.2", "downloadURL": "https://catalog.example/player2.ipa"},
               {"version": "1", "minOSVersion": "18.2.1", "maxOSVersion": "26.1.1", "downloadURL": "https://catalog.example/player1.ipa"}
             ]},
            {"name": "Legacy", "bundleIdentifier": "example.legacy", "version": "1.2",
             "minOSVersion": "17", "downloadURL": "https://catalog.example/legacy.ipa"}
          ]
        }
        """#.utf8)
        let catalog = try JSONDecoder().decode(SourceCatalog.self, from: data)
        let player = catalog.apps[0]
        let latest = player.versions[0]
        let older = player.versions[1]
        precondition(player.matches("ecran studio") && !player.matches("different app"))
        precondition(catalog.featuredApps == [player.bundleIdentifier])
        precondition(catalog.news.first?.appID == player.bundleIdentifier && catalog.news.first?.date != nil)
        precondition(!latest.supports(tvOS(26, 1)) && latest.supports(tvOS(26, 2)))
        precondition(!older.supports(tvOS(18, 2)) && older.supports(tvOS(18, 2, 1)))
        precondition(older.supports(tvOS(26, 1, 1)) && !older.supports(tvOS(26, 1, 2)))
        precondition(latest.isNewer(than: older))
        let legacy = catalog.apps[1].versions[0]
        precondition(legacy.version == "1.2" && legacy.supports(tvOS(17)) && !legacy.supports(tvOS(16)))

        let stored = try PropertyListEncoder().encode(older)
        let roundTrip = try PropertyListDecoder().decode(SourceCatalog.Version.self, from: stored)
        precondition(roundTrip == older)
        let original = try PropertyListSerialization.data(fromPropertyList: ["version": "1"], format: .binary, options: 0)
        let restored = try PropertyListDecoder().decode(SourceCatalog.Version.self, from: original)
        precondition(restored.supports(tvOS(17)), "Versions saved before this port had no OS bounds.")
    }

    private static func checkRecommendations() throws {
        let data = Data(#"""
        {
          "version": 1,
          "trusted": [
            {"identifier": "recommended", "sourceURL": "https://CATALOG.example:443/source.json#section"},
            {"identifier": "duplicate", "sourceURL": "https://catalog.example/source.json"},
            {"identifier": "unavailable"},
            {"identifier": "blockedByID", "sourceURL": "https://first.example/source.json"},
            {"identifier": "blockedByURL", "sourceURL": "https://second.example/Source.json"},
            {"identifier": "insecure", "sourceURL": "http://other.example/source.json"}
          ],
          "blocked": [
            {"identifier": "blockedbyid"},
            {"identifier": "differentID", "sourceURL": "https://second.example/source.json"}
          ]
        }
        """#.utf8)
        let directory = try JSONDecoder().decode(SourceDirectory.self, from: data)
        precondition(directory.recommendations.map(\.identifier) == ["recommended"])
        precondition(directory.recommendations.map { $0.url.absoluteString } == ["https://catalog.example/source.json"])
    }

    private static func checkNews() throws {
        let url = URL(fileURLWithPath: "AltStoreTV/SmokeTest/Fixtures/News.json")
        let catalog = try JSONDecoder().decode(SourceCatalog.self, from: Data(contentsOf: url))
        precondition(catalog.news.count == 7 && catalog.hasInvalidNews, "One malformed article must not erase its siblings.")
        precondition(catalog.tvNews.map(\.identifier) == ["tv-announcement", "tv-demo"])
        precondition(catalog.tvNews.allSatisfy { $0.date != nil }, "Classic timestamp and date-only articles remain ordered.")
        precondition(catalog.tvNews[0].title == "Apple TV Announcement" && catalog.tvNews[0].caption != nil)
        precondition(catalog.browsableApps.map(\.bundleIdentifier) == ["example.demo", "example.legacy"])
        precondition(catalog.apps.first?.tvReleases.map(\.version) == ["1.0"])
        precondition(catalog.tvApp(withIdentifier: "EXAMPLE.DEMO") != nil)
        precondition(catalog.tvApp(withIdentifier: "example.legacy") == nil)

        let source = SavedSource(name: "Fixture", url: URL(string: "https://catalog.example/source.json")!)
        let other = SavedSource(name: "Other", url: URL(string: "https://other.example/source.json")!)
        let loading = CatalogNews(sources: [source], catalogs: [:], failures: [:], loading: false)
        precondition(loading.isLoading && !loading.showsEmptyState)
        let result = CatalogNews(sources: [source], catalogs: [source.url: catalog, other.url: catalog],
                                 failures: [source.url: "Reload failed"], loading: false)
        precondition(result.articles.map(\.news.identifier) == ["tv-announcement", "tv-demo"])
        precondition(result.articles.allSatisfy { $0.id.sourceURL == source.url })
        precondition(result.failedSources.map(\.url) == [source.url])
        precondition(result.sourcesWithInvalidNews.map(\.url) == [source.url])
        precondition(!result.showsEmptyState)

        let empty = try JSONDecoder().decode(SourceCatalog.self, from: Data(#"{"name":"Empty","apps":[],"news":[]}"#.utf8))
        let emptyState = CatalogNews(sources: [source], catalogs: [source.url: empty], failures: [:], loading: false)
        precondition(emptyState.showsEmptyState && empty.tvNews.isEmpty && !empty.hasInvalidNews)

        let malformed = try JSONDecoder().decode(SourceCatalog.self, from: Data(#"{"name":"Malformed","news":"not a list"}"#.utf8))
        let malformedState = CatalogNews(sources: [source], catalogs: [source.url: malformed], failures: [:], loading: false)
        precondition(!malformedState.showsEmptyState && malformedState.sourcesWithInvalidNews.count == 1)
        let failed = CatalogNews(sources: [source], catalogs: [:], failures: [source.url: "Network failure"], loading: false)
        precondition(!failed.showsEmptyState && !failed.isLoading && failed.failedSources.count == 1)
    }

    private static func inspectFeed(at path: String) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let catalog = try JSONDecoder().decode(SourceCatalog.self, from: data)
        print("Public feed: \(catalog.apps.count) apps, \(catalog.news.count) decoded articles, \(catalog.tvNews.count) tvOS articles.")
    }

    private static func checkClassicLinks() {
        let source = URL(string: "https://catalog.example/source.json?channel=tv&lang=en")!
        precondition(link("altstore://source?url=https%3A%2F%2Fcatalog.example%2Fsource.json%3Fchannel%3Dtv%26lang%3Den") == .source(source))
        precondition(link("altstore-classic://install?URL=https%3A%2F%2Fcatalog.example%2Fplayer.ipa") == nil)
        precondition(link("altstore://search?q=Apple+TV%2B") == .search("Apple TV+"))
        precondition(link("altstore://viewapp?bundleID=example.player") == .app("example.player"))
        precondition(link("altstore://search?q=First&q=Second") == nil)
        precondition(link("altstore://install?url=file%3A%2F%2F%2FApp.ipa") == nil)
        precondition(link("altstore://source?url=https%3A%2F%2Fuser%40catalog.example") == nil)
    }

    private static func tvOS(_ major: Int, _ minor: Int = 0, _ patch: Int = 0) -> OperatingSystemVersion {
        OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch)
    }

    private static func link(_ address: String) -> StoreLink? {
        URL(string: address).flatMap(StoreLink.init(url:))
    }
}
