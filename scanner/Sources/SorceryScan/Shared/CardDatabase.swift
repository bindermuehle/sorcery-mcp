// The official card database (api.sorcerytcg.com), compact: every card with its official slug,
// type, category, rarity and printings. `sorcery-scan fetch` writes it, `sorcery-scan index`
// ships it in scanner/index/cards.json next to the fingerprints.

import Foundation

struct PrintingInfo: Codable, Equatable {
    /// Official printing slug, e.g. "002-blink-b-s"; also the reference image's name.
    let slug: String
    /// Set code, e.g. "002".
    let set: String
    let setName: String
    /// Standard, Foil, Rainbow
    let finish: String
    /// Booster, PreconstructedDeck, BoxTopper, …
    let product: String
}

struct CardInfo: Codable, Equatable {
    /// Official card slug, e.g. "blink".
    let slug: String
    let name: String
    /// Minion, Magic, Aura, Artifact, Site, Avatar
    let type: String
    /// Spell, Site, Avatar, Token
    let category: String
    let rarity: String?
    /// Ordered by set code, then slug.
    let printings: [PrintingInfo]

    /// Copies allowed in a deck, as copyLimit; tokens have none.
    var limit: Int? {
        category == "Token" ? nil : copyLimit(type: category == "Avatar" ? "Avatar" : type, rarity: rarity ?? "")
    }

    /// Copies per finish sorcery-db keeps before further ones go onto its trade list, as its
    /// `behalten`: tokens never go there, an Avatar after 1, else by rarity and 4 without one.
    /// Differs from `limit` for cards without rarity. nil: no limit.
    var tradeKeep: Int? {
        if category == "Token" { return nil }
        if category == "Avatar" { return 1 }
        return ["Ordinary": 4, "Exceptional": 3, "Elite": 2, "Unique": 1][rarity ?? ""] ?? 4
    }

    /// The printing a collection books when only the card is known: the newest booster printing
    /// in the finish (the last one by set code), as sorcery-db's quick entry does without a set.
    func defaultPrinting(foil: Bool) -> PrintingInfo? {
        let finish = printings.filter { $0.finish == (foil ? "Foil" : "Standard") }
        let pool = finish.isEmpty ? printings : finish
        let booster = pool.filter { $0.product == "Booster" }
        return (booster.isEmpty ? pool : booster).last
    }
}

final class CardDatabase {
    let cards: [CardInfo]
    private let byName: [String: CardInfo]
    private let byPrinting: [String: CardInfo]

    init(cards: [CardInfo]) {
        self.cards = cards
        byName = Dictionary(cards.map { (normalizeName($0.name), $0) }, uniquingKeysWith: { a, _ in a })
        byPrinting = Dictionary(cards.flatMap { c in c.printings.map { ($0.slug, c) } }, uniquingKeysWith: { a, _ in a })
    }

    func card(named name: String) -> CardInfo? { byName[normalizeName(name)] }
    func card(printing slug: String) -> CardInfo? { byPrinting[slug] }

    static var fileName: String { "cards.json" }

    /// The one written by `sorcery-scan fetch` on this Mac if there is one, else the one shipped
    /// in the app.
    static func load() throws -> CardDatabase {
        var places = [dataDirectory().appendingPathComponent(fileName)]
        if let shipped = Bundle.main.url(forResource: "cards", withExtension: "json") { places.append(shipped) }
        for url in places {
            guard let data = try? Data(contentsOf: url) else { continue }
            return CardDatabase(cards: try JSONDecoder().decode([CardInfo].self, from: data))
        }
        throw StoreError(description: "no card database. Run: sorcery-scan fetch")
    }

    func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(cards).write(to: url)
    }

    /// From the card API's JSON (an array of cards with `engine` and `printings`).
    static func fromAPI(_ json: [[String: Any]]) -> CardDatabase {
        let cards: [CardInfo] = json.compactMap { c in
            guard let slug = c["slug"] as? String, let name = c["name"] as? String else { return nil }
            let e = c["engine"] as? [String: Any] ?? [:]
            let printings: [PrintingInfo] = (c["printings"] as? [[String: Any]] ?? []).compactMap { p in
                guard let ps = p["slug"] as? String, isSafeSlug(ps) else { return nil }
                let set = p["set"] as? [String: Any] ?? [:]
                let meta = p["meta"] as? [String: Any] ?? [:]
                return PrintingInfo(
                    slug: ps,
                    set: set["code"] as? String ?? "",
                    setName: set["name"] as? String ?? "",
                    finish: meta["finish"] as? String ?? "",
                    product: meta["product"] as? String ?? ""
                )
            }
            return CardInfo(
                slug: slug,
                name: name,
                type: e["type"] as? String ?? "",
                category: e["category"] as? String ?? "",
                rarity: e["rarity"] as? String,
                printings: printings.sorted { ($0.set, $0.slug) < ($1.set, $1.slug) }
            )
        }
        return CardDatabase(cards: cards.sorted { $0.name < $1.name })
    }
}
