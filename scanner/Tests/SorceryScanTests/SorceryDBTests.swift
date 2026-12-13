@testable import SorceryScan
import XCTest

/// A few cards in the shape of the official API (api.sorcerytcg.com/api/cards).
let sampleAPI: [[String: Any]] = [
    ["slug": "blink", "name": "Blink", "engine": ["type": "Magic", "category": "Spell", "rarity": "Ordinary"],
     "printings": [
        ["slug": "002-blink-b-s", "set": ["code": "002", "name": "Beta"], "meta": ["finish": "Standard", "product": "Booster"]],
        ["slug": "001-blink-b-s", "set": ["code": "001", "name": "Alpha"], "meta": ["finish": "Standard", "product": "Booster"]],
        ["slug": "002-blink-b-f", "set": ["code": "002", "name": "Beta"], "meta": ["finish": "Foil", "product": "Booster"]],
        ["slug": "999-blink-p-s", "set": ["code": "999", "name": "Promo"], "meta": ["finish": "Standard", "product": "OrganizedPlay"]],
     ]],
    ["slug": "archimago", "name": "Archimago", "engine": ["type": "Avatar", "category": "Avatar", "rarity": NSNull()],
     "printings": [["slug": "004-archimago-b-s", "set": ["code": "004", "name": "Arthurian Legends"], "meta": ["finish": "Standard", "product": "Booster"]]]],
    ["slug": "lance", "name": "Lance", "engine": ["type": "Artifact", "category": "Token", "rarity": NSNull()],
     "printings": [["slug": "004-lance-bt-s", "set": ["code": "004", "name": "Arthurian Legends"], "meta": ["finish": "Standard", "product": "BoxTopper"]]]],
    ["slug": "maelstrom", "name": "Maelström", "engine": ["type": "Site", "category": "Site", "rarity": "Unique"],
     "printings": [["slug": "../evil", "set": ["code": "002", "name": "Beta"], "meta": ["finish": "Standard", "product": "Booster"]]]],
]

final class CardDatabaseTests: XCTestCase {
    let db = CardDatabase.fromAPI(sampleAPI)

    func testReadsTheOfficialData() {
        let blink = db.card(named: "blink")
        XCTAssertEqual(blink?.slug, "blink")
        // Printings ordered by set code, as sorcery-db orders them.
        XCTAssertEqual(blink?.printings.map(\.slug), ["001-blink-b-s", "002-blink-b-f", "002-blink-b-s", "999-blink-p-s"])
        XCTAssertEqual(db.card(printing: "002-blink-b-f")?.name, "Blink")
        // Accents don't matter in names; unsafe printing slugs are dropped.
        XCTAssertEqual(db.card(named: "Maelstrom")?.printings, [])
    }

    func testDefaultPrintingIsTheNewestBoosterOne() {
        let blink = db.card(named: "Blink")!
        // Not the promo (newer set, not a booster).
        XCTAssertEqual(blink.defaultPrinting(foil: false)?.slug, "002-blink-b-s")
        XCTAssertEqual(blink.defaultPrinting(foil: true)?.slug, "002-blink-b-f")
        // No booster printing: any printing; no foil: a normal one.
        XCTAssertEqual(db.card(named: "Lance")?.defaultPrinting(foil: true)?.slug, "004-lance-bt-s")
    }

    func testLimits() {
        XCTAssertEqual(db.card(named: "Blink")?.limit, 4)
        XCTAssertEqual(db.card(named: "Archimago")?.limit, 1)
        XCTAssertNil(db.card(named: "Lance")?.limit)
    }

    func testTradeKeepFollowsSorceryDB() {
        XCTAssertEqual(db.card(named: "Blink")?.tradeKeep, 4)
        XCTAssertEqual(db.card(named: "Archimago")?.tradeKeep, 1)
        XCTAssertEqual(db.card(named: "Maelstrom")?.tradeKeep, 1)
        XCTAssertNil(db.card(named: "Lance")?.tradeKeep)
        // Without rarity sorcery-db keeps 4, unlike the deck limit.
        let plain = CardInfo(slug: "x", name: "X", type: "Minion", category: "Spell", rarity: nil, printings: [])
        XCTAssertNil(plain.limit)
        XCTAssertEqual(plain.tradeKeep, 4)
    }

    func testSaveAndLoadRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cards-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try db.save(to: url)
        let back = try JSONDecoder().decode([CardInfo].self, from: Data(contentsOf: url))
        XCTAssertEqual(back, db.cards)
    }
}

final class SorceryDBTests: XCTestCase {
    var db: SorceryDBCollection!
    var cache: URL!

    override func setUp() {
        FakeServer.routes = [:]
        FakeServer.received = []
        FakeServer.bodies = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeServer.self]
        cache = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString).csv")
        db = SorceryDBCollection(base: URL(string: "http://10.8.0.1:5180")!, cards: CardDatabase.fromAPI(sampleAPI),
                                 session: URLSession(configuration: config), cacheURL: cache)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: cache)
    }

    static let export = """
    set,karte,finish,produkt,printing,anzahl
    Alpha,Blink,Standard,Booster,001-blink-b-s,1
    Beta,Blink,Standard,Booster,002-blink-b-s,3
    Beta,Blink,Foil,Booster,002-blink-b-f,1
    "Arthurian Legends, AL",Archimago,Standard,Booster,004-archimago-b-s,1
    """

    func testCSVWithQuotedFields() {
        XCTAssertEqual(SorceryDBCollection.csvFields(#""a, ""b""",c,"#), ["a, \"b\"", "c", ""])
        XCTAssertEqual(SorceryDBCollection.stock(fromCSV: Self.export)["004-archimago-b-s"], 1)
    }

    func testStatusFromTheExport() async throws {
        FakeServer.routes["GET /api/export"] = (200, Self.export)
        let s = try await db.status("Blink")
        XCTAssertEqual(s?.holdings.map { "\($0.0) \($0.1)" }, ["Standard 4", "Foil 1"])
        XCTAssertEqual(s?.verdict, .playset)
        let avatar = try await db.status("Archimago")
        XCTAssertEqual(avatar?.headline, "Enough: you have 1, a deck takes 1")
        let unknown = try await db.status("Zzyzx")
        XCTAssertNil(unknown)
        // One download for all of them; the export is kept for offline use.
        XCTAssertEqual(FakeServer.received.count, 1)
        let offline = SorceryDBCollection(base: db.base, cards: CardDatabase.fromAPI(sampleAPI), cacheURL: cache)
        XCTAssertEqual(offline.stock["002-blink-b-s"], 3)
        XCTAssertNotNil(offline.asOf)
    }

    /// The iPhone's list asks for every row's status at once, before the first download is done.
    func testParallelStatusBeforeTheFirstDownload() async throws {
        FakeServer.routes["GET /api/export"] = (200, Self.export)
        let db = self.db!
        try await withThrowingTaskGroup(of: Int?.self) { group in
            for _ in 0..<50 { group.addTask { try await db.status("Blink")?.holdings.count } }
            for try await n in group { XCTAssertEqual(n, 2) }
        }
        XCTAssertEqual(FakeServer.received.count, 1)
    }

    func testAddBooksTheDefaultPrintings() async throws {
        FakeServer.routes["POST /api/bestand"] = (200, "{}")
        FakeServer.routes["GET /api/export"] = (200, Self.export)
        var list = ScanList()
        list.change("Blink", by: 2, foil: true)
        list.change("Archimago", by: 1)
        let message = try await db.add(list.entries, layer: "Sammlung")
        XCTAssertEqual(message, "Added 3 cards to sorcery-db (2 foil).")
        let posted = FakeServer.bodies.prefix(2).map { try! JSONSerialization.jsonObject(with: $0) as! [String: AnyHashable] }
        XCTAssertEqual(posted, [["printing": "002-blink-b-f", "delta": 2], ["printing": "004-archimago-b-s", "delta": 1]])
    }

    func testTradePilesFromTheExport() async throws {
        // No export yet: no piles.
        XCTAssertNil(db.tradeCopies("Blink", foil: false, scanned: 1))
        FakeServer.routes["GET /api/export"] = (200, Self.export)
        try await db.refresh()
        // 4 normal Blinks over two sets: every further one is trade.
        XCTAssertEqual(db.tradeCopies("Blink", foil: false, scanned: 0), 0)
        XCTAssertEqual(db.tradeCopies("Blink", foil: false, scanned: 2), 2)
        XCTAssertEqual(db.isTrade("Blink", foil: false, copy: 1), true)
        // Foils count on their own: 1 foil, so the 4th scanned foil is the first trade.
        XCTAssertEqual(db.tradeCopies("Blink", foil: true, scanned: 4), 1)
        XCTAssertEqual((1...4).map { db.isTrade("Blink", foil: true, copy: $0) }, [false, false, false, true])
        // An Avatar after one copy; tokens never; unknown cards: nothing to say.
        XCTAssertEqual(db.isTrade("Archimago", foil: false, copy: 1), true)
        XCTAssertEqual(db.tradeCopies("Lance", foil: false, scanned: 9), 0)
        XCTAssertNil(db.tradeCopies("Zzyzx", foil: false, scanned: 1))
        XCTAssertNil(db.isTrade("Blink", foil: false, copy: 0))
        // Collections without a trade list say nothing.
        XCTAssertNil(WebCollection(base: db.base).isTrade("Blink", foil: false, copy: 1))
    }

    func testAddSaysWhereTheCardsWent() async throws {
        FakeServer.routes["GET /api/export"] = (200, Self.export)
        try await db.refresh()
        // sorcery-db answers each booking with how the trade list changed; here 1 every time.
        FakeServer.routes["POST /api/bestand"] = (200, #"{"buchung": 7, "delta": 1, "trade": 1}"#)
        var list = ScanList()
        list.change("Blink", by: 1, foil: true)
        list.change("Archimago", by: 1)
        let fits = try await db.add(list.entries, layer: "Sammlung")
        XCTAssertEqual(fits, "Added 2 cards to sorcery-db (1 foil): 0 collection, 2 trade. Trade list not as the piles said: Blink (Foil) 1 instead of 0.")
        // As the piles said: no remark.
        try await db.refresh()
        let archimago = try await db.add([ScannedCard(card: "Archimago", qty: 1)], layer: "Sammlung")
        XCTAssertEqual(archimago, "Added 1 cards to sorcery-db: 0 collection, 1 trade.")
    }

    func testAFailureSaysWhatWasBooked() async throws {
        var calls = 0
        FakeServer.routes["POST /api/bestand"] = (200, "{}")
        var list = ScanList()
        list.change("Blink", by: 1)
        list.change("Archimago", by: 1)
        // Unknown cards stop the list before anything is booked.
        do {
            _ = try await db.add([ScannedCard(card: "Zzyzx", qty: 1)] + list.entries, layer: "Standard")
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue("\(error)".contains("nothing was booked"), "\(error)")
            calls = FakeServer.received.count
        }
        XCTAssertEqual(calls, 0)
        // The second booking fails: the first is reported as done.
        FakeServer.routes["POST /api/bestand"] = (200, "{}")
        FakeServer.failAfter = 1
        defer { FakeServer.failAfter = nil }
        do {
            _ = try await db.add(list.entries, layer: "Standard")
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue("\(error)".contains("Already booked: 1 Blink."), "\(error)")
        }
    }

    /// Against a running sorcery-db (unchanged, its existing API):
    /// SORCERY_DB_TEST_URL=http://127.0.0.1:5180 swift test --filter SorceryDBTests
    /// It books one foil Wyvern there. Needs the card database from `sorcery-scan fetch`.
    func testAgainstARunningSorceryDB() async throws {
        guard let url = ProcessInfo.processInfo.environment["SORCERY_DB_TEST_URL"].flatMap(URL.init(string:)) else {
            throw XCTSkip("SORCERY_DB_TEST_URL not set")
        }
        let live = SorceryDBCollection(base: url, cards: try CardDatabase.load(), cacheURL: cache)
        try await live.refresh()
        XCTAssertFalse(live.stock.isEmpty)
        let before = try await live.status("Wyvern")?.total ?? 0
        let message = try await live.add([ScannedCard(card: "Wyvern", qty: 1, foil: true)], layer: "Sammlung")
        XCTAssertTrue(message.hasPrefix("Added 1 cards"), message)
        let after = try await live.status("Wyvern")
        XCTAssertEqual(after?.total, before + 1)
        XCTAssertTrue(after?.holdings.contains { $0.0 == "Foil" } ?? false)
    }
}
