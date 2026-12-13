@testable import SorceryScan
import SQLite3
import XCTest

final class StoreTests: XCTestCase {
    /// A database with the holdings table as db.rs creates it.
    func makeDB() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("scan-\(UUID().uuidString).db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let sql = """
        CREATE TABLE holdings (card TEXT NOT NULL COLLATE NOCASE, layer TEXT NOT NULL COLLATE NOCASE,
            qty INTEGER NOT NULL CHECK (qty > 0), PRIMARY KEY (card, layer));
        CREATE TABLE cards (name TEXT PRIMARY KEY COLLATE NOCASE, type TEXT, rarity TEXT);
        CREATE TABLE lists (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE COLLATE NOCASE, kind TEXT NOT NULL DEFAULT 'deck', note TEXT);
        CREATE TABLE list_cards (list_id INTEGER NOT NULL, section TEXT NOT NULL, card TEXT NOT NULL COLLATE NOCASE,
            qty INTEGER NOT NULL, pos INTEGER NOT NULL, PRIMARY KEY (list_id, section, card));
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        return url
    }

    /// The iPhone's list asks for every row's status at once, from several threads.
    func testParallelReads() throws {
        let url = try makeDB()
        defer { try? FileManager.default.removeItem(at: url) }
        try Store(path: url).addAll([("Blink", 2), ("Wyvern", 1)], layer: "owned")
        let store = try Store(path: url, readOnly: true)
        DispatchQueue.concurrentPerform(iterations: 200) { i in
            XCTAssertEqual(try? store.status(i % 2 == 0 ? "Blink" : "Wyvern").holdings.count, 1)
        }
    }

    func testAddAllWritesEverythingToOneLayer() throws {
        let url = try makeDB()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try Store(path: url)
        try store.add(card: "Blink", layer: "owned", qty: 1)
        try store.addAll([("Blink", 2), ("Wyvern", 1)], layer: "Owned")
        XCTAssertEqual(try store.holdings("Blink").map { $0.1 }, [3])
        XCTAssertEqual(try store.holdings("Wyvern").map { $0.0 }, ["owned"])
    }

    func testAddAllIsAllOrNothing() throws {
        let url = try makeDB()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try Store(path: url)
        try store.addAll([("Blink", 2)], layer: "owned")
        // The database rejects one card of the list: none of the list may be written.
        var db: OpaquePointer?
        sqlite3_open(url.path, &db)
        let trigger = "CREATE TRIGGER no_zap BEFORE INSERT ON holdings WHEN NEW.card = 'Zap!' BEGIN SELECT RAISE(ABORT, 'rejected'); END;"
        XCTAssertEqual(sqlite3_exec(db, trigger, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        XCTAssertThrowsError(try store.addAll([("Wyvern", 1), ("Blink", 1), ("Zap!", 1)], layer: "owned"))
        XCTAssertEqual(try store.holdings("Blink").map { $0.1 }, [2])
        XCTAssertTrue(try store.holdings("Wyvern").isEmpty)
    }

    func testStatusFromAReadOnlyCopy() throws {
        let url = try makeDB()
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        sqlite3_open(url.path, &db)
        let sql = """
        INSERT INTO cards VALUES ('Blink', 'Magic', 'Ordinary');
        INSERT INTO holdings VALUES ('Blink', 'owned', 2), ('Blink', 'promised', 1);
        INSERT INTO lists (id, name, kind) VALUES (1, 'Archimago', 'deck'), (2, 'Binder', 'sell');
        INSERT INTO list_cards VALUES (1, 'spellbook', 'Blink', 3, 1), (1, 'collection', 'Blink', 1, 2), (2, 'main', 'Blink', 9, 1);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let store = try Store(path: url, readOnly: true)
        let s = try store.status("blink")
        XCTAssertEqual(s.total, 3)
        XCTAssertEqual(s.limit, 4)
        // Sections summed, sell list left out.
        XCTAssertEqual(s.needs, [ListNeed(list: "Archimago", kind: "deck", need: 4)])
        XCTAssertEqual(s.verdict, .needed(count: 1, list: "Archimago"))
        // No price tables in this database: no price, no error.
        XCTAssertNil(s.price)
        XCTAssertThrowsError(try store.add(card: "Blink", layer: "owned", qty: 1))
    }

    func testExportWritesAReadableCopy() throws {
        let url = try makeDB()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = try Store(path: url)
        try store.add(card: "Blink", layer: "owned", qty: 2)
        let copy = dir.appendingPathComponent("phone/sorcery-collection.db")
        try store.exportSnapshot(to: copy)
        try store.add(card: "Blink", layer: "owned", qty: 1)
        try store.exportSnapshot(to: copy)
        XCTAssertEqual(try Store(path: copy, readOnly: true).holdings("Blink").map { $0.1 }, [3])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("phone/sorcery-collection.db.tmp").path))
    }
}
