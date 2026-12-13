// Where the scanned cards' collection lives:
// - sorcery-mcp: the SQLite database (on the Mac) or its iCloud Drive copy (on the iPhone)
// - sorcery-db: through its existing API, CSV export and booking per printing (SorceryDB.swift)
// - web: any collection app offering the small JSON interface in scanner/COLLECTIONS.md
// More kinds get a case in CollectionKind and a type conforming to CardCollection.

import Foundation

enum CollectionKind: String, Codable, CaseIterable, Identifiable {
    case sorceryMCP = "sorcery-mcp"
    case sorceryDB = "sorcery-db"
    case web

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sorceryMCP: return "sorcery-mcp"
        case .sorceryDB: return "sorcery-db"
        case .web: return "Web service"
        }
    }
}

/// The chosen collection, kept in the app's settings.
struct CollectionConfig: Codable, Equatable {
    var kind: CollectionKind = .sorceryMCP
    /// Base URL of a web collection, e.g. http://10.8.0.1:5180/api/collection
    var webURL: String = ""
    /// sorcery-db's address, without a path.
    var sorceryDBURL: String = "http://10.8.0.1:5180"

    static let defaultsKey = "collectionConfig"

    init(kind: CollectionKind = .sorceryMCP, webURL: String = "", sorceryDBURL: String = "http://10.8.0.1:5180") {
        self.kind = kind
        self.webURL = webURL
        self.sorceryDBURL = sorceryDBURL
    }

    /// Settings saved by another version may lack fields or name a kind this one doesn't have:
    /// those get their defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CollectionConfig()
        kind = (try? c.decodeIfPresent(CollectionKind.self, forKey: .kind)) ?? d.kind
        webURL = try c.decodeIfPresent(String.self, forKey: .webURL) ?? d.webURL
        sorceryDBURL = try c.decodeIfPresent(String.self, forKey: .sorceryDBURL) ?? d.sorceryDBURL
    }

    static func load(_ defaults: UserDefaults = .standard) -> CollectionConfig {
        guard let data = defaults.data(forKey: defaultsKey),
              let config = try? JSONDecoder().decode(CollectionConfig.self, from: data)
        else { return CollectionConfig() }
        return config
    }

    func save(_ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    /// The web URL, if it is a usable http(s) URL.
    var webBase: URL? { Self.httpURL(webURL) }
    var sorceryDBBase: URL? { Self.httpURL(sorceryDBURL) }

    /// The URL the chosen kind needs is set and usable.
    var isComplete: Bool {
        switch kind {
        case .sorceryMCP: return true
        case .sorceryDB: return sorceryDBBase != nil
        case .web: return webBase != nil
        }
    }

    private static func httpURL(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil
        else { return nil }
        return url
    }

    /// The collection for a web kind; nil for sorcery-mcp, which each app sets up itself.
    func remoteCollection() -> CardCollection? {
        switch kind {
        case .sorceryMCP: return nil
        case .sorceryDB:
            guard let base = sorceryDBBase, let cards = try? CardDatabase.load() else { return nil }
            return SorceryDBCollection(base: base, cards: cards)
        case .web: return webBase.map { WebCollection(base: $0) }
        }
    }
}

/// A collection the scanner can ask about cards and add scanned cards to.
protocol CardCollection: AnyObject {
    /// Shown in the apps, e.g. "sorcery-mcp" or "10.8.0.1".
    var title: String { get }
    func layers() async throws -> [String]
    /// nil: the collection doesn't know the card.
    func status(_ card: String) async throws -> CardStatus?
    /// Adds the cards; returns a message for the screen.
    func add(_ cards: [ScannedCard], layer: String) async throws -> String
    /// Loads the collection again where it is kept locally (sorcery-db's export).
    func refresh() async throws
    /// When the local copy was loaded; nil when the collection is asked live.
    var asOf: Date? { get }
    /// For collections with a trade list: of `scanned` new copies of the card in this finish,
    /// how many the collection will put onto it when they are added. Answers at once from the
    /// local copy, so the apps can say for every scan which pile the card goes to.
    /// nil: no trade list, the card is unknown or there is no local copy yet.
    func tradeCopies(_ card: String, foil: Bool, scanned: Int) -> Int?
}

extension CardCollection {
    func refresh() async throws {}
    var asOf: Date? { nil }
    func tradeCopies(_ card: String, foil: Bool, scanned: Int) -> Int? { nil }

    /// Whether the `copy`-th scanned copy (1, 2, …) of the card in this finish goes onto the
    /// trade list; nil without a trade list. The trade list takes the last copies.
    func isTrade(_ card: String, foil: Bool, copy: Int) -> Bool? {
        guard copy > 0, let upTo = tradeCopies(card, foil: foil, scanned: copy),
              let before = tradeCopies(card, foil: foil, scanned: copy - 1) else { return nil }
        return upTo > before
    }
}

// MARK: - web

/// The JSON of `GET status`. Field names are the interface: see scanner/COLLECTIONS.md.
struct WebStatus: Codable, Equatable {
    struct Holding: Codable, Equatable { let layer: String; let qty: Int }
    struct Need: Codable, Equatable { let list: String; let kind: String; let need: Int }
    struct Price: Codable, Equatable { let eur: Double; let set: String? }

    let card: String
    let holdings: [Holding]
    let limit: Int?
    let needs: [Need]?
    let price: Price?

    var cardStatus: CardStatus {
        CardStatus(
            card: card,
            holdings: holdings.map { ($0.layer, $0.qty) },
            limit: limit,
            needs: (needs ?? []).map { ListNeed(list: $0.list, kind: $0.kind, need: $0.need) },
            price: price.map { ($0.eur, $0.set ?? "") }
        )
    }
}

struct WebAddRequest: Codable, Equatable {
    struct Card: Codable, Equatable {
        let card: String
        let qty: Int
        /// Only sent for foil copies; optional in the interface.
        var foil: Bool? = nil
    }
    let layer: String
    let cards: [Card]
}

struct WebAddResponse: Codable {
    let added: Int
    let message: String?
}

final class WebCollection: CardCollection {
    let base: URL
    private let session: URLSession

    init(base: URL, session: URLSession? = nil) {
        self.base = base
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            // The service is usually behind a VPN: fail fast when it isn't reachable.
            config.timeoutIntervalForRequest = 6
            self.session = URLSession(configuration: config)
        }
    }

    var title: String { base.host ?? base.absoluteString }

    private func endpoint(_ name: String, query: [URLQueryItem] = []) -> URL {
        var c = URLComponents(url: base.appendingPathComponent(name), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { c.queryItems = query }
        return c.url!
    }

    private func fetch(_ request: URLRequest) async throws -> (Data, Int) {
        do {
            let (data, response) = try await session.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            throw StoreError(description: "\(title) not reachable (VPN on?): \(error.localizedDescription)")
        }
    }

    private func check(_ code: Int, _ data: Data) throws {
        guard (200..<300).contains(code) else {
            let body = String(data: data.prefix(200), encoding: .utf8) ?? ""
            throw StoreError(description: "\(title) answered \(code): \(body)")
        }
    }

    func layers() async throws -> [String] {
        let (data, code) = try await fetch(URLRequest(url: endpoint("layers")))
        try check(code, data)
        return try JSONDecoder().decode([String].self, from: data)
    }

    func status(_ card: String) async throws -> CardStatus? {
        let (data, code) = try await fetch(URLRequest(url: endpoint("status", query: [URLQueryItem(name: "card", value: card)])))
        if code == 404 { return nil }
        try check(code, data)
        return try JSONDecoder().decode(WebStatus.self, from: data).cardStatus
    }

    func add(_ cards: [ScannedCard], layer: String) async throws -> String {
        var request = URLRequest(url: endpoint("add"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(WebAddRequest(layer: layer, cards: cards.map {
            .init(card: $0.card, qty: $0.qty, foil: $0.foil ? true : nil)
        }))
        let (data, code) = try await fetch(request)
        try check(code, data)
        let answer = try JSONDecoder().decode(WebAddResponse.self, from: data)
        return answer.message ?? "Added \(answer.added) cards to \(layer) in \(title)."
    }
}

// MARK: - sorcery-mcp on the Mac

#if os(macOS)
/// The sorcery-mcp database itself: read and written directly.
final class LibraryCollection: CardCollection {
    let store: Store

    init(store: Store) { self.store = store }

    var title: String { "sorcery-mcp" }

    func layers() async throws -> [String] { try store.layers() }

    func status(_ card: String) async throws -> CardStatus? {
        try store.cardInfo(card) == nil && store.holdings(card).isEmpty ? nil : store.status(card)
    }

    /// sorcery-mcp has no finishes: foil copies count as copies of the card.
    func add(_ cards: [ScannedCard], layer: String) async throws -> String {
        try store.addAll(cards.map { ($0.card, $0.qty) }, layer: layer)
        var message = "Added \(cards.reduce(0) { $0 + $1.qty }) cards to \(layer)."
        // The iPhone app reads this copy. A failure doesn't undo the adding.
        if let copy = defaultExportPath() {
            do { try store.exportSnapshot(to: copy) } catch { message += " Copy for the iPhone not written: \(error)" }
        }
        return message
    }
}
#endif
