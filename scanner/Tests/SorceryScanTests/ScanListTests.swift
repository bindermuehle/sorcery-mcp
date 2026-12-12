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
}
