import Testing
import RVDomain
import RVEngine

/// The resolved spelling only tightens the door: a command whose spelled-out
/// form the door does not allow is not allowed, and a spelling the door
/// can't resolve is indeterminate, never a silent allow.
@Suite("Resolved spelling at the door")
struct ResolvedSpellingDoorTests {
    @Test(arguments: [
        // Five or more brace alternatives.
        "{rm,-r,-f,--,~}",
        // Eval payloads are resolved again, and found after command/builtin.
        "eval 'r\\m -rf ~'",
        "eval '{rm,-rf,~}'",
        "eval eval 'r\\m -rf ~'",
        "builtin eval 'rm -rf ~'",
        "command eval 'r\\m -rf ~'",
    ])
    func spelledOutDeletesAreNotAllowed(command: String) throws {
        let harness = try StressHarness.dayOne()
        let packOnly = evaluate(
            EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
            packs: harness.packs, engine: harness.engine, compiled: harness.compiled
        )
        for result in [resolvedDoor(harness, command), packOnly] {
            #expect(result.decision != .allow, "\(command): \(describeDecision(result))")
        }
    }

    /// What the door judges for those: the code bash runs, tilde unquoted.
    @Test(arguments: [
        ("{rm,-r,-f,--,~}", "rm -r -f -- ~"),
        ("{rm,-rf,~/x}", "rm -rf ~/x"),
        ("eval '{rm,-rf,~}'", "{ rm -rf ~\n}"),
        ("eval eval 'r\\m -rf ~'", "{ { rm -rf ~\n}\n}"),
        ("eval rm -rf ~/x", "{ rm -rf ~/x\n}"),
        ("builtin eval 'rm -rf ~'", "{ rm -rf ~\n}"),
        ("echo a{~,b}", "echo 'a~' ab"),
    ])
    func resolvedSpellingIsTheCodeBashRuns(command: String, resolved: String) {
        #expect(ShellPipeline.spellingResolution(of: command) == .text(resolved))
    }

    /// An indeterminate from the spelled-out form stands: self-protection
    /// is not dropped because only the written form allowed.
    @Test func spelledOutSelfProtectionStands() throws {
        let harness = try StressHarness.dayOne()
        let result = resolvedDoor(harness, "{rv,packs,disable,core.git}")
        #expect(result.decision == .indeterminate(.selfProtection), "\(describeDecision(result))")
    }

    /// More brace readings than the splice takes: rv can't see what runs.
    @Test func unresolvableSpellingIsIndeterminate() throws {
        let harness = try StressHarness.dayOne()
        let command = "echo {a,b,c,d}{a,b,c,d}{a,b,c,d}{a,b,c,d}{a,b,c,d}"
        #expect(ShellPipeline.spellingResolution(of: command) == .unreadable)
        let result = resolvedDoor(harness, command)
        guard case .indeterminate = result.decision else {
            Issue.record("must be indeterminate, got \(describeDecision(result))")
            return
        }
    }

    /// Plain spellings resolve to nothing and cost no second scan.
    @Test func plainCommandsHaveNoResolvedSpelling() {
        for command in ["git push origin main", "ls -la", "echo \"$HOME\"", "eval \"$(ssh-agent -s)\""] {
            #expect(ShellPipeline.spellingResolution(of: command) == .none, "\(command)")
        }
    }
}

private func resolvedDoor(_ harness: StressHarness, _ command: String) -> EvaluationResult {
    let context = FilesystemAnalysisContext(homeDirectory: HomePath(validating: "/isolated-home"))
    return evaluateWithSemantics(
        EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
        packs: harness.packs,
        engine: harness.engine,
        compiled: harness.compiled,
        filesystemProbe: { _ in .probed(context) }
    )
}
