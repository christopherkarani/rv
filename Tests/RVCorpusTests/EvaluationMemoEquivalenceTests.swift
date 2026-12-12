import Foundation
import Testing
import RVDomain
import RVEngine
import RVPacks

/// The memoized door (`EvaluationMemo`) returns the same `EvaluationResult`
/// as the reference door that derives every step afresh, on every corpus
/// command: one pass, the shell door's two passes sharing one memo (typed,
/// then alias-resolution), and a memo reused by a later identical call.
@Suite("Evaluation memo equivalence")
struct EvaluationMemoEquivalenceTests {
    static let corpora = [
        "agent-parse-stress.json", "all-packs-allow.json", "catalog-deny-stress.json", "deny.json",
        "door-bypass.json", "false-positive-stress.json", "lift_0_14.json", "mcp-host-config.json",
        "near-miss.json", "pin-overblock-stress.json", "quarantine.json", "skill-table.json",
    ]


    /// A resolution that sends some typed operands to secret paths, as a
    /// symlink would, so the alias pass decides differently from the typed one.
    static let resolution = SecretPathResolution { path in
        if path.hasSuffix("notes") || path.hasSuffix("config.json") { return "~/.ssh/id_rsa" }
        if path.hasPrefix("/tmp/") { return "~/.aws/credentials" }
        return nil
    }

    static let main = GitAnalysisWorld.probed(GitAnalysisContext(
        workingDirectory: WorkingDirectory(validating: "/tmp/repo"), currentBranch: "main"))

    struct Door {
        let harness: StressHarness
        let enabled: [PackID]

        func run(
            _ command: String, secretPaths: SecretPathDecider, memo: inout EvaluationMemo,
            git: GitAnalysisWorld = .unprobed
        ) -> EvaluationResult {
            evaluateWithSemantics(
                EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: enabled),
                packs: harness.packs,
                secretPaths: secretPaths,
                engine: harness.engine,
                compiled: harness.compiled,
                workingDirectory: WorkingDirectory(validating: "/tmp/repo"),
                gitProbe: { _ in git },
                memo: &memo
            )
        }
    }

    static func doors() throws -> [Door] {
        let catalog = try StressHarness.catalog()
        return [
            Door(harness: try StressHarness.dayOne(), enabled: dayOnePackIDs),
            Door(harness: catalog, enabled: uniquePackIDs(dayOnePackIDs + catalog.packs.map(\.id))),
        ]
    }

    @Test(arguments: corpora) func memoizedDoorMatchesReferenceDoor(_ corpus: String) throws {
        let commands = try loadStressCorpus(corpus).compactMap(\.command)
        #expect(commands.isEmpty == false)
        let typed = SecretPathDecider(safety: .strict)
        let aliased = typed.withResolution(Self.resolution)
        var compared = 0
        var mismatches: [String] = []
        for (index, door) in try Self.doors().enumerated() {
            for command in commands {
                for git in index == 0 ? [GitAnalysisWorld.unprobed, Self.main] : [.unprobed] {
                    var reference = EvaluationMemo(enabled: false)
                    let typedReference = door.run(command, secretPaths: typed, memo: &reference, git: git)
                    let aliasedReference = door.run(command, secretPaths: aliased, memo: &reference, git: git)

                    // Both passes on one memo, as the shell door runs them.
                    var shared = EvaluationMemo()
                    let typedShared = door.run(command, secretPaths: typed, memo: &shared, git: git)
                    let aliasedShared = door.run(command, secretPaths: aliased, memo: &shared, git: git)
                    // A later identical call reusing that memo.
                    let typedAgain = door.run(command, secretPaths: typed, memo: &shared, git: git)
                    let aliasedAgain = door.run(command, secretPaths: aliased, memo: &shared, git: git)

                    compared += 1
                    if typedShared != typedReference || typedAgain != typedReference {
                        mismatches.append("typed: \(command)")
                    }
                    if aliasedShared != aliasedReference || aliasedAgain != aliasedReference {
                        mismatches.append("aliased: \(command)")
                    }
                }
            }
        }
        #expect(compared == commands.count * 3)
        #expect(mismatches.isEmpty, "\(mismatches.count) differ, first: \(mismatches.prefix(5))")
    }

    @Test func aMemoNeverCarriesTheResolutionPassIntoTheTypedPass() throws {
        let door = Door(harness: try StressHarness.dayOne(), enabled: dayOnePackIDs)
        let typed = SecretPathDecider()
        var memo = EvaluationMemo()
        let aliased = door.run("cat notes", secretPaths: typed.withResolution(Self.resolution), memo: &memo)
        let typedAfter = door.run("cat notes", secretPaths: typed, memo: &memo)
        #expect(describeDecision(aliased) == "deny core.secrets:id-rsa")
        #expect(typedAfter.decision == .allow)
    }

    @Test func aGitWorldChangeIsJudgedAfresh() throws {
        let door = Door(harness: try StressHarness.dayOne(), enabled: dayOnePackIDs)
        let feature = GitAnalysisWorld.probed(GitAnalysisContext(
            workingDirectory: WorkingDirectory(validating: "/tmp/repo"), currentBranch: "feature"))
        let command = "git push --force"
        var reference = EvaluationMemo(enabled: false)
        let onMain = door.run(command, secretPaths: .dayOne, memo: &reference, git: Self.main)
        let onFeature = door.run(command, secretPaths: .dayOne, memo: &reference, git: feature)
        var memo = EvaluationMemo()
        #expect(door.run(command, secretPaths: .dayOne, memo: &memo, git: Self.main) == onMain)
        #expect(door.run(command, secretPaths: .dayOne, memo: &memo, git: feature) == onFeature)
        #expect(door.run(command, secretPaths: .dayOne, memo: &memo, git: Self.main) == onMain)
    }
}
