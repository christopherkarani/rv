import RVTestLaws
import Testing
@testable import RVDomain

/// `RuleID`, `PackID`, `Deny` and `Decision` describe themselves in one line,
/// so a failing `#expect` reads `deny core.git:reset-hard "…"` instead of
/// nested `RVDomain.PackID(rawValue:)` dumps.
@Suite struct RuleIDDiagnosticsTests {
    static let packHeads = ["core", "strict_git", "package_managers", "a", "system"]
    static let packTails = ["", ".git", ".filesystem", ".x", ".disk"]
    /// Pattern characters include the separator itself: only the first
    /// colon splits, so a pattern may hold more.
    static let patternAlphabet = Array("abz-_/:.*é ")

    static func ruleIDs(count: Int, seed: UInt64) -> [RuleID] {
        var rng = SplitMix64(seed: seed)
        return (0..<count).compactMap { _ in
            let raw = packHeads.randomElement(using: &rng)! + packTails.randomElement(using: &rng)!
            guard let pack = PackID(validating: raw) else { return nil }
            let length = Int.random(in: 1...12, using: &rng)
            let pattern = String((0..<length).map { _ in patternAlphabet.randomElement(using: &rng)! })
            return RuleID(pack: pack, pattern: pattern)
        }
    }

    @Test func descriptionIsRawValue() {
        let id = RuleID(pack: .coreGit, pattern: "reset-hard")
        #expect(id.description == "core.git:reset-hard")
        #expect(PackID.coreGit.description == "core.git")
    }

    /// Valid pack, nonempty pattern: the text parses back to the same id.
    @Test func textRoundTrip() {
        let ids = Self.ruleIDs(count: 500, seed: 0x5EED)
        #expect(ids.count == 500)
        for id in ids {
            #expect(RuleID(rawValue: id.description) == id, "\(id)")
        }
    }

    @Test(arguments: ["", "core.git", "core.git:", ":reset-hard", "Core.Git:x"])
    func nonIDsDoNotParse(text: String) {
        #expect(RuleID(rawValue: text) == nil)
    }

    @Test func decisionOneLine() {
        let deny = Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "discards work")
        #expect(Decision.allow.description == "allow")
        #expect(Decision.deny(deny).description == #"deny core.git:reset-hard "discards work""#)
        #expect(Decision.indeterminate(.budgetExhausted).description == "indeterminate budgetExhausted")
        let hostile = Deny(ruleID: RuleID(pack: .coreJudge, pattern: "laya-block"), reason: "a\n\u{1B}[2Jb")
        #expect(hostile.description.contains("\n") == false)
        #expect(hostile.description.contains("\u{1B}") == false)
    }

    /// Ids are leaves in test output: no children for Swift Testing to expand.
    @Test func idsReflectAsLeaves() {
        #expect(Mirror(reflecting: RuleID(pack: .coreGit, pattern: "x")).children.isEmpty)
        #expect(Mirror(reflecting: PackID.coreGit).children.isEmpty)
    }
}
