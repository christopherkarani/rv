import Foundation
import Testing
import RVDomain
@testable import RVEngine

/// Edges of the engine's guards that nothing else pins. Nightly mutation
/// testing removed one guard at a time and every suite stayed green; each
/// row here fails without its guard.
@Suite("guard edges")
struct GuardEdgeTests {
    private static let home = HomePath(validating: "/home/me")
    private static let app = WorkingDirectory(validating: "/home/me/app")

    @Test("stopping rvd", arguments: [
        ("killall -m $X", true), ("systemctl $X", true), ("pkill rvd", true), ("pkill node", false),
        // A pattern rv will not run (a repeated group can take forever) counts as a match.
        ("pkill -f 'zz(ab)+'", true), ("pkill -f 'zz(a|b)?'", true),
        ("pkill -f zz", false),
        // Listing signals, and stopping a job this shell started.
        ("kill -l rvd", false), ("pgrep rvd; kill $$", false), ("pgrep rvd; kill $!", false),
    ])
    func stopsRVD(command: String, stops: Bool) {
        #expect(RVDStopGuard.stopsRVD(command, rvdPIDs: { [] }) == stops)
    }

    @Test("more words than rv scans for a verb count as a stop")
    func tooManyVerbs() {
        let words = (0..<300).map { "w\($0)" }.joined(separator: " ")
        for command in ["launchctl --x \(words)", "systemctl --x \(words)"] {
            #expect(RVDStopGuard.stopsRVD(command, rvdPIDs: { [] }), "\(command.prefix(12))")
        }
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: "rv --x \(words)")))
    }

    @Test("changing rv's installed files", arguments: [
        // A folder rv cannot name may be rv's own.
        ("cd $X && cp x rv", true), ("cd - && cp x rv", true), ("cd \"a b\" && cp x rv", true),
        ("cd . && cp x rv", false), ("cp x rv", false),
        ("rm -rf ~me", true), ("rm -r $XDG_RUNTIME_DIR", true), ("rm ~/.local/bin/{rv", true),
        ("rm -r $X/foo", false),
        // The link could be written through.
        ("ln -s ~/.local/bin/rv /tmp/r; ls /tmp/r", true),
    ])
    func touchesInstall(command: String, touches: Bool) {
        #expect(RVInstallPathGuard.touchesInstall(
            ShellCommand(rawValue: command), home: Self.home, cwd: Self.app) == touches)
    }

    @Test("skipping the commit check", arguments: [
        ("git commit -n", true, false), ("git commit --no-verify", true, false),
        // After `--` it is a file name.
        ("git commit -- -n", false, false),
        ("git config set core.hooksPath x", false, true),
        // No value: git refuses it.
        ("git config set core.hooksPath", false, false),
    ])
    func commitHooks(command: String, skips: Bool, moves: Bool) {
        #expect(SecretsScanGuard.skipsCommitHook(ShellCommand(rawValue: command)) == skips)
        #expect(SecretsScanGuard.movesHooksPath(ShellCommand(rawValue: command)) == moves)
    }

    @Test("a chmod with an empty mode changes nothing, a real one weakens the check", arguments: [
        ("chmod '' .git/hooks", false), ("chmod 000 .git/hooks", true), ("chmod 0 .git/hooks/pre-commit", true), ("chmod a-x .git/hooks", true),
    ])
    func hookModes(command: String, weakens: Bool) {
        #expect(SecretsScanGuard.weakensScan(
            ShellCommand(rawValue: command), home: Self.home, cwd: Self.app) == weakens)
    }

    @Test("a shell opened through more launchers than rv follows counts as opened")
    func deepLaunchersWait() {
        #expect(WaitingShell.isOpened(by: ShellCommand(rawValue: String(repeating: "eval ", count: 9) + "ls")))
        #expect(WaitingShell.isOpened(by: ShellCommand(rawValue: "eval ls")) == false)
        #expect(WaitingShell.isOpened(by: ShellCommand(rawValue: "script -p")) == false)
    }

    @Test("an awk program that pipes both ways runs a program")
    func awkCoprocess() {
        #expect(InlineProgramGuard.requiresJudge(ShellCommand(rawValue: "gawk '{print |& \"sh\"}'")))
    }

    @Test("a wrapper with nothing to run is itself the command", arguments: ["nohup", "nohup --", "doas", "xargs"])
    func bareWrappers(command: String) {
        #expect(unwrapCommand(ShellCommand(rawValue: command)) == .complete(
            UnwrappedCommand(command: ShellCommand(rawValue: command), layers: [])))
    }

    @Test("git subcommands whose new branch has no name are not read as a switch", arguments: [
        "git switch x -c", "git checkout x -b", "git switch -c", "git checkout -b",
    ])
    func missingBranchName(command: String) {
        #expect(analyzeGit(ShellCommand(rawValue: command)) == .unknown)
    }

    @Test("a force push behind an empty case arm is still a force push")
    func emptyCaseArm() {
        #expect(analyzeGit(ShellCommand(rawValue: "case x in a);; b) git push --force;; esac"))
            == analyzeGit(ShellCommand(rawValue: "git push --force")))
        #expect(analyzeGit(ShellCommand(rawValue: "case x in esac; git push --force"))
            == analyzeGit(ShellCommand(rawValue: "git push --force")))
    }

    @Test("a name that is not a shell variable assigns nothing")
    func notAnAssignment() {
        let command = ShellCommand(rawValue: "a-b=1 D=/etc; truncate -s 0 $D/hosts")
        #expect(resolvingLiteralAssignments(command, home: "/home/me") == command)
    }

    @Test("a number a variable holds is written into the arithmetic that uses it", arguments: [
        ("i=5; j=6; echo $((i)) $((j))", "i=5; j=6; echo $((5)) $((6))"),
        ("i=5; i=6; echo $((i))", "i=5; i=6; echo $((i))"),
        ("i=$X; echo $((i))", "i=$X; echo $((i))"),
    ])
    func arithmeticLiterals(command: String, reads: String) {
        #expect(resolvingArithmeticLiterals(ShellCommand(rawValue: command)).rawValue == reads)
    }

    /// Each option is the last word, so its value is missing. rv read past
    /// the end of the words when the guard for that went away.
    @Test("an option whose value is missing is read to the end", arguments: [
        "git -c", "git config $X", "git config set", "git config rename-section x", "grep -e", "grep --regexp",
        "sed -e", "sed 'y' f", "awk", "trap", "pkill -u", "curl -o", "tar --checkpoint", "echo $'\\", "python3 rv",
        "python3 -Ic", "bash -xc", "echo x | bash -xc", "echo x | python3 -Ic", "echo x | ruby -e",
    ])
    func missingValues(command: String) {
        let shell = ShellCommand(rawValue: command)
        let context = FilesystemAnalysisContext(workingDirectory: Self.app, homeDirectory: Self.home)
        _ = runsOpaqueProgram(shell)
        _ = unwrapCommand(shell)
        _ = analyzeGit(shell)
        _ = analyzeFilesystem(shell, context: context)
        _ = SelfProtectionGuard.weakensPolicy(shell)
        _ = SecretsScanGuard.weakensScan(shell, home: Self.home, cwd: Self.app)
        _ = readOnlySedScripts(in: command)
        _ = readOnlyGrepPatterns(in: command)
        _ = resolvingAnsiCQuotes(shell)
        _ = RVDStopGuard.stopsRVD(command, rvdPIDs: { [] })
    }

    @Test("more hidden commands than rv judges leaves the answer open")
    func hiddenCommandBudget() {
        func body(_ count: Int) -> ShellCommand {
            ShellCommand(rawValue: "cat <<EOF\n" + (0..<count).map { "$(echo \($0))" }.joined() + "\nEOF")
        }
        #expect(hiddenCommands(of: body(3))?.commands.count == 3)
        #expect(hiddenCommands(of: body(HiddenCommandBudget.judgements + 10)) == nil)
    }

    @Test("a shell's input is commands only when no option gives it some", arguments: [
        ("bash -o pipefail -c 'cat'", 0), ("bash -euo pipefail -c 'cat'", 0), ("bash +e -c 'cat'", 0),
        ("bash", 1), ("bash -o pipefail", 1), ("bash -o pipefail -s c", 1),
    ])
    func shellInputBehindOptions(shell: String, commands: Int) {
        #expect(hiddenCommands(of: ShellCommand(rawValue: "\(shell) <<'E'\nls\nE"))?.commands.count == commands)
    }

    @Test("a patch names the file it changes")
    func patchedFile() {
        let patch = "apply_patch <<'EOF'\n*** Begin Patch\n*** Update File: .git/config\n@@\n-a\n+b\n*** End Patch\nEOF"
        let context = FilesystemAnalysisContext(workingDirectory: Self.app, homeDirectory: Self.home)
        #expect(PatchedFile.named(by: ShellCommand(rawValue: patch), in: context).isEmpty == false)
        #expect(PatchedFile.named(by: ShellCommand(rawValue: "ls"), in: context).isEmpty)
    }

    @Test("a comment is kept where rv cannot tell it is one", arguments: [
        "echo \"a `x` b\" # c", "echo \"a # b", "echo $'a # b", "[[ a ]] # b", "cat <<E # b", "echo a <<<b # c",
        "then # b",
    ])
    func keptComments(text: String) {
        #expect(ShellComments.strippingInertComments(text) == nil)
    }

    @Test("a heredoc is a program only when nothing else feeds the command")
    func heredocPrograms() {
        #expect(quotedHeredocProgram("python3 <<'E'\nx\nE") == "x")
        #expect(quotedHeredocProgram("cat y | python3 - <<'E'\nx\nE") == nil)
        #expect(soleQuotedHeredocProgram("cat y | python3 - <<'E'\nx\nE") == "x")
        #expect(soleQuotedHeredocProgram("python3 <<'E' <<<y\nx\nE") == nil)
    }

    @Test("a pipe out of a group is no plain text filter")
    func groupPipes() {
        #expect(SecretPathGuard.pipesOnlyToTextFilter(" | head -1 | wc -l"))
        #expect(SecretPathGuard.pipesOnlyToTextFilter(" | xargs cat") == false)
        #expect(SecretPathGuard.pipesOnlyToTextFilter("; } | xargs cat") == false)
    }

    @Test("a listing hits the secrets guard only when names are guarded too")
    func listedNames() {
        func hits(_ names: Bool) -> Bool {
            var memo = EvaluationMemo()
            return SecretPathGuard.firstHit(
                in: MatchingView("cd x; ls ~/.config/rv"), catalog: .dayOne, includeMetadata: names, memo: &memo) != nil
        }
        #expect(hits(true))
        #expect(hits(false) == false)
    }

    @Test("a spent budget searches nothing")
    func spentBudget() throws {
        struct Plain: PatternEngine {
            func compile(_ pattern: String) throws(PatternCompileError) -> String { pattern }
            func firstMatch(_ compiled: String, in text: String) -> Range<String.Index>? { text.range(of: compiled) }
        }
        var fresh = PatternBudget(), spent = PatternBudget(totalCPU: .zero)
        #expect(Plain().search("rm", in: "ls", budget: &fresh) == .noMatch)
        #expect(Plain().search("rm", in: "ls", budget: &spent) == .exhausted)
        // No attempt left before the git pack's safe pattern: rv has judged nothing.
        let world = try semanticsSampleWorld()
        let result = evaluate(
            EvaluationRequest(
                command: ShellCommand(rawValue: "git status"), enabledPacks: dayOnePackIDs,
                budget: EvaluationBudget(maxPatternAttempts: 0)),
            packs: world.packs, engine: world.engine, compiled: world.compiled)
        #expect(result.decision == .indeterminate(.budgetExhausted))
    }

    @Test("why a command counts as changing rv", arguments: [
        (String(repeating: "env -S ", count: 10) + "env rv", "part of it rv could not follow may run rv"),
        ("$X observe on", "$X may be rv"),
        ("rv observe on", "runs rv observe on"),
    ])
    func causes(command: String, detail: String) {
        #expect(SelfProtectionGuard.cause(ShellCommand(rawValue: command)) == .content(detail))
    }
}
