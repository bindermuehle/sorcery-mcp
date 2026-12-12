@testable import SorceryScan
import XCTest

final class AutoAddTests: XCTestCase {
    /// Frames about 0.15 s apart, as the scanner processes them.
    struct Clock {
        var t = Date(timeIntervalSince1970: 0)
        mutating func tick(_ s: Double = 0.15) -> Date {
            t += s
            return t
        }
    }

    func frames(_ a: inout AutoAdder, _ clock: inout Clock, card: String?, inView: Bool, n: Int) -> [String] {
        (0..<n).compactMap { _ in a.observe(card: card, cardInView: inView, at: clock.tick()) }
    }

    func testCardMovedAwayAndSeenAgainIsNotAddedTwice() {
        var a = AutoAdder(), c = Clock()
        XCTAssertEqual(frames(&a, &c, card: "Blink", inView: true, n: 5), ["Blink"])
        // Moving it away: half a second without a card, then it is in view again (pile, edge).
        XCTAssertEqual(frames(&a, &c, card: nil, inView: false, n: 4), [])
        XCTAssertEqual(frames(&a, &c, card: "Blink", inView: true, n: 5), [])
        XCTAssertTrue(a.waitingForRemoval)
    }

    func testSameCardAgainAfterItWasGone() {
        var a = AutoAdder(), c = Clock()
        XCTAssertEqual(frames(&a, &c, card: "Blink", inView: true, n: 3), ["Blink"])
        XCTAssertEqual(frames(&a, &c, card: nil, inView: false, n: 12), [])   // 1.8 s
        XCTAssertEqual(frames(&a, &c, card: "Blink", inView: true, n: 3), ["Blink"])
    }

    func testAnUnrecognizedCardInViewIsNotGone() {
        var a = AutoAdder(), c = Clock()
        XCTAssertEqual(frames(&a, &c, card: "Blink", inView: true, n: 3), ["Blink"])
        // Blurred while moving: outline found, card not recognized. That's still a card in view.
        XCTAssertEqual(frames(&a, &c, card: nil, inView: true, n: 12), [])
        XCTAssertEqual(frames(&a, &c, card: "Blink", inView: true, n: 3), [])
    }

    func testDifferentCardIsAddedRightAway() {
        var a = AutoAdder(), c = Clock()
        XCTAssertEqual(frames(&a, &c, card: "Blink", inView: true, n: 3), ["Blink"])
        XCTAssertEqual(frames(&a, &c, card: "Wyvern", inView: true, n: 3), ["Wyvern"])
    }

    func testOneOddFrameDoesNotAdd() {
        var a = AutoAdder(), c = Clock()
        XCTAssertEqual(frames(&a, &c, card: "Blink", inView: true, n: 2), [])
        XCTAssertEqual(frames(&a, &c, card: "Wyvern", inView: true, n: 1), [])
        XCTAssertEqual(frames(&a, &c, card: "Blink", inView: true, n: 2), [])
    }
}
