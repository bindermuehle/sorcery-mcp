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

struct StoreError: Error, CustomStringConvertible {
    let description: String
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class Store {
    private var db: OpaquePointer?

    init(path: URL = databasePath()) throws {
        guard FileManager.default.fileExists(atPath: path.path) else {
            throw StoreError(description: "no database at \(path.path). Ask Claude to run sync_cards first.")
        }
        guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw StoreError(description: "cannot open \(path.path)")
        }
        // The MCP server and sorcery-entry may write at the same time: wait instead of failing.
        sqlite3_busy_timeout(db, 5000)
    }

    deinit {
        sqlite3_close(db)
    }

    private func query(_ sql: String, _ args: [String] = [], row: (OpaquePointer) -> Void) throws {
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

    func layers() throws -> [String] {
        var out = ["owned", "ordered", "promised"]
        try query("SELECT DISTINCT lower(layer) FROM holdings ORDER BY 1") { s in
            let l = text(s, 0)
            if !out.contains(l) { out.append(l) }
        }
        return out
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw StoreError(description: "SQL error: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    /// Adds a whole scan list to one layer: all of it or, on an error, nothing.
    func addAll(_ items: [(card: String, qty: Int)], layer: String) throws {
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
