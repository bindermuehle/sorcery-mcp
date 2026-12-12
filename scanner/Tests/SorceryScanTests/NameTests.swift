@testable import SorceryScan
import XCTest

final class NameTests: XCTestCase {
    func testNormalize() {
        XCTAssertEqual(normalizeName("Maelström"), "maelstrom")
        XCTAssertEqual(normalizeName("Courtesan Thaïs"), "courtesanthais")
        XCTAssertEqual(normalizeName("Mariner's Curse"), "marinerscurse")
        XCTAssertEqual(normalizeName("Fire & Ice"), "fireandice")
    }

    func testEditDistanceCountsSwapsAsOne() {
        XCTAssertEqual(editDistance("wyvern", "wyvren"), 1)
        XCTAssertEqual(editDistance("blink", "blink"), 0)
        XCTAssertEqual(editDistance("", "abc"), 3)
    }

    func testTitleMatches() {
        // OCR errors in long names are allowed.
        XCTAssertTrue(titleMatches("Master Mecromanser", name: "Master Necromancer"))
        // Site titles continue with the type line.
        XCTAssertTrue(titleMatches("Accursed Desert - An Ordinary Site seared by sun", name: "Accursed Desert"))
        // A mana cost read in front of the name is skipped.
        XCTAssertTrue(titleMatches("5 Abundance", name: "Abundance"))
        // Short names need an exact, whole-word match.
        XCTAssertFalse(titleMatches("Boneyard", name: "Bog"))
        XCTAssertTrue(titleMatches("Bog", name: "Bog"))
        XCTAssertFalse(titleMatches("Skelly", name: "Skeleton"))
        // Both match, but the right name needs fewer errors.
        XCTAssertEqual(titleErrors("Mountain Pass", name: "Mountain Pass"), 0)
        XCTAssertEqual(titleErrors("Mountain Pass", name: "Mountain Peaks"), 2)
    }

    func testTitleLinesPickTheLargestText() {
        let lines = [
            TextLine(text: "Master Necromancer", box: CGRect(x: 0.2, y: 0.05, width: 0.6, height: 0.05)),
            TextLine(text: "Skeleton", box: CGRect(x: 0.2, y: 0.85, width: 0.2, height: 0.025)),
        ]
        XCTAssertEqual(titleLines(lines, width: 380, height: 531), ["Master Necromancer"])
    }

    func testOnlySafeSlugsBecomeFileNames() {
        XCTAssertTrue(isSafeSlug("004-13_treasures_of_britain-b-s"))
        XCTAssertFalse(isSafeSlug("../../Library/x"))
        XCTAssertFalse(isSafeSlug("a/b"))
        XCTAssertFalse(isSafeSlug("Blink"))
        XCTAssertFalse(isSafeSlug(""))
    }
}
