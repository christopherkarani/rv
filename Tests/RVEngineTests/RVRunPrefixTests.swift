import Testing
@testable import RVEngine

@Suite("rv run taken off a line")
struct RVRunPrefixTests {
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
            ("rv run -- rv run -- ls", "rv run -- ls"),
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
}
