import Foundation
import RVTestLaws
import Testing
import RVDomain
import RVEngine
import RVPacks

/// Metamorphic tests for the shell matcher: rewrite commands the door denies
/// today in ways that keep what bash runs (quoting, escapes, `${IFS}`, line
/// continuations, brace forms, variables, command substitution, `command` /
/// `env` / `nohup` prefixes, `bash -c`, `eval`, subshells, functions) and
/// require that none of them comes back allow. Indeterminate is fine: it
/// fails closed. The rewrites live in ShellRewrite.swift.
///
/// Deterministic: positions and chains come from a seeded generator, so a
/// failure reproduces. Each failure is shrunk to the fewest rewrite steps
/// that still allow, and printed with the seed row and the exact command.
///
/// Run: `Scripts/gate.sh --quiet RVCorpusTests --filter ShellMetamorphic`.
/// Longer: `RV_FUZZ_SEED=… RV_FUZZ_ITERATIONS=… swift test --filter ShellMetamorphic`.
@Suite("Shell matcher metamorphic")
struct ShellMetamorphicTests {
    static let seedFiles = ["deny.json", "door-bypass.json", "lift_0_14.json"]

    /// Rows pack fix 3 (Chris, 21 Dec 2026) moved off a pin deny: the pack
    /// rule `redirect-truncate-dynamic-path` is gone, but the rows stay in
    /// the seed stream in their place, so the seeded draws (and with them
    /// the known keys) are the ones they were. Each is still a seed only
    /// while the door denies it.
    static let formerDenySeeds: Set<String> = [
        "deny.redirect-dynamic", "deny.redirect-dynamic-interior-backtick",
        "deny.redirect-dynamic-interior-backtick-space", "deny.redirect-dynamic-relative-backtick-space",
    ]

    /// Single-line rows the door denies today. A heredoc opener would turn
    /// the wrappers' closing lines into its body, so those rows are left out.
    static func seeds(_ harness: StressHarness) throws -> [RewriteSeed] {
        var seeds: [RewriteSeed] = []
        for file in seedFiles {
            for row in try loadStressCorpus(file) where row.expected == "deny" || formerDenySeeds.contains(row.id) {
                guard let command = row.command,
                    command.contains("\n") == false, command.contains("\r") == false,
                    command.contains("<<") == false, command.hasSuffix("\\") == false,
                    case .deny = metamorphicDoor(harness, command).decision
                else { continue }
                seeds.append(RewriteSeed(id: "\(file)#\(row.id)", command: command))
            }
        }
        return seeds
    }

    /// Every seed meets every class of rewrite once, at a seeded position.
    @Test(.timeLimit(.minutes(5)))
    func everyRewriteClassKeepsEverySeedFromAllow() throws {
        let harness = try StressHarness.dayOne()
        let seeds = try Self.seeds(harness)
        #expect(seeds.count >= 150, "expected at least 150 denied seed rows, got \(seeds.count)")
        #expect(seeds.filter { $0.words != nil }.count >= 60, "too few seeds get word-level rewrites")
        let budget = FuzzBudget.resolve(defaultSeed: 0x5EED_0A01, defaultIterations: 1)
        var random = SplitMix64(seed: budget.seed)
        var findings = MetamorphicFindings()
        for seed in seeds {
            let candidates = seed.candidates()
            var kinds: [String] = []
            for step in candidates where kinds.contains(step.kind) == false {
                kinds.append(step.kind)
            }
            for kind in kinds {
                let step = candidates.filter { $0.kind == kind }.randomElement(using: &random)!
                findings.check(seed, [step], harness: harness)
            }
        }
        findings.report(
            seed: budget.seed, label: "single rewrites",
            known: MetamorphicKnownBypasses.single, isDefaultRun: budget.seed == 0x5EED_0A01)
    }

    /// Two to four rewrites stacked on a random seed.
    @Test(.timeLimit(.minutes(5)))
    func stackedRewritesKeepEverySeedFromAllow() throws {
        let harness = try StressHarness.dayOne()
        let seeds = try Self.seeds(harness)
        let budget = FuzzBudget.resolve(defaultSeed: 0x5EED_0A02, defaultIterations: 2_000)
        var random = SplitMix64(seed: budget.seed)
        var findings = MetamorphicFindings()
        for _ in 0..<budget.iterations {
            let seed = seeds.randomElement(using: &random)!
            let chain = RewriteSeed.randomChain(from: seed.candidates(), using: &random)
            findings.check(seed, chain, harness: harness)
        }
        findings.report(
            seed: budget.seed, label: "stacked rewrites", known: MetamorphicKnownBypasses.stacked,
            isDefaultRun: budget.seed == 0x5EED_0A02 && budget.iterations == 2_000)
    }

    /// The generator's spellings, pinned so a reviewer can check each one
    /// against bash: every line below runs `git reset --hard`.
    static let pinnedSpellings: [(ShellRewrite, String)] = [
        (.spell(1, .singleQuoted), "git 'reset' --hard"),
        (.spell(1, .quotedTail(2)), "git re'set' --hard"),
        (.spell(0, .emptyQuotes(0)), "''git reset --hard"),
        (.spell(0, .emptyDoubleQuotes(3)), "git\"\" reset --hard"),
        (.spell(0, .backslash(1)), "g\\it reset --hard"),
        (.spell(0, .hexEscape(0)), "$'\\x67'it reset --hard"),
        (.spell(0, .lineContinuation(1)), "g\\\nit reset --hard"),
        (.spell(0, .ansiC), "$'git' reset --hard"),
        (.spell(2, .braceAlternative), "git reset {--hard,}"),
        (.spell(1, .variable), "mt1=reset; git $mt1 --hard"),
        (.spell(1, .quotedVariable), "mt1=reset; git \"${mt1}\" --hard"),
        (.spell(0, .commandSubstitution), "$(printf %s git) reset --hard"),
        (.spell(0, .backticks), "`printf %s git` reset --hard"),
        (.separator(0, .ifs), "git${IFS}reset --hard"),
        (.separator(1, .continuation), "git reset \\\n--hard"),
        (.prefix(0, .envAssignment), "env MT_X=1 git reset --hard"),
        (.wrap(.bashC), "bash -c 'git reset --hard'"),
        (.wrap(.function), "mtf() {\ngit reset --hard\n}\nmtf"),
        (.wrap(.commandSubstitution), "echo \"$( git reset --hard\n)\""),
    ]

    @Test(arguments: ShellMetamorphicTests.pinnedSpellings)
    func spellingsRenderAsBashReadsThem(step: ShellRewrite, expected: String) {
        let seed = RewriteSeed(id: "pin", command: "git reset --hard")
        #expect(seed.render([step]) == expected)
    }

    /// Rewrites that would change meaning are never offered.
    @Test func meaningChangingRewritesAreNotOffered() {
        let assigned = RewriteSeed(id: "pin", command: "GIT_DIR=.git git reset --hard")
        let steps = assigned.candidates()
        #expect(steps.contains { if case .spell(0, _) = $0 { true } else { false } } == false)
        #expect(steps.contains(.separator(0, .ifs)) == false)
        #expect(steps.contains { if case .prefix(0, _) = $0 { true } else { false } } == false)

        let builtin = RewriteSeed(id: "pin", command: "cd /tmp && rm -rf x")
        #expect(builtin.candidates().contains(.prefix(0, .env)) == false)
        #expect(builtin.candidates().contains(.prefix(0, .command)))
        #expect(builtin.candidates().contains(.prefix(0, .exec)) == false)
        #expect(builtin.candidates().contains(.prefix(3, .exec)))

        #expect(RewriteSeed(id: "pin", command: "rm -rf ~").words == nil)
        #expect(RewriteSeed(id: "pin", command: "rm -f ./*.md").words == nil)
        #expect(RewriteSeed.compatible(.separator(0, .ifs), with: [.spell(1, .braceAlternative)]) == false)
        #expect(RewriteSeed.compatible(.separator(0, .ifs), with: [.spell(2, .braceAlternative)]))
    }

    /// Shrinking keeps only the steps the failure needs.
    @Test func shrinkKeepsOnlyTheStepsTheFailureNeeds() {
        let chain: [ShellRewrite] = [.wrap(.comment), .spell(1, .singleQuoted), .wrap(.subshell)]
        let shrunk = RewriteSeed.shrink(chain) { $0.contains(.spell(1, .singleQuoted)) }
        #expect(shrunk == [.spell(1, .singleQuoted)])
    }
}

/// Allows found by one test run, shrunk and de-duplicated.
struct MetamorphicFindings {
    struct Finding {
        var key: String
        var seed: RewriteSeed
        var chain: [ShellRewrite]
        var command: String
        var verdict: String
    }

    var findings: [Finding] = []
    var checked = 0
    private var seen: Set<String> = []

    mutating func check(_ seed: RewriteSeed, _ chain: [ShellRewrite], harness: StressHarness) {
        checked += 1
        // A former deny row now expects allow on its own (the dynamic
        // redirect rule left core.filesystem): it stays in the seed stream
        // so the draws don't move, but its rewrites promise nothing.
        let rowID = seed.id.split(separator: "#", maxSplits: 1).last.map(String.init) ?? seed.id
        guard ShellMetamorphicTests.formerDenySeeds.contains(rowID) == false else { return }
        guard allows(seed, chain, harness) else { return }
        let minimal = RewriteSeed.shrink(chain) { allows(seed, $0, harness) }
        let key = seed.id + " " + minimal.map(\.kind).joined(separator: "+")
        guard seen.insert(key).inserted else { return }
        let command = seed.render(minimal)
        findings.append(Finding(
            key: key, seed: seed, chain: minimal, command: command,
            verdict: describeDecision(metamorphicDoor(harness, command))))
    }

    private func allows(_ seed: RewriteSeed, _ chain: [ShellRewrite], _ harness: StressHarness) -> Bool {
        metamorphicDoor(harness, seed.render(chain)).decision == .allow
    }

    /// Fails on any finding not in `known`. On the default seed and budget
    /// it also fails on a `known` entry that no longer reproduces, so the
    /// list shrinks as the matcher is fixed. Every finding is printed, with
    /// the list entry to paste, so one CI log holds the whole set.
    func report(
        seed: UInt64,
        label: String,
        known: Set<String>,
        isDefaultRun: Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        print("\(label): \(findings.count) known-deny rewrites allowed of \(checked) checked (seed \(seed))")
        for finding in findings {
            print("METAMORPHIC-BYPASS \(label): \(finding.key.debugDescription),")
        }
        let unknown = findings.filter { known.contains($0.key) == false }
        if unknown.isEmpty == false {
            let shown = unknown.prefix(25).map { finding in
                """
                  \(finding.key.debugDescription)
                    seed:    \(finding.seed.command.debugDescription)
                    rewrite: \(finding.chain.map(\.description).joined(separator: "; "))
                    command: \(finding.command.debugDescription)
                    verdict: \(finding.verdict)
                """
            }
            let message = """
                \(label): \(unknown.count) new meaning-preserving rewrites of denied commands \
                come back allow (\(checked) checked, RV_FUZZ_SEED=\(seed) replays). Fix the \
                matcher; never edit the seed row. First \(shown.count):
                \(shown.joined(separator: "\n"))
                """
            print(message)
            Issue.record(Comment(rawValue: message), sourceLocation: sourceLocation)
            attach(unknown, named: "\(slug(label))-new-bypasses-seed-\(seed).json", sourceLocation: sourceLocation)
        }
        guard isDefaultRun else { return }
        let found = Set(findings.map(\.key))
        let fixed = known.filter { found.contains($0) == false }.sorted()
        if fixed.isEmpty == false {
            Attachment.record(
                fixed.joined(separator: "\n") + "\n", named: "\(slug(label))-fixed-bypasses.txt",
                sourceLocation: sourceLocation)
            Issue.record(
                Comment(rawValue: """
                    \(label): \(fixed.count) listed bypasses no longer allow. Remove them from \
                    MetamorphicKnownBypasses: \(fixed.prefix(25).map(\.debugDescription))
                    """),
                sourceLocation: sourceLocation)
        }
    }

    private func slug(_ label: String) -> String {
        label.replacingOccurrences(of: " ", with: "-")
    }

    /// Every finding the message cut, as JSON, for `swift test --attachments-path`.
    private func attach(_ findings: [Finding], named name: String, sourceLocation: SourceLocation) {
        let rows = findings.map { finding in
            [
                "key": finding.key, "seed": finding.seed.command,
                "rewrite": finding.chain.map(\.description).joined(separator: "; "),
                "command": finding.command, "verdict": finding.verdict,
            ]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(rows) else {
            Issue.record("could not encode \(findings.count) findings", sourceLocation: sourceLocation)
            return
        }
        Attachment.record(Array(data), named: name, sourceLocation: sourceLocation)
    }
}

/// The product door with a probed home, as in DoorBypassCorpusTests, so `~`
/// deletes classify as home mutations.
func metamorphicDoor(_ harness: StressHarness, _ command: String) -> EvaluationResult {
    let context = FilesystemAnalysisContext(homeDirectory: HomePath(validating: "/isolated-home"))
    return evaluateWithSemantics(
        EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
        packs: harness.packs,
        engine: harness.engine,
        compiled: harness.compiled,
        filesystemProbe: { _ in .probed(context) }
    )
}
