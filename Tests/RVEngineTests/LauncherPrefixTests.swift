import RVDomain
import Testing
@testable import RVEngine

@Suite("launchers taken off a line")
struct LauncherPrefixTests {
    @Test(
        arguments: [
            ("rv run -- git status", "git status"),
            ("rv run git status", "git status"),
            ("rv run --secret A --secret=B -- git commit -m 'a  b'", "git commit -m 'a  b'"),
            ("/usr/local/bin/rv run --all -- npm test", "npm test"),
            ("ls && rv run -- git push; rv run -- npm test", "ls && git push; npm test"),
            ("rv run -- $EDITOR notes.md", "$EDITOR notes.md"),
            ("rv run $OPTIONS git push", "$OPTIONS git push"),
            ("rv run -- sh <<'EOF'\nrv run -- ls\nEOF", "sh <<'EOF'\nrv run -- ls\nEOF"),
            ("rv run -- rv run -- ls", "ls"),
            ("rv run -- npx eslint . --ext .ts", "npx eslint . --ext .ts"),
            ("rv run -- corepack enable && rv run -- npm test", "corepack enable && rv run -- npm test"),
            ("rv run -- python3 -c 'print()'", "python3 -c 'print()'"),
        ])
    func aPlainPrefixIsTakenOff(line: String, started: String) {
        #expect(ShellPipeline.droppingRVRun(line) == started)
    }

    /// Reading these as the command alone could read something the shell
    /// or another program does: the written line is judged.
    @Test(
        arguments: [
            "git status", "rv run", "rv run --help", "rv status", "rv box -- ls",
            "rv run --secret \"A\" -- git push", "rv run --secret $A -- git push", "rv run \"--secret\" A -- git push",
            "rv run --other A -- git push",
            "./rv run -- git push", "/tmp/rv run -- git push", "sudo rv run -- git push",
            "rv run -- cd /tmp/x && rm -rf build", "rv run -- \"cd\" /tmp/x && rm -rf build", "rv run -- eval 'git push'",
            "rv run -- A=b git push", "PATH=/tmp/x:$PATH rv run -- echo 'git push'",
            "rv() { sh -c \"$4\"; }; rv run -- echo 'git push'", "export PATH=/tmp/x:$PATH; rv run -- echo 'git push'",
            "alias rv=sh; rv run -- echo 'git push'", "git() { true; }; rv run -- git push",
        ])
    func anythingElseStaysAsWritten(line: String) {
        #expect(ShellPipeline.droppingRVRun(line) == nil)
    }

    @Test(
        arguments: [
            ("setsid -f git status", "git status"),
            ("/usr/bin/timeout -k 5 60 git status", "git status"),
            ("nohup nice -n 5 stdbuf -oL npm test > out.log", "npm test > out.log"),
            ("rv run -- timeout 5 rv run -- ls", "ls"),
            ("timeout 60 \"git\" push", "\"git\" push"),
            ("caffeinate -i $EDITOR x", "$EDITOR x"),
            ("time -p make && ls", "make && ls"),
            ("chrt 5 make", "make"),
            ("nice -5 make", "make"),
            ("time -f %e make", "make"),
            ("time { make; }", "{ make; }"),
        ])
    func aLauncherThatOnlyStartsIsTakenOff(line: String, started: String) {
        #expect(Self.started(line) == started)
    }

    @Test(
        arguments: [
            "git status", "setsid", "./setsid git push", "/tmp/timeout 5 git push", "timeout \"5\" git push",
            "timeout $T git push", "chrt \"5\" git push", "stdbuf -o \"L\" git push", "setsid --other git push",
            "timeout 60 cd /tmp", "time A=b make", "PATH=/tmp/x:$PATH setsid git push",
            "setsid() { sh -c \"$1\"; }; setsid 'git push'", "alias nohup=sh; nohup git push",
            // These do more than start it, or their own words choose what runs.
            "flock /tmp/l git push", "time -o f git push", "time --out f git push",
            "uv run git push", "xcrun git push", "strace -o f git push", "firejail git push",
            "faketime x git push", "unbuffer git push", "setsid >f git push", "sudo git push", "env git push",
        ])
    func anyOtherLauncherStaysAsWritten(line: String) {
        #expect(Self.started(line) == nil)
    }

    /// The owner's own rule may stop a launcher by its name.
    @Test func withAPackTheOwnerWroteOnlyRVRunIsTakenOff() throws {
        let mine = try #require(PackID(validating: "custom.mine"))
        #expect(Self.started("caffeinate -i make", packs: [.coreGit, mine]) == nil)
        #expect(Self.started("rv run -- caffeinate -i make", packs: [mine]) == "caffeinate -i make")
    }

    private static func started(_ line: String, packs: [PackID] = []) -> String? {
        ShellPipeline.startedCommand(of: EvaluationRequest(command: ShellCommand(rawValue: line), enabledPacks: packs))?.rawValue
    }
}
