import Testing
import RVDomain
import RVPolicy
@testable import RVService

/// F4: every predicate form's own examples prove it through rv's analyzer,
/// so `rv rule` never refuses a rule because its examples are wrong.
@Suite("rv rule: examples prove the rule")
struct RuleProofTests {
    static let forms: [PolicyPredicate] = [
        .gitPush(force: .exactly(.force), branch: "main"),
        .gitPush(force: .exactly(.force), branch: nil),
        .gitPush(force: .exactly(.forceWithLease), branch: "main"),
        .gitPush(force: .exactly(.none), branch: "release"),
        .gitPush(force: .any, branch: "main"),
        .gitPush(force: .any, branch: nil),
        .gitReset(mode: .hard),
        .gitReset(mode: .soft),
        .gitReset(mode: nil),
        .gitClean(force: true, directories: true),
        .gitClean(force: true, directories: nil),
        .gitClean(force: nil, directories: false),
        .gitDiscardWorktree(pathspec: "src/app.swift"),
        .gitDiscardWorktree(pathspec: nil),
        .filesystemDelete(recursive: true, force: true),
        .filesystemDelete(recursive: true, force: nil),
        .filesystemDelete(recursive: nil, force: true),
        .filesystemDelete(recursive: nil, force: nil),
        .filesystemMove,
        .command(words: ["vercel", "remove"]),
        .command(words: ["npm", "publish"]),
        .command(words: ["stripe"]),
    ]

    @Test(arguments: forms)
    func eachFormsExamplesProveIt(_ predicate: PolicyPredicate) {
        let rule = PolicyDocumentRule(id: RuleID(pack: .typedGit, pattern: "t"), verdict: .deny, predicate: predicate)
        let proof = RuleProof.run(rule)
        #expect(proof.examples.isEmpty == false)
        #expect(proof.examples.contains { $0.shouldMatch })
        #expect(proof.examples.contains { $0.shouldMatch == false })
        for example in proof.examples where example.passed == false {
            Issue.record("\(predicate): \(example.command) matched=\(example.matched)")
        }
    }

    /// A wrong rule is caught: the force-push examples do not prove a
    /// non-force rule.
    @Test func aRuleTheExamplesDoNotFitFails() {
        let rule = PolicyDocumentRule(
            id: RuleID(pack: .typedGit, pattern: "t"), verdict: .deny,
            predicate: .gitPush(force: .exactly(.none), branch: "main"))
        var proof = RuleProof.run(rule)
        proof.examples = RuleExamples.examples(for: .gitPush(force: .exactly(.force), branch: "main")).covered
            .map { RuleProof.Example(command: $0, shouldMatch: true, matched: false) }
        #expect(proof.passed == false)
    }

    @Test func coversReadsLikeTheArtifact() {
        #expect(RuleExamples.covers(.gitPush(force: .exactly(.force), branch: "main")) == "git push --force → main")
        #expect(RuleExamples.covers(.gitReset(mode: .hard)) == "git reset --hard")
        #expect(RuleExamples.covers(.filesystemDelete(recursive: true, force: true)) == "rm -rf")
        #expect(RuleExamples.examples(for: .gitPush(force: .exactly(.force), branch: "main")) == RuleExamples.Set(
            covered: ["git push --force origin main", "git push -f origin HEAD:main"],
            untouched: ["git push --force origin feature/login", "git push origin main"]))
    }
}
