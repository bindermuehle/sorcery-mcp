// The cards scanned so far, used by the Mac scanner and the iPhone app. Saved as "N Name" lines
// after every change, so quitting or a crash doesn't lose it.

import Foundation

struct ScannedCard: Identifiable, Equatable {
    var id: String { foil ? "\(card)|foil" : card }
    let card: String
    var qty: Int
    /// Marked by hand: the camera can't tell foil from normal.
    var foil = false

    /// "2 Blink" or "2 Blink (Foil)". sorcery-mcp's list parser drops a trailing "(…)", so a
    /// pasted foil line counts as the card.
    var line: String { "\(qty) \(card)\(foil ? " (Foil)" : "")" }
}

struct ScanList: Equatable {
    /// In scan order. Normal and foil copies of a card are separate lines.
    private(set) var entries: [ScannedCard] = []

    var total: Int { entries.reduce(0) { $0 + $1.qty } }
    var isEmpty: Bool { entries.isEmpty }

    func qty(_ card: String, foil: Bool = false) -> Int {
        entries.first { $0.card == card && $0.foil == foil }?.qty ?? 0
    }

    /// Changes a line's count; at 0 the line goes away.
    mutating func change(_ card: String, by delta: Int, foil: Bool = false) {
        if let i = entries.firstIndex(where: { $0.card == card && $0.foil == foil }) {
            entries[i].qty += delta
            if entries[i].qty <= 0 { entries.remove(at: i) }
        } else if delta > 0 {
            entries.append(ScannedCard(card: card, qty: delta, foil: foil))
        }
    }

    mutating func remove(_ card: String, foil: Bool = false) {
        entries.removeAll { $0.card == card && $0.foil == foil }
    }

    /// Moves `count` copies between normal and foil (all of them when nil).
    mutating func switchFinish(_ card: String, from foil: Bool, count: Int? = nil) {
        let n = min(count ?? .max, qty(card, foil: foil))
        guard n > 0 else { return }
        change(card, by: -n, foil: foil)
        change(card, by: n, foil: !foil)
    }

    /// Lines in scan order: pastes into Claude, a deck site or sorcery-entry's lists.
    var text: String { entries.map(\.line).joined(separator: "\n") }

    init() {}

    /// Reads `text`'s format back; other lines are skipped.
    init(text: String) {
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, let n = Int(parts[0]), n > 0 else { continue }
            var name = String(parts[1])
            let foil = name.hasSuffix(" (Foil)")
            if foil { name.removeLast(" (Foil)".count) }
            change(name, by: n, foil: foil)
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

/// The iPhone app's Inbox in iCloud Drive (Sorcery/Inbox): lists sent to sorcery-mcp on the Mac.
enum Inbox {
    /// The cards in the lists still waiting in the Inbox, per lowercased card name and layer
    /// ("// layer: x" line, else owned). Files the collection copy lists as imported are
    /// skipped: the copy can arrive before the file's deletion does.
    static func waitingCards(inbox: URL, imported: Set<String>) -> [String: [String: Int]] {
        let files = (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? []
        var out: [String: [String: Int]] = [:]
        for file in files where file.pathExtension == "txt" && !imported.contains(file.lastPathComponent) {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let layer = text.split(separator: "\n").lazy
                .compactMap { $0.trimmingCharacters(in: .whitespaces).dropPrefix("// layer:") }
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                .first { !$0.isEmpty } ?? "owned"
            for e in ScanList(text: text).entries { out[e.card.lowercased(), default: [:]][layer, default: 0] += e.qty }
        }
        return out
    }
}

private extension String {
    func dropPrefix(_ prefix: String) -> String? { hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil }
}
