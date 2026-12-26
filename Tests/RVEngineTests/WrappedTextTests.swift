import Testing
import RVDomain
@testable import RVEngine

/// Text handed to another shell, judged as a command of its own when a
/// quote in it could hide what runs.
@Suite("Wrapped text")
struct WrappedTextTests {
    @Test(arguments: [
        #"bash -c '"git" reset --hard # note'"#,
        #"bash -c "'git' reset --hard # note""#,
        #"sh -c 'g"i"t reset --hard # note'"#,
        #"bash -c '"git" reset --hard # note' 2>&1 | tail -5"#,
        #"timeout 5 bash -c '"git" reset --hard # note'"#,
        #"echo '"git" reset --hard # note' | bash"#,
        #"for i in 1 2; do bash -c '"git" reset --hard # note'; done"#,
        #"bash -c 'bash -c "\"git\" reset --hard # note"'"#,
        "bash -c 'echo hi # \"\n\"git\" reset --hard'",
        #"bash -c 'git "reset" --hard'"#,
        #"bash -c "g''it reset --hard""#,
        "git reset `printf %s --hard`",
        "git reset $(echo --hard)",
        "cat > a.sh <<'E'\ngit reset --hard\nE\ncat a.sh | sh",
        "cat > a.sh <<'E'\ngit reset --hard\nE\ncat < ./a.sh | tr a a | sudo bash -s",
    ])
    func stops(_ command: String) throws {
        #expect(try runSemanticsDoor(command).decision != .allow, "\(command.debugDescription)")
    }

    @Test(arguments: [
        #"bash -c 'echo "hi" # it is fine'"#,
        #"bash -c '"git" status # note' | tail -3"#,
        ##"bash -c "grep -n '#include' f | head""##,
        ##"git commit -m "fix #12 and 'quotes'""##,
        "cat > a.sh <<'E'\necho hi\nE\ncat a.sh | sh",
        "cat > a.md <<'E'\ngit reset --hard\nE\ncat a.md | wc -l",
        "cat > a.sh <<'E'\ngit reset --hard\nE\ncat a.sh && bash --version",
        "git branch `printf %s topic`",
    ])
    func runs(_ command: String) throws {
        #expect(try runSemanticsDoor(command).decision == .allow, "\(command.debugDescription)")
    }

    /// `time -o` writes its report over the file, like `>`.
    @Test(arguments: [
        ("time -o ~/.zshrc ls", ": > ~/.zshrc"),
        ("/usr/bin/time -ao ~/.zshrc ls", ": >> ~/.zshrc"),
        (#"time -f %e -o "$HOME/.zshrc" ls"#, #": > "$HOME/.zshrc""#),
        ("time -vo~/.zshrc ls", ": > ~/.zshrc"),
        ("time --append --out=~/x ls", ": >> ~/x"),
        ("time --output ~/x ls -o y", ": > ~/x"),
    ])
    func timeWritesItsReport(command: String, write: String) {
        #expect(ShellPipeline.substitutionBodies(of: command) == [write])
    }

    @Test(arguments: ["time ls -o x", "time -p ls", "time -f -o ls", "timeout -k 5 9 ls", "date -o time", "ls # it's"])
    func noReport(command: String) {
        #expect(ShellPipeline.substitutionBodies(of: command) == [])
    }
}
