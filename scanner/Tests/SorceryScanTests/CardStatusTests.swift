@testable import SorceryScan
import XCTest

final class CardStatusTests: XCTestCase {
    func status(_ holdings: [(String, Int)], limit: Int? = 4, needs: [ListNeed] = []) -> CardStatus {
        CardStatus(card: "Blink", holdings: holdings, limit: limit, needs: needs, price: nil)
    }

    func testListNeedsComeFirst() {
        // 3 copies across layers, the deck needs 4: one missing, even below the playset.
        let s = status([("owned", 2), ("promised", 1)], needs: [ListNeed(list: "Archimago", kind: "deck", need: 4)])
        XCTAssertEqual(s.verdict, .needed(count: 1, list: "Archimago"))
        XCTAssertEqual(s.headline, "Need 1 more for Archimago")
    }

    func testTheNeediestListIsShown() {
        let s = status([("owned", 1)], needs: [
            ListNeed(list: "A", kind: "deck", need: 2),
            ListNeed(list: "B", kind: "want", need: 4),
        ])
        XCTAssertEqual(s.verdict, .needed(count: 3, list: "B"))
        XCTAssertEqual(s.missing.count, 2)
    }

    func testPlaysetAndPartial() {
        XCTAssertEqual(status([("owned", 4)]).verdict, .playset)
        XCTAssertEqual(status([("owned", 5)]).headline, "Enough: you have 5, a deck takes 4")
        XCTAssertEqual(status([("owned", 2)]).headline, "You have 2 of 4")
        XCTAssertEqual(status([]).verdict, .none)
        // Tokens have no limit.
        XCTAssertEqual(status([("owned", 7)], limit: nil).headline, "You have 7")
    }

    func testCopyLimits() {
        XCTAssertEqual(copyLimit(type: "Avatar", rarity: "Elite"), 1)
        XCTAssertEqual(copyLimit(type: "Avatar", rarity: ""), 1)
        XCTAssertEqual(copyLimit(type: "Magic", rarity: "Exceptional"), 3)
        XCTAssertNil(copyLimit(type: "Minion", rarity: ""))
    }
}
