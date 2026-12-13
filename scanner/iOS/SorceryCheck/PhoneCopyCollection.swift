// sorcery-mcp as seen from the phone: its database copy from iCloud Drive, read-only. Cards
// can't be written there; adding hands them to `send`, which puts them in the Inbox.

import Foundation

final class PhoneCopyCollection: CardCollection {
    let store: Store
    private let send: ([ScannedCard], String) throws -> String

    init(store: Store, send: @escaping ([ScannedCard], String) throws -> String) {
        self.store = store
        self.send = send
    }

    var title: String { "sorcery-mcp" }

    func layers() async throws -> [String] { try store.layers() }

    /// The lists waiting in the Inbox (`Inbox.waitingCards`): card -> layer -> copies. Locked:
    /// the list asks for statuses from several threads.
    var waiting: [String: [String: Int]] {
        get { lock.withLock { _waiting } }
        set { lock.withLock { _waiting = newValue } }
    }
    private var _waiting: [String: [String: Int]] = [:]
    private let lock = NSLock()

    /// The copy's holdings plus the lists still waiting in the Inbox, in the layers they were
    /// sent for.
    func status(_ card: String) async throws -> CardStatus? {
        let s = try store.status(card)
        guard let extra = waiting[card.lowercased()] else { return s }
        var holdings = s.holdings
        for (layer, n) in extra.sorted(by: { $0.key < $1.key }) {
            if let i = holdings.firstIndex(where: { $0.0.lowercased() == layer }) {
                holdings[i].1 += n
            } else {
                holdings.append((layer, n))
            }
        }
        return CardStatus(card: s.card, holdings: holdings, limit: s.limit, needs: s.needs, price: s.price)
    }

    func add(_ cards: [ScannedCard], layer: String) async throws -> String { try send(cards, layer) }
}
