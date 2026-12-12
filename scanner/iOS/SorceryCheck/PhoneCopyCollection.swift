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

    func status(_ card: String) async throws -> CardStatus? { try store.status(card) }

    func add(_ cards: [ScannedCard], layer: String) async throws -> String { try send(cards, layer) }
}
