// The cards scanned so far, used by the Mac scanner and the iPhone app. Saved as "N Name" lines
// after every change, so quitting or a crash doesn't lose it.

import Foundation

struct ScannedCard: Identifiable, Equatable {
    var id: String { card }
    let card: String
    var qty: Int
}

struct ScanList: Equatable {
    /// In scan order.
    private(set) var entries: [ScannedCard] = []

    var total: Int { entries.reduce(0) { $0 + $1.qty } }
    var isEmpty: Bool { entries.isEmpty }

    func qty(_ card: String) -> Int {
        entries.first { $0.card == card }?.qty ?? 0
    }

    /// Changes a card's count; at 0 the line goes away.
    mutating func change(_ card: String, by delta: Int) {
        if let i = entries.firstIndex(where: { $0.card == card }) {
            entries[i].qty += delta
            if entries[i].qty <= 0 { entries.remove(at: i) }
        } else if delta > 0 {
            entries.append(ScannedCard(card: card, qty: delta))
        }
    }

    mutating func remove(_ card: String) {
        entries.removeAll { $0.card == card }
    }

    /// "N Name" lines in scan order: pastes into Claude, a deck site or sorcery-entry's lists.
    var text: String { entries.map { "\($0.qty) \($0.card)" }.joined(separator: "\n") }

    init() {}

    /// Reads `text`'s format back; other lines are skipped.
    init(text: String) {
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2, let n = Int(parts[0]), n > 0 {
                change(String(parts[1]), by: n)
            }
        }
    }

    static var fileURL: URL { dataDirectory().appendingPathComponent("scan-list.txt") }

    static func load() -> ScanList {
        (try? String(contentsOf: fileURL, encoding: .utf8)).map(ScanList.init(text:)) ?? ScanList()
    }

    func save() {
        try? FileManager.default.createDirectory(at: dataDirectory(), withIntermediateDirectories: true)
        try? (text + "\n").write(to: Self.fileURL, atomically: true, encoding: .utf8)
    }
}
