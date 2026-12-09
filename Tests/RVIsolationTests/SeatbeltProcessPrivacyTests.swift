import Foundation
import RVDomain
import Testing
@testable import RVIsolation

/// Box-first 7.1, profile text only (runs on Linux too). The live proof is
/// `SeatbeltLoopbackTests.containedProcessListSeesHostButCannotSignalIt`
/// on macOS and `breakout-read-host-process-arguments` in
/// `Scripts/box-door-proof.py`.
@Suite("SeatbeltProcessPrivacy")
struct SeatbeltProcessPrivacyTests {
    private func profile() throws -> String {
        let workspace = try #require(WorkingDirectory(validating: "/Users/someone/project"))
        return try compileFirstSliceProfile(
            workspace: workspace, resolvedWorkspace: "/Users/someone/project"
        ).get().source
    }

    @Test func theCageRefusesProcessArgumentsOfProcessesOutsideIt() throws {
        let source = try profile()
        #expect(source.contains("(deny sysctl-read (sysctl-name-prefix \"kern.procargs\"))"))
        #expect(source.contains("(deny process-info-pidinfo (require-not (target same-sandbox)))"))
        #expect(source.contains(
            "(deny process-info-pidfdinfo process-info-rusage (require-not (target same-sandbox)))"))
    }

    /// SBPL is last-match: the deny must come after the coarse allow it
    /// narrows, or the allow wins and the hole stays open.
    @Test func theArgumentsDenyComesAfterTheCoarseSysctlAllow() throws {
        let source = try profile()
        let allow = try #require(source.range(of: "(allow sysctl-read)"))
        let deny = try #require(source.range(of: "(deny sysctl-read (sysctl-name-prefix"))
        #expect(allow.upperBound <= deny.lowerBound)
    }

    /// Toolchains need every other sysctl name: no deny-first posture in
    /// the production profile (the reverted T9 cutover broke ld and zsh).
    @Test func theProductionProfileKeepsEveryOtherSysctlName() throws {
        let source = try profile()
        let lines = source.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(lines.contains("(deny sysctl-read)") == false)
        #expect(lines.filter { $0 == "(allow sysctl-read)" }.count == 1)
    }

    /// The same two refusals the MCP cage ships, so the two walls cannot
    /// drift apart on what measured as the fix.
    @Test func theRulesMatchTheMeasuredMCPCageSpelling() {
        let rules = SeatbeltProcessPrivacy.sbplRules()
        #expect(rules.contains("(sysctl-name-prefix \"kern.procargs\")"))
        #expect(rules.contains("(require-not (target same-sandbox))"))
        #expect(rules.contains("(allow ") == false, "an allow here could reopen something")
    }
}
