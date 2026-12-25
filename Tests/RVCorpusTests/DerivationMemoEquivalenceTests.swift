import Testing
import RVDomain
@testable import RVEngine
import RVPacks

/// `DerivationMemo` changes how often a text is scanned and nothing else:
/// the door gives the same whole `EvaluationResult` with the memo, without
/// it, and with one too small to hold the command.
@Suite("Derivation memo equivalence")
struct DerivationMemoEquivalenceTests {
    private static let limits: [DerivationMemo.Limits] = [.init(), .init(entries: 40)]

    private static func judge(_ command: String, by door: EvaluationMemoEquivalenceTests.Door) -> EvaluationResult {
        evaluateWithSemantics(
            EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: door.enabled),
            packs: door.harness.packs,
            secretPaths: SecretPathDecider(safety: .strict),
            engine: door.harness.engine,
            compiled: door.harness.compiled,
            workingDirectory: WorkingDirectory(validating: "/tmp/repo"),
            // Never the clock: a slow run would end one side early.
            patternBudget: PatternBudget(
                totalCPU: .seconds(3_600), perSearchCPU: .seconds(3_600), wallCeiling: .seconds(3_600)))
    }

    /// The commands whose result with a memo differs from the one without.
    private static func differing(_ commands: [String], doors: [EvaluationMemoEquivalenceTests.Door]) -> [String] {
        var differing: [String] = []
        for door in doors {
            for command in commands {
                let nothingKept = Locked(DerivationMemo(limits: .init(entries: 0)))
                let reference = DerivationMemo.$current.withValue(nothingKept) { judge(command, by: door) }
                for limits in limits {
                    let result = DerivationMemo.$current.withValue(Locked(DerivationMemo(limits: limits))) {
                        judge(command, by: door)
                    }
                    if result != reference { differing.append("\(limits.entries) entries: \(command.prefix(200))") }
                }
            }
        }
        return differing
    }

    @Test(arguments: EvaluationMemoEquivalenceTests.corpora)
    func everyCorpusCommandIsJudgedAlike(_ corpus: String) throws {
        let commands = try loadStressCorpus(corpus).compactMap(\.command)
        #expect(commands.isEmpty == false)
        #expect(Self.differing(commands, doors: try EvaluationMemoEquivalenceTests.doors()) == [])
    }

    private static func filled(_ bytes: Int, _ separator: String, _ unit: (Int) -> String) -> String {
        var parts: [String] = [], size = 0, index = 0
        while size < bytes {
            parts.append(unit(index))
            size += parts[index].utf8.count + separator.utf8.count
            index += 1
        }
        return parts.joined(separator: separator)
    }

    static let long: [String] = [
        filled(4_000, " && ") { "echo step\($0) && ls src/dir\($0)" },
        filled(1_500, " && ") { "echo step\($0)" } + " && git reset --hard",
        filled(1_500, "; ") { "V\($0)=$(date +%s)" } + "; rm -rf ~",
        filled(1_500, "\n") { "for f in a\($0) b\($0); do echo \"$f\"; grep -n x src/$f; done" } + "\ncat ~/.ssh/id_rsa",
        "bash -c '" + filled(1_500, " && ") { "echo \($0); ls d\($0)" } + " && git push --force'",
        filled(1_500, "\n") { "cat > f\($0).txt <<'EOF'\nit's \($0)\nEOF" } + "\nbash f1.txt",
        "python3 - <<'EOF'\n" + filled(1_500, "\n") { "print('row \($0)', {\"k\": \($0)})" } + "\nEOF",
        "python3 -c \"" + filled(800, "; ") { "import os; os.system('ls \($0)')" } + "\"",
        "cat > a.md <<EOF\n" + filled(1_000, "\n") { "- item \($0) $(echo \($0))" } + "\nEOF",
        "wc -l " + filled(3_000, " ") { "src/file\($0).tsx" },
        "git commit -m \"" + filled(1_500, "\n") { "- fix \($0); don't break it (see #\($0))" } + "\"",
        String(repeating: "xargs ", count: 40) + "rm -rf /",
        "ls | " + String(repeating: "xargs sudo ", count: 12) + "rm -rf ~",
        String(repeating: "$(echo ", count: 60) + "rm -rf ~" + String(repeating: ")", count: 60),
        String(repeating: "eval $(", count: 9) + "git push --force" + String(repeating: ")", count: 9),
        String(repeating: "( ", count: 200) + "rm -rf ~" + String(repeating: " )", count: 200),
        String(repeating: "\\\n", count: 300) + "git reset --hard",
        String(repeating: "'", count: 401) + "; rm -rf ~",
        String(repeating: "<<A ", count: 150) + "\nA\nrm -rf ~",
        "cat caf\u{E9} && cat cafe\u{301} && rm -rf caf\u{E9} ~ && rm -rf cafe\u{301} ~",
        "cat > caf\u{E9} <<'E'\r\nrm -rf ~\r\nE\r\ncat > cafe\u{301} <<'E'\nrm -rf ~\nE\nsh cafe\u{301}",
        filled(1_200, " && ") { "echo \u{1F468}\u{200D}\u{1F469}\($0)\u{A0}x" } + " && sudo rm -rf /",
        String(repeating: "{a,b}", count: 30) + " {rv,uninstall}",
        String(repeating: "\u{0}", count: 50) + "rm -rf ~",
    ]

    @Test(arguments: long.indices) func aLongOrHostileCommandIsJudgedAlike(_ index: Int) throws {
        #expect(Self.differing([Self.long[index]], doors: [try EvaluationMemoEquivalenceTests.doors()[0]]) == [])
    }
}
