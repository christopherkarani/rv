import RVTestLaws
import Testing
import RVPolicy

/// Hand-written `<` in RVPolicy keep the strict-total-order laws.
@Suite struct PolicyComparableLawTests {
    @Test func managedDecision() {
        #expect(strictTotalOrderViolations(ManagedPolicy.Decision.allCases) == [])
        #expect(ManagedPolicy.Decision.allCases.sorted() == [.allow, .ask, .deny])
    }

    /// Two findings that differ only in severity used to tie: `<` compared
    /// `(kind, detail)` while `==` also compared severity, so the report's
    /// `Array(Set(findings)).sorted()` order hung on `Set` iteration order.
    @Test func diffRiskFindingOrdersEveryField() {
        let samples = [
            PolicyDiffRiskFinding(kind: .newSecretExemption, severity: .advisory, detail: "~/.aws"),
            PolicyDiffRiskFinding(kind: .newSecretExemption, severity: .blocking, detail: "~/.aws"),
            PolicyDiffRiskFinding(kind: .newSecretExemption, severity: .blocking, detail: "~/.ssh"),
            PolicyDiffRiskFinding(kind: .newDestination, severity: .advisory, detail: "~/.aws"),
            PolicyDiffRiskFinding(kind: .binaryAdded, severity: .advisory, detail: "/usr/bin/git"),
        ]
        #expect(strictTotalOrderViolations(samples) == [])
    }

    /// Weak on its own (two-element Sets often iterate the same way); the law
    /// test above is the real guard.
    @Test func diffRiskReportOrderIgnoresInputOrder() {
        let a = PolicyDiffRiskFinding(kind: .newSecretExemption, severity: .advisory, detail: "~/.aws")
        let b = PolicyDiffRiskFinding(kind: .newSecretExemption, severity: .blocking, detail: "~/.aws")
        #expect(PolicyDiffRiskReport(findings: [a, b]).findings == PolicyDiffRiskReport(findings: [b, a]).findings)
    }
}
