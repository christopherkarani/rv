import Testing
import RVDomain
@testable import RVEngine

@Suite("ApplySemantics prefix wrappers")
struct ApplySemanticsPrefixTests {
    @Test func timeoutReset_matchesDirectDecision() throws {
        let direct = try runSemanticsDoor("git reset --hard")
        let wrapped = try runSemanticsDoor("timeout 1 git reset --hard")
        #expect(direct.decision == wrapped.decision)
        guard case .deny = direct.decision else {
            Issue.record("direct reset --hard must deny")
            return
        }
        // It only starts the command, so the line is read as typed alone.
        #expect(wrapped.analysis == direct.analysis)
    }

    @Test func niceReset_matchesDirectDecision() throws {
        let direct = try runSemanticsDoor("git reset --hard")
        let wrapped = try runSemanticsDoor("nice git reset --hard")
        #expect(direct.decision == wrapped.decision)
        guard case .deny = direct.decision else {
            Issue.record("direct reset --hard must deny")
            return
        }
        // It only starts the command, so the line is read as typed alone.
        #expect(wrapped.analysis == direct.analysis)
    }

    @Test func miseExecReset_matchesDirectDecision() throws {
        let direct = try runSemanticsDoor("git reset --hard")
        let wrapped = try runSemanticsDoor("mise exec -c 'git reset --hard'")
        #expect(direct.decision == wrapped.decision)
        guard case .deny = direct.decision else {
            Issue.record("direct reset --hard must deny")
            return
        }
        #expect(wrapped.analysis.innermost == direct.analysis.innermost)
        #expect(wrapped.analysis.wrappers == [.mise])
    }
}
