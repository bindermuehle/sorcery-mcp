// When to put a recognized card on the scan list by itself, without counting one card twice.

import Foundation

struct AutoAdder {
    /// A card counts once it is recognized in this many frames in a row.
    var stableFrames = 3
    /// The same card again only after no card was in view this long. Moving a card away takes
    /// about half a second without a card in view; with a shorter wait, a card that is still
    /// visible afterwards (at the edge, on a pile in view) was counted twice.
    var rearmAfter: TimeInterval = 1.5

    private(set) var lastAdded: String?
    private var streakCard: String?
    private var streak = 0
    private var armed = true
    private var lastCardSeen = Date.distantPast

    /// The card in view is the one just added, and it hasn't been taken away yet.
    var waitingForRemoval: Bool { !armed && streakCard != nil && streakCard == lastAdded }

    /// One processed frame. `cardInView`: a card outline was found, recognized or not.
    /// Returns the card to add, if any.
    mutating func observe(card: String?, cardInView: Bool, at now: Date) -> String? {
        guard cardInView || card != nil else {
            if now.timeIntervalSince(lastCardSeen) >= rearmAfter {
                armed = true
                streakCard = nil
                streak = 0
            }
            return nil
        }
        lastCardSeen = now
        guard let card else { return nil }
        if card == streakCard { streak += 1 } else { streakCard = card; streak = 1 }
        guard streak == stableFrames, armed || card != lastAdded else { return nil }
        added(card)
        return card
    }

    /// Also for cards added by hand (Space, 1–3).
    mutating func added(_ card: String) {
        lastAdded = card
        armed = false
    }
}
