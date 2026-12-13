// sorcery-db through its existing API, no changes there:
// - GET  {base}/api/export   the collection as CSV: set,karte,finish,produkt,printing,anzahl
// - POST {base}/api/bestand  { printing, delta } books one printing
// Both use official printing slugs; the card database (CardDatabase) maps them to cards and picks
// the printing to book. sorcery-db's decks and wants aren't available this way, so the status
// says how many copies there are and whether that is a playset, not which deck needs the card.
// sorcery-db puts copies above the deck limit onto its trade list when booking (per finish over
// all sets); tradeCopies says that in advance, so cards can be sorted into two piles while
// scanning. Decks marked "keep together" raise that limit in sorcery-db; the export doesn't say
// so, and the message after adding names the cards where sorcery-db decided differently.

import Foundation

final class SorceryDBCollection: CardCollection {
    let base: URL
    private let cards: CardDatabase
    private let session: URLSession
    /// Copies per printing slug, from the last export.
    var stock: [String: Int] { lock.withLock { _stock } }
    var asOf: Date? { lock.withLock { _asOf } }
    // The list asks for every row's status at once, from several threads: the export's data is
    // read and written under the lock, and they share one download.
    private let lock = NSLock()
    private var _stock: [String: Int] = [:]
    private var _asOf: Date?
    private var download: Task<Void, Error>?
    /// The last export is kept on disk, so the apps also work offline.
    private let cacheURL: URL

    init(base: URL, cards: CardDatabase, session: URLSession? = nil, cacheURL: URL? = nil) {
        self.base = base
        self.cards = cards
        let config = URLSessionConfiguration.ephemeral
        // The server is behind a VPN: fail fast when it isn't reachable.
        config.timeoutIntervalForRequest = 8
        self.session = session ?? URLSession(configuration: config)
        self.cacheURL = cacheURL ?? dataDirectory().appendingPathComponent("sorcery-db-export.csv")
        if let text = try? String(contentsOf: self.cacheURL, encoding: .utf8) {
            _stock = Self.stock(fromCSV: text)
            _asOf = (try? self.cacheURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
    }

    var title: String { "sorcery-db" }

    /// sorcery-db has no layers: everything goes into its collection. Each line's finish picks
    /// the normal or foil printing.
    func layers() async throws -> [String] { ["Sammlung"] }

    private func fail(_ error: Error) -> StoreError {
        StoreError(description: "\(base.host ?? "sorcery-db") not reachable (VPN on?): \(error.localizedDescription)")
    }

    /// Downloads the collection again. On failure the last export stays in use. Calls while a
    /// download runs wait for that one.
    func refresh() async throws {
        let task = lock.withLock {
            if let running = download { return running }
            let started = Task { try await self.downloadExport() }
            download = started
            return started
        }
        defer { lock.withLock { if download == task { download = nil } } }
        try await task.value
    }

    private func downloadExport() async throws {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(from: base.appendingPathComponent("api/export"))
        } catch {
            throw fail(error)
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code), let text = String(data: data, encoding: .utf8), text.hasPrefix("set,") else {
            throw StoreError(description: "sorcery-db's export answered \(code), not with the expected CSV")
        }
        let parsed = Self.stock(fromCSV: text)
        lock.withLock {
            _stock = parsed
            _asOf = Date()
        }
        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: cacheURL, atomically: true, encoding: .utf8)
    }

    func status(_ card: String) async throws -> CardStatus? {
        guard let info = cards.card(named: card) else { return nil }
        if asOf == nil { try await refresh() }
        let stock = self.stock
        var perFinish: [String: Int] = [:]
        for p in info.printings {
            if let n = stock[p.slug], n > 0 { perFinish[p.finish, default: 0] += n }
        }
        let holdings = ["Standard", "Foil", "Rainbow"].compactMap { f in perFinish[f].map { (f, $0) } }
        return CardStatus(card: info.name, holdings: holdings, limit: info.limit, needs: [], price: nil)
    }

    /// Same rule as sorcery-db's booking: copies of the card in the finish of the printing it
    /// books, against `CardInfo.tradeKeep`.
    func tradeCopies(_ card: String, foil: Bool, scanned: Int) -> Int? {
        guard asOf != nil, let info = cards.card(named: card), let p = info.defaultPrinting(foil: foil) else { return nil }
        guard let keep = info.tradeKeep else { return 0 }
        let have = info.printings.filter { $0.finish == p.finish }.reduce(0) { $0 + (stock[$1.slug] ?? 0) }
        return max(0, have + scanned - keep) - max(0, have - keep)
    }

    /// One booking per card; sorcery-db's API has no booking of a whole list. If one fails, the
    /// error says which cards were booked before it. The message says how many copies went onto
    /// the trade list and names cards where that differs from what tradeCopies said.
    func add(_ scanned: [ScannedCard], layer: String) async throws -> String {
        var plan: [(card: String, printing: String, qty: Int, expectedTrade: Int?)] = []
        for s in scanned {
            guard let info = cards.card(named: s.card), let p = info.defaultPrinting(foil: s.foil) else {
                throw StoreError(description: "\(s.card) is not in the card database; nothing was booked.")
            }
            plan.append((s.foil ? "\(info.name) (Foil)" : info.name, p.slug, s.qty,
                         tradeCopies(s.card, foil: s.foil, scanned: s.qty)))
        }
        var booked: [String] = []
        // From sorcery-db's answers: copies that went onto the trade list, nil if it didn't say.
        var traded: Int? = 0
        var differing: [String] = []
        for item in plan {
            var request = URLRequest(url: base.appendingPathComponent("api/bestand"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["printing": item.printing, "delta": item.qty])
            let note = booked.isEmpty ? "Nothing was booked." : "Already booked: \(booked.joined(separator: ", "))."
            let data: Data, response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                throw StoreError(description: "\(fail(error).description) \(note)")
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else {
                let body = String(data: data.prefix(200), encoding: .utf8) ?? ""
                throw StoreError(description: "sorcery-db refused \(item.card) (\(code): \(body)). \(note)")
            }
            booked.append("\(item.qty) \(item.card)")
            let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if let trade = answer?["trade"] as? Int {
                traded? += trade
                if let expected = item.expectedTrade, expected != trade {
                    differing.append("\(item.card) \(trade) instead of \(expected)")
                }
            } else {
                traded = nil
            }
        }
        try? await refresh()
        let total = plan.reduce(0) { $0 + $1.qty }
        let foils = scanned.filter(\.foil).reduce(0) { $0 + $1.qty }
        var message = "Added \(total) cards to sorcery-db" + (foils > 0 ? " (\(foils) foil)" : "")
        if let traded {
            message += ": \(total - traded) collection, \(traded) trade."
        } else {
            message += "."
        }
        if !differing.isEmpty {
            message += " Trade list not as the piles said: \(differing.joined(separator: ", "))."
        }
        return message
    }

    /// Copies per printing slug from the export. Fields may be quoted ("…", with "" for a quote).
    static func stock(fromCSV text: String) -> [String: Int] {
        var lines = text.split(whereSeparator: \.isNewline).map { csvFields(String($0)) }
        guard !lines.isEmpty else { return [:] }
        let head = lines.removeFirst()
        guard let slugColumn = head.firstIndex(of: "printing"), let countColumn = head.firstIndex(of: "anzahl") else { return [:] }
        var out: [String: Int] = [:]
        for f in lines where f.count > max(slugColumn, countColumn) {
            if let n = Int(f[countColumn]) { out[f[slugColumn], default: 0] += n }
        }
        return out
    }

    static func csvFields(_ line: String) -> [String] {
        var fields: [String] = []
        var field = ""
        var quoted = false
        var chars = Array(line)[...]
        while let c = chars.popFirst() {
            if quoted {
                if c == "\"" {
                    if chars.first == "\"" { field.append("\""); chars.removeFirst() } else { quoted = false }
                } else {
                    field.append(c)
                }
            } else if c == "\"" {
                quoted = true
            } else if c == "," {
                fields.append(field)
                field = ""
            } else {
                field.append(c)
            }
        }
        fields.append(field)
        return fields
    }
}
