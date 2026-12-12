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
        CREATE TABLE cards (name TEXT PRIMARY KEY COLLATE NOCASE, type TEXT);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        return url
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
}
