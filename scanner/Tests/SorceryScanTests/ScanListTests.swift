@testable import SorceryScan
import XCTest

final class ScanListTests: XCTestCase {
    func testCountsAndOrder() {
        var l = ScanList()
        l.change("Blink", by: 1)
        l.change("Wyvern", by: 1)
        l.change("Blink", by: 2)
        XCTAssertEqual(l.text, "3 Blink\n1 Wyvern")
        XCTAssertEqual(l.total, 4)
        l.change("Wyvern", by: -1)
        XCTAssertEqual(l.text, "3 Blink")
        l.change("Zap!", by: -1)
        XCTAssertEqual(l.entries.count, 1)
        l.remove("Blink")
        XCTAssertTrue(l.isEmpty)
    }

    func testTextRoundTrip() {
        var l = ScanList()
        l.change("13 Treasures of Britain", by: 2)
        l.change("Maelström", by: 1)
        XCTAssertEqual(ScanList(text: l.text + "\n"), l)
        // Lines in other formats are skipped.
        XCTAssertEqual(ScanList(text: "# Spellbook\n2 Blink\nnonsense").text, "2 Blink")
    }

    func testFoilLinesAreSeparate() {
        var l = ScanList()
        l.change("Blink", by: 3)
        l.change("Blink", by: 1, foil: true)
        XCTAssertEqual(l.text, "3 Blink\n1 Blink (Foil)")
        XCTAssertEqual(ScanList(text: l.text), l)
        // The last scanned copy turns out to be foil.
        l.switchFinish("Blink", from: false, count: 1)
        XCTAssertEqual(l.text, "2 Blink\n2 Blink (Foil)")
        // A whole line back to normal.
        l.switchFinish("Blink", from: true)
        XCTAssertEqual(l.text, "4 Blink")
        l.remove("Blink", foil: true)
        XCTAssertEqual(l.total, 4)
    }

    func testWaitingListsCountInTheirLayer() throws {
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent("inbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: inbox) }
        try FileManager.default.createDirectory(at: inbox.appendingPathComponent("Imported"), withIntermediateDirectories: true)
        try "// Sorcery Check\n// layer: owned\n4 Castle Servants\n1 Blink\n".write(to: inbox.appendingPathComponent("phone-2.txt"), atomically: true, encoding: .utf8)
        try "// layer: Ordered\n2 Blink\n".write(to: inbox.appendingPathComponent("phone-3.txt"), atomically: true, encoding: .utf8)
        try "9 Wyvern\n".write(to: inbox.appendingPathComponent("phone-1.txt"), atomically: true, encoding: .utf8)
        try "5 Blink\n".write(to: inbox.appendingPathComponent("Imported/phone-0.txt"), atomically: true, encoding: .utf8)
        // phone-1 is in the copy already, its move not synced yet; Imported isn't read.
        XCTAssertEqual(Inbox.waitingCards(inbox: inbox, imported: ["phone-1.txt"]),
                       ["castle servants": ["owned": 4], "blink": ["owned": 1, "ordered": 2]])
    }
}
