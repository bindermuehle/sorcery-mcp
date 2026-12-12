// Does the collection have enough of a card? Same rules as sorcery-mcp: all layers count
// (owned, ordered, promised, ...), as deck_delta does by default.

import Foundation

struct ListNeed: Equatable {
    let list: String
    let kind: String
    let need: Int
}

/// Copies allowed in a constructed deck, as db::copy_limit in Rust: one Avatar whatever its
/// rarity; no limit for cards without rarity (tokens).
func copyLimit(type: String, rarity: String) -> Int? {
    if type.lowercased() == "avatar" { return 1 }
    switch rarity.lowercased() {
    case "ordinary": return 4
    case "exceptional": return 3
    case "elite": return 2
    case "unique": return 1
    default: return nil
    }
}

struct CardStatus {
    let card: String
    /// (layer, copies)
    let holdings: [(String, Int)]
    let limit: Int?
    let needs: [ListNeed]
    let price: (eur: Double, set: String)?

    var total: Int { holdings.reduce(0) { $0 + $1.1 } }

    /// Lists still short of this card: (list, kind, copies missing).
    var missing: [(list: String, kind: String, count: Int)] {
        needs.compactMap { n in n.need > total ? (n.list, n.kind, n.need - total) : nil }
    }

    enum Verdict: Equatable {
        /// A list still needs copies: the most any single list misses, and which list that is.
        case needed(count: Int, list: String)
        /// As many as a deck may hold.
        case playset
        case have(Int)
        case none
    }

    var verdict: Verdict {
        if let worst = missing.max(by: { $0.count < $1.count }) { return .needed(count: worst.count, list: worst.list) }
        if let limit, total >= limit { return .playset }
        return total > 0 ? .have(total) : .none
    }

    /// One line for the screen.
    var headline: String {
        switch verdict {
        case .needed(let n, let list): return "Need \(n) more for \(list)"
        case .playset: return "Enough: you have \(total), a deck takes \(limit ?? total)"
        case .have(let n): return limit.map { "You have \(n) of \(max($0, n))" } ?? "You have \(n)"
        case .none: return "You don't have this card"
        }
    }
}
