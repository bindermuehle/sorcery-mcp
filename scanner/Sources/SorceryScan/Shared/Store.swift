// Access to the sorcery-mcp SQLite database, to add a scan list to the library. Optional: without
// a database the scanner still recognizes cards and copies the list as text.

import Foundation
import SQLite3

/// `$SORCERY_DB`, else `~/Library/Application Support/sorcery-mcp/sorcery.db` (as in db.rs).
func databasePath() -> URL {
    if let p = ProcessInfo.processInfo.environment["SORCERY_DB"], !p.isEmpty {
        return URL(fileURLWithPath: p)
    }
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return support.appendingPathComponent("sorcery-mcp/sorcery.db")
}

/// Reference images, the fingerprint index and the scan list: `$SORCERY_SCAN_DATA`, else
/// `~/Library/Application Support/sorcery-mcp`. Not tied to `$SORCERY_DB`: the reference data is
/// the same for every database.
func dataDirectory() -> URL {
    if let p = ProcessInfo.processInfo.environment["SORCERY_SCAN_DATA"], !p.isEmpty {
        return URL(fileURLWithPath: p)
    }
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return support.appendingPathComponent("sorcery-mcp")
}

/// A printing from the official card API.
struct Printing {
    let slug: String
    let card: String
    let set: String
    let finish: String
    let product: String
}

#if os(macOS)
/// Where the copy for the iPhone app goes, as db::default_export_path in Rust:
/// `$SORCERY_EXPORT` ("off" disables it), else `iCloud Drive/Sorcery/sorcery-collection.db`
/// if iCloud Drive is set up.
func defaultExportPath() -> URL? {
    if let v = ProcessInfo.processInfo.environment["SORCERY_EXPORT"] {
        return v.isEmpty || v == "off" ? nil : URL(fileURLWithPath: v)
    }
    let icloud = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: icloud.path, isDirectory: &isDir), isDir.boolValue else { return nil }
    return icloud.appendingPathComponent("Sorcery/sorcery-collection.db")
}
#endif

struct StoreError: Error, CustomStringConvertible {
    let description: String
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class Store {
    private var db: OpaquePointer?
    /// One statement at a time: the iPhone's list asks for every row's status at once, from
    /// several threads, and one SQLite connection must not be used by two threads at a time.
    /// Recursive, so `addAll` holds it for its whole transaction.
    private let lock = NSRecursiveLock()

    /// - Parameter readOnly: for the iPhone app's copy of the collection.
    init(path: URL = databasePath(), readOnly: Bool = false) throws {
        guard FileManager.default.fileExists(atPath: path.path) else {
            throw StoreError(description: "no database at \(path.path). Ask Claude to run sync_cards first.")
        }
        guard sqlite3_open_v2(path.path, &db, readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw StoreError(description: "cannot open \(path.path)")
        }
        // The MCP server and sorcery-entry may write at the same time: wait instead of failing.
        sqlite3_busy_timeout(db, 5000)
    }

    deinit {
        sqlite3_close(db)
    }

    private func query(_ sql: String, _ args: [String] = [], row: (OpaquePointer) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError(description: "SQL error: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        for (i, a) in args.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), a, -1, SQLITE_TRANSIENT)
        }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                row(stmt!)
            } else if rc == SQLITE_DONE {
                return
            } else {
                throw StoreError(description: "SQL error: \(String(cString: sqlite3_errmsg(db)))")
            }
        }
    }

    private func text(_ stmt: OpaquePointer, _ col: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, col) else { return "" }
        return String(cString: c)
    }

    /// Copies of a card per layer.
    func holdings(_ card: String) throws -> [(String, Int)] {
        var out: [(String, Int)] = []
        try query("SELECT layer, qty FROM holdings WHERE card = ?1 ORDER BY layer", [card]) { s in
            out.append((text(s, 0), Int(sqlite3_column_int64(s, 1))))
        }
        return out
    }

    /// (type, rarity), nil if the card is not in the card table.
    func cardInfo(_ card: String) throws -> (type: String, rarity: String)? {
        var info: (String, String)?
        try query("SELECT type, rarity FROM cards WHERE name = ?1", [card]) { s in info = (text(s, 0), text(s, 1)) }
        return info
    }

    /// Lists containing the card, with the copies each needs (all sections). Sell lists don't
    /// count: a card on a sell list is not wanted.
    func listNeeds(_ card: String) throws -> [ListNeed] {
        var out: [ListNeed] = []
        try query(
            """
            SELECT l.name, l.kind, SUM(c.qty) FROM list_cards c JOIN lists l ON l.id = c.list_id
            WHERE c.card = ?1 AND lower(l.kind) <> 'sell' GROUP BY l.id ORDER BY l.name
            """,
            [card]
        ) { s in out.append(ListNeed(list: text(s, 0), kind: text(s, 1), need: Int(sqlite3_column_int64(s, 2)))) }
        return out
    }

    /// Cheapest Cardmarket price in EUR and its set; nil without prices (never synced, or not sold).
    func cheapestPrice(_ card: String) -> (eur: Double, set: String)? {
        var price: (Double, String)?
        try? query(
            """
            SELECT pr.normal, COALESCE(e.name, '') FROM cm_products p
            JOIN cm_prices pr ON pr.product = p.id LEFT JOIN cm_expansions e ON e.id = p.expansion
            WHERE p.card = ?1 AND pr.normal IS NOT NULL ORDER BY pr.normal LIMIT 1
            """,
            [card]
        ) { s in price = (sqlite3_column_double(s, 0), text(s, 1)) }
        return price
    }

    func status(_ card: String) throws -> CardStatus {
        let info = try cardInfo(card)
        return CardStatus(
            card: card,
            holdings: try holdings(card),
            limit: info.flatMap { copyLimit(type: $0.type, rarity: $0.rarity) },
            needs: try listNeeds(card),
            price: cheapestPrice(card)
        )
    }

    /// The iPhone app's Inbox files sorcery-mcp has imported (none in databases from before
    /// that record).
    func importedInboxFiles() throws -> Set<String> {
        var exists = false
        try query("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'inbox_imports'") { _ in exists = true }
        guard exists else { return [] }
        var out = Set<String>()
        try query("SELECT file FROM inbox_imports") { s in out.insert(text(s, 0)) }
        return out
    }

    func layers() throws -> [String] {
        var out = ["owned", "ordered", "promised"]
        try query("SELECT DISTINCT lower(layer) FROM holdings ORDER BY 1") { s in
            let l = text(s, 0)
            if !out.contains(l) { out.append(l) }
        }
        return out
    }

    private func exec(_ sql: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw StoreError(description: "SQL error: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    /// Writes a copy of the database for the iPhone app, as Db::export_snapshot in Rust:
    /// VACUUM INTO beside the target, then a rename, so iCloud never syncs a half-written file.
    func exportSnapshot(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.deletingPathExtension().appendingPathExtension("db.tmp")
        try? FileManager.default.removeItem(at: tmp)
        try query("VACUUM INTO ?1", [tmp.path]) { _ in }
        guard rename(tmp.path, url.path) == 0 else {
            throw StoreError(description: "cannot replace \(url.path)")
        }
    }

    /// Adds a whole scan list to one layer: all of it or, on an error, nothing.
    func addAll(_ items: [(card: String, qty: Int)], layer: String) throws {
        lock.lock()
        defer { lock.unlock() }
        // IMMEDIATE takes the write lock up front, as the MCP server's tool calls do.
        try exec("BEGIN IMMEDIATE")
        do {
            for item in items { try add(card: item.card, layer: layer, qty: item.qty) }
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    /// Adds copies (negative removes, never below 0); returns the new quantity. Same rules as db.rs.
    @discardableResult
    func add(card: String, layer: String, qty: Int) throws -> Int {
        let layer = layer.lowercased()
        var have = 0
        try query("SELECT qty FROM holdings WHERE card = ?1 AND layer = ?2", [card, layer]) { s in
            have = Int(sqlite3_column_int64(s, 0))
        }
        let now = max(0, have + qty)
        if now == 0 {
            try query("DELETE FROM holdings WHERE card = ?1 AND layer = ?2", [card, layer]) { _ in }
        } else {
            try query(
                "INSERT INTO holdings (card, layer, qty) VALUES (?1, ?2, ?3) ON CONFLICT(card, layer) DO UPDATE SET qty = excluded.qty",
                [card, layer, String(now)]
            ) { _ in }
        }
        return now
    }
}
