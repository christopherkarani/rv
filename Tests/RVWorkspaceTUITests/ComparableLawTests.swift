import RVTestLaws
import Testing
@testable import RVWorkspaceTUI

/// Pane focus ranks: near-equal pairs differ in exactly one field each.
@Test func focusRankIsAStrictTotalOrder() {
    let base = FocusRank(
        lacksOverlap: false, forwardDistance: 2, perpendicularDistance: 1,
        centerDistanceSquared: 9, top: 0, left: 0, id: "a")
    func with(_ change: (inout FocusRankFields) -> Void) -> FocusRank {
        var fields = FocusRankFields(base)
        change(&fields)
        return fields.rank
    }
    let samples = [
        base,
        with { $0.lacksOverlap = true },
        with { $0.forwardDistance = 3 },
        with { $0.perpendicularDistance = 0 },
        with { $0.centerDistanceSquared = 4 },
        with { $0.top = 1 },
        with { $0.left = -1 },
        with { $0.id = "b" },
    ]
    #expect(strictTotalOrderViolations(samples) == [])
}

/// `FocusRank`'s fields are `let`; a mutable copy builds the variants.
private struct FocusRankFields {
    var lacksOverlap: Bool, forwardDistance: Int, perpendicularDistance: Int
    var centerDistanceSquared: Int, top: Int, left: Int, id: String
    init(_ rank: FocusRank) {
        (lacksOverlap, forwardDistance, perpendicularDistance) =
            (rank.lacksOverlap, rank.forwardDistance, rank.perpendicularDistance)
        (centerDistanceSquared, top, left, id) = (rank.centerDistanceSquared, rank.top, rank.left, rank.id)
    }
    var rank: FocusRank {
        FocusRank(
            lacksOverlap: lacksOverlap, forwardDistance: forwardDistance,
            perpendicularDistance: perpendicularDistance, centerDistanceSquared: centerDistanceSquared,
            top: top, left: left, id: id)
    }
}
