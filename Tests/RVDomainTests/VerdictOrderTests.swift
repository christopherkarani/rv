import RVTestLaws
import Testing
@testable import RVDomain

/// One verdict order (allow < ask < deny) and one oversight order
/// (off < observe < block). Tighten-only merges take `max`.
@Suite struct VerdictOrderTests {
    @Test func typedRuleVerdictLaws() {
        #expect(strictTotalOrderViolations(TypedRuleVerdict.allCases) == [])
        #expect(TypedRuleVerdict.allCases.sorted() == [.allow, .ask, .deny])
    }

    /// A merge never returns anything looser than either input, and
    /// merging is order-independent.
    @Test(arguments: TypedRuleVerdict.allCases, TypedRuleVerdict.allCases)
    func mergeNeverLoosens(a: TypedRuleVerdict, b: TypedRuleVerdict) {
        let merged = max(a, b)
        #expect(merged >= a && merged >= b)
        #expect(merged == max(b, a))
        #expect(merged == a || merged == b)
    }

    @Test func hostModeLaws() {
        #expect(strictTotalOrderViolations(HostMode.allCases) == [])
        #expect(HostMode.allCases.sorted() == [.off, .observe, .block])
    }

    @Test(arguments: HostMode.allCases, HostMode.allCases)
    func isLooserIsLessThan(mode: HostMode, current: HostMode) {
        #expect(mode.isLooser(than: current) == (mode < current))
    }
}
