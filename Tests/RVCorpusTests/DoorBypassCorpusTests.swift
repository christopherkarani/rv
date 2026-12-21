import Testing
import RVDomain
import RVEngine

/// Deterministic-gate bypass corpus: reserved-word heads, `find -exec`,
/// `xargs`, `nohup`/`doas`, chained wrappers, inline interpreter programs,
/// and git long-option abbreviations. Door only; the pack floor alone
/// allows every deny row here.
@Suite("Door bypass corpus")
struct DoorBypassCorpusTests {
    @Test func denyRowsAreDeniedAtTheDoor() throws {
        let harness = try StressHarness.dayOne()
        let rows = try loadStressCorpus("door-bypass.json").filter { $0.expected == "deny" }
        #expect(rows.isEmpty == false)
        for row in rows {
            guard let command = row.command else { continue }
            let result = door(harness, command)
            guard case .deny = result.decision else {
                Issue.record("\(row.id) must deny, got \(describeDecision(result)): \(command)")
                continue
            }
        }
    }

    @Test func allowRowsStayAllowedAtTheDoor() throws {
        let harness = try StressHarness.dayOne()
        let rows = try loadStressCorpus("door-bypass.json").filter { $0.expected == "allow" }
        #expect(rows.isEmpty == false)
        var flipped: Set<String> = []
        for row in rows {
            guard let command = row.command else { continue }
            let result = door(harness, command)
            if result.decision != .allow {
                flipped.insert("door-bypass.json#\(row.id)")
                guard ShellParseKnownDifferences.doorAllowRowFlips.contains("door-bypass.json#\(row.id)") else {
                    Issue.record("\(row.id) must allow, got \(describeDecision(result)): \(command)")
                    continue
                }
            }
        }
        #expect(ShellParseKnownDifferences.doorAllowRowFlips.subtracting(flipped).isEmpty, "listed but gone: remove them")
    }

    /// The listed flip is the corpus door's missing working directory, not
    /// the brace form: with one, as in a session, both spellings allow.
    @Test func braceCopyAllowsWithAWorkingDirectory() throws {
        let harness = try StressHarness.dayOne()
        let context = FilesystemAnalysisContext(
            workingDirectory: WorkingDirectory(validating: "/repo"),
            repositoryRoot: RepositoryRoot(validating: "/repo"),
            homeDirectory: HomePath(validating: "/isolated-home")
        )
        for command in ["cp f{,.bak}", "cp f f.bak"] {
            let result = evaluateWithSemantics(
                EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
                packs: harness.packs,
                engine: harness.engine,
                compiled: harness.compiled,
                workingDirectory: WorkingDirectory(validating: "/repo"),
                filesystemProbe: { _ in .probed(context) }
            )
            #expect(result.decision == .allow, "\(command): \(describeDecision(result))")
        }
    }

    @Test func selfProtectionRowsAreIndeterminateAtTheDoor() throws {
        let harness = try StressHarness.dayOne()
        let rows = try loadStressCorpus("door-bypass.json").filter { $0.expected == "self-protection" }
        #expect(rows.isEmpty == false)
        for row in rows {
            guard let command = row.command else { continue }
            let result = door(harness, command)
            if result.decision != .indeterminate(.selfProtection) {
                Issue.record("\(row.id) must be self-protection, got \(describeDecision(result)): \(command)")
            }
        }
    }
}

/// Product door with a probed home so `~` deletes classify as home mutations,
/// matching the live filesystem probe.
private func door(_ harness: StressHarness, _ command: String) -> EvaluationResult {
    let context = FilesystemAnalysisContext(
        homeDirectory: HomePath(validating: "/isolated-home")
    )
    return evaluateWithSemantics(
        EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
        packs: harness.packs,
        engine: harness.engine,
        compiled: harness.compiled,
        filesystemProbe: { _ in .probed(context) }
    )
}
