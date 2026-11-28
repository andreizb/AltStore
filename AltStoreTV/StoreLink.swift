import Foundation

enum StoreLink: Equatable {
    case source(URL)
    case install(URL)
    case search(String)
    case app(String)

    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), ["altstore", "altstore-classic"].contains(scheme),
              let action = components.host?.lowercased(),
              components.path.isEmpty || components.path == "/",
              components.user == nil, components.password == nil, components.port == nil else { return nil }

        let key: String
        switch action {
        case "source", "install": key = "url"
        case "search": key = "q"
        case "viewapp": key = "bundleid"
        default: return nil
        }

        let values = components.percentEncodedQueryItems?.filter { $0.name.lowercased() == key } ?? []
        guard values.count == 1, let encoded = values[0].value else { return nil }
        let value = action == "search" ? encoded.replacingOccurrences(of: "+", with: " ") : encoded
        guard let input = value.removingPercentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines),
              !input.isEmpty else { return nil }

        switch action {
        case "source", "install":
            guard URLComponents(string: input)?.scheme?.lowercased() == "https",
                  let address = SourceCatalog.url(from: input) else { return nil }
            self = action == "source" ? .source(address) : .install(address)
        case "search":
            self = .search(input)
        case "viewapp":
            self = .app(input)
        default:
            return nil
        }
    }
}
