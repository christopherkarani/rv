import Foundation
import RVDomain
import Testing
@testable import RVPolicy

/// `shell.rules` in the signed organization policy (F5): rules in the shape
/// of `policy.toml` rules, restrict-only, merged last.
@Suite("Managed shell rules")
struct ManagedShellRulesTests {
    private func decode(_ json: String) -> Result<ManagedPolicy, ManagedPolicyError> {
        ManagedPolicy.decode(Data(json.utf8))
    }

    /// One gitPush rule; `fields` that name a verdict replace the default deny.
    private func rule(_ fields: String) -> String {
        let verdict = fields.contains(#""verdict""#) ? "" : #", "verdict": "deny""#
        return #"{"version": 1, "shell": {"rules": [{"id": "org.git:x", "predicate": "gitPush"\#(verdict)\#(fields)}]}}"#
    }

    @Test func decodesRulesInTheShapeOfPolicyToml() throws {
        let policy = try decode("""
            {"version": 1, "serial": 44, "shell": {"rules": [
              {"id": "org.git:no-force-push-main", "verdict": "deny", "predicate": "gitPush",
               "force": "force", "branch": "main", "english": "No force pushes to main"},
              {"id": "org.fs:ask-rm-rf", "verdict": "ask", "predicate": "filesystemDelete", "recursive": true, "flag_force": true},
              {"id": "org.git:reset-soft", "verdict": "deny", "predicate": "gitReset", "mode": "soft"},
              {"id": "org.git:clean", "verdict": "ask", "predicate": "gitClean"},
              {"id": "org.git:discard", "verdict": "ask", "predicate": "gitDiscardWorktree", "pathspec": "."},
              {"id": "org.fs:mv", "verdict": "ask", "predicate": "filesystemMove"}
            ]}}
            """).get()
        #expect(policy.shell.rules.count == 6)
        #expect(policy.shell.rules[0] == PolicyDocumentRule(
            id: RuleID(rawValue: "org.git:no-force-push-main")!, verdict: .deny,
            predicate: .gitPush(force: .exactly(.force), branch: "main"), english: "No force pushes to main"))
        #expect(policy.shell.rules[1].predicate == .filesystemDelete(recursive: true, force: true))
        #expect(policy.shell.rules[2].predicate == .gitReset(mode: .soft))
        #expect(policy.shell.rules[3].predicate == .gitClean(force: nil, directories: nil))
        #expect(policy.shell.typedRules.allSatisfy { $0.verdict != .allow })
        #expect(try decode(#"{"version": 1, "shell": {}}"#).get().shell == ManagedPolicy.Shell())
        #expect(try decode(#"{"version": 1}"#).get().shell.rules.isEmpty)
    }

    @Test("refuses what would loosen or not parse, naming the field", arguments: [
        (#", "verdict": "allow""#, #""shell.rules[0].verdict": organization rules only tighten; use "deny" or "ask""#),
        (#", "expires_at": 1900000000"#, #""shell.rules[0].expires_at": an organization rule cannot expire; remove it"#),
        (#", "force": "always""#, #""shell.rules[0].force" must be one of force, forceWithLease, none"#),
        (#", "recursive": true"#, #""shell.rules[0].recursive" does not apply to gitPush"#),
        (#", "branch": "  ""#, #""shell.rules[0].branch" must be a non-empty line of text"#),
        (#", "branch": "main\u001b[2J""#, #""shell.rules[0].branch" must be a non-empty line of text"#),
        (#", "colour": "red""#, #"unknown key "colour" in shell.rules[0]"#),
    ])
    func refusals(fields: String, message: String) {
        #expect(decode(rule(fields)) == .failure(ManagedPolicyError(message)), "\(fields)")
    }

    /// A rule naming `verdict` twice could read as deny to one parser and
    /// allow to another; rv refuses the whole document instead.
    @Test func refusesADuplicateKey() {
        let twice = #"{"version": 1, "shell": {"rules": [{"id": "org.git:x", "verdict": "deny", "predicate": "gitPush", "verdict": "allow"}]}}"#
        #expect(decode(twice) == .failure(ManagedPolicyError("policy.json is not a JSON object")))
    }

    @Test func refusesBadIdsPredicatesAndDuplicates() {
        #expect(decode(#"{"version":1,"shell":{"rules":[{"id":"nocolon","verdict":"deny","predicate":"gitReset"}]}}"#)
            == .failure(ManagedPolicyError(#""shell.rules[0].id" "nocolon" is not pack:name, like "org.git:no-force-push""#)))
        #expect(decode(#"{"version":1,"shell":{"rules":[{"id":"org.git:x","verdict":"deny","predicate":"gitRebase"}]}}"#)
            == .failure(ManagedPolicyError(
                #""shell.rules[0].predicate" "gitRebase" is not one rv knows (gitPush, gitDiscardWorktree, gitReset, gitClean, filesystemDelete, filesystemMove)"#)))
        #expect(decode(#"{"version":1,"shell":{"rules":[{"id":"org.git:a","verdict":"deny","predicate":"gitReset"},{"id":"org.git:a","verdict":"ask","predicate":"gitClean"}]}}"#)
            == .failure(ManagedPolicyError(#""shell.rules[1].id" "org.git:a" is used twice"#)))
        #expect(decode(#"{"version":1,"shell":{"rules":[{"id":"org.git:a","verdict":"deny","predicate":"gitReset"},{"id":"org.git:b","verdict":"ask","predicate":"gitReset"}]}}"#)
            == .failure(ManagedPolicyError(#""shell.rules[1]" matches the same commands as shell.rules[0]; merge them"#)))
        #expect(decode(#"{"version":1,"shell":{"rules":{}}}"#) == .failure(ManagedPolicyError(#""shell.rules" must be an array of rule objects"#)))
        #expect(decode(#"{"version":1,"shell":{"deny":[]}}"#) == .failure(ManagedPolicyError(#"unknown key "deny" in shell"#)))
        #expect(decode(#"{"version":1,"shell":{"rules":[{"id":"org.git:a","verdict":"deny","predicate":"gitClean","flag_force":"true"}]}}"#)
            == .failure(ManagedPolicyError(#""shell.rules[0].flag_force" must be true or false"#)))
    }

    /// Merged last, restrict-only: a machine allow cannot loosen an org deny,
    /// and an org rule turns a machine allow into a stop.
    @Test func organizationRulesOnlyTighten() throws {
        let toml = """
            schema_version = 1
            [[rule]]
            id = "typed.git:soft-ok"
            verdict = "allow"
            predicate = "gitReset"
            mode = "soft"
            """
        let document = try PolicyDocumentTOML.parse(toml)
        let machine = document.typedRules(origin: .machine, at: Date())
        let organization = try decode(#"{"version":1,"shell":{"rules":[{"id":"org.git:no-soft-reset","verdict":"deny","predicate":"gitReset","mode":"soft"}]}}"#)
            .get().shell.typedRules
        let merged = TypedRuleStore.merge(builtin: [], machine: machine, repo: [], ceiling: organization)
        #expect(merged.count == 1)
        #expect(merged[0].verdict == .deny)
        #expect(merged[0].id.rawValue == "org.git:no-soft-reset")
    }
}
