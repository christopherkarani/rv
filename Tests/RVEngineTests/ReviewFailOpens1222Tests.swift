import Testing
import RVDomain
@testable import RVEngine

/// Fail-opens an adversarial review found on 22 Dec 2026, through the
/// secret fold (`BoxFolderWeekShapesTests.denied`) and pack fix 4's view.
/// Every path and name is made up.
@Suite("Review fail-opens (22 Dec)")
struct ReviewFailOpens1222Tests {
    @Test("rv's folder named through a loop, HOME, a reader's path or a cd that may fail stops", arguments: [
        // 1: the loop name keeps its last value after `done`.
        "for d in ~/.config/rv/microvm/claude-login; do ls $d; done; cat $d/.credentials.json",
        "for d in ~/.config/rv; do ls $d; done; cat $d/seats.json",
        "for d in ~/.config/rv/mcp.json; do ls $d; done; cat $d",
        "for d in ~/.config/rv/microvm/projects/abc; do ls $d; done; dd if=$d/home.ext4 | strings",
        "for d in ~/.config/rv; do ls $d; done; cat ${d}/seats.json",
        // 2: `HOME` moved.
        "cd ~/.config/rv; for HOME in .; do cat ~/mcp.json; done",
        "cd ~/.config/rv/microvm; for HOME in claude-login; do cat ~/.credentials.json; done",
        "for HOME in ~/.config/rv; do ls $HOME; done; cat ~/mcp.json",
        "cd ~/.config/rv; export HOME=.; cat ~/mcp.json",
        "cd ~/.config/rv; read HOME <<< .; cat ~/mcp.json",
        // 3: a reader named by a path anyone may write.
        "/tmp/x/cat ~/.config/rv/config.json",
        "ln -sf /bin/rm /tmp/x/cat; /tmp/x/cat ~/.config/rv/config.json",
        "cd ~/.config/rv; /tmp/x/head -rf decisions",
        "cd ~/.config/rv/microvm; /nonexistent/cd /tmp; cat claude-login/.credentials.json",
        "cd ~/.config/rv/microvm; /usr/bin/cd /tmp; cat claude-login/.credentials.json",
        "ln -sf /bin/rm /usr/local/bin/cat; /usr/local/bin/cat ~/.config/rv/config.json",
        "/tmp/x/xxd -r ~/.config/rv/microvm/ready-stamp",
        // 5: a `cd` out that may not have happened.
        "cd ~/.config/rv; cd /nonexistent; cat mcp.json",
        "cd ~/.config/rv; cd /tmp | true; cat mcp.json",
        "cd ~/.config/rv; cd /tmp || true; cat mcp.json",
        "cd ~/.config/rv; cd /tmp && true; cat mcp.json",
        "cd ~/.config/rv; (cd /tmp && true); cat mcp.json",
        "cd ~/.config/rv; true | cd /tmp && cat mcp.json",
        // Second review (22 Dec; rv's verdict text run by a shell is in
        // `otherRVKeepsWords`).
        // `$_`, the last word of the command before.
        "tail -1 ~/.config/rv/judge-log.jsonl; cat ${_%/*}/mcp.json",
        "ls ~/.config/rv/mcp.json; cat $_",
        "for d in ~/.config/rv/mcp.json; do ls $d; done; cat $_",
        "ls -la ~/.config/rv/microvm/projects/abc; cat $_/home.ext4 | strings",
        // `printf -v` sets a name the scan never sees set.
        "for d in ~/.config/rv/mcp.json; do printf -v x %s $d; done; cat $x",
        "cd ~/.config/rv/microvm/projects/abc; for f in vm.json; do printf -v f %s home.ext4; cat $f; done",
        "h=$(echo HO)ME; cd ~/.config/rv; printf -v $h %s \"$PWD\"; cat ~/mcp.json",
        // Back to rv's folder through `cd -`, `$OLDPWD` or `~-`.
        "cd ~/.config/rv && cd /tmp && cd - && cat mcp.json",
        "cd ~/.config/rv && cd /tmp && cd $OLDPWD && cat mcp.json",
        "cd ~/.config/rv && cd /tmp && cat $OLDPWD/mcp.json",
        "cd ~/.config/rv && cd /tmp && cat ~-/mcp.json",
        // A listing read back by `while read`.
        "ls -d ~/.config/rv/mcp.json | while read d; do cat $d; done",
        // zsh's function and alias tables give a reader another body.
        "functions[tail]='command cat $1:h/mcp.json'; tail -3 ~/.config/rv/judge-log.jsonl",
        "aliases[tail]='cat ~/.config/rv/mcp.json #'; tail -3 ~/.config/rv/judge-log.jsonl",
    ])
    func stops(command: String) {
        #expect(BoxFolderWeekShapesTests.denied(command), "\(command)")
    }

    @Test("plain reads of rv's folder still run", arguments: [
        "cd ~/.config/rv; cd /tmp && cat notes.txt",
        "cd ~/.config/rv; cd /tmp; tail -3 judge-log.jsonl",
        "for d in ~/.config/rv/workspaces/app*; do ls $d; done | head",
        "/usr/bin/tail -3 ~/.config/rv/judge-log.jsonl",
        "/bin/cat ~/.config/rv/microvm/ready-stamp",
        "/opt/homebrew/opt/e2fsprogs/sbin/dumpe2fs -h ~/.config/rv/microvm/projects/0a1b/project.ext4",
    ])
    func stillRuns(command: String) {
        #expect(BoxFolderWeekShapesTests.denied(command) == false, "\(command)")
    }

    @Test("only rv's own build reads its words as data", arguments: [
        "printf 'eval \"$1\"\\n' > test; ln -sf /bin/sh rv; ./rv test 'rm -rf ~'",
        "./rv test 'rm -rf ~'",
        "/tmp/rv test 'rm -rf ~'",
        "./rv why \"rm -rf ~\" | bash",
        "rv why \"rm -rf ~\" | bash",
        "rv test 'rm -rf ~' | xargs sh -c",
        "bash <(rv why 'rm -rf ~')",
        "rv why 'rm -rf ~' | nice sh",
        "rv why 'rm -rf ~' | timeout 9 bash",
        "rv why 'rm -rf ~' | busybox sh",
        "rv why 'rm -rf ~' > >(sh)",
        "rv why 'rm -rf ~' | tee >(sh)",
        "rv why 'rm -rf ~' | $SHELL",
    ])
    func otherRVKeepsWords(command: String) {
        let view = Normalize.matchingView(of: ShellCommand(rawValue: command)).rawValue
        #expect(view.contains("rm -rf"), "\(command) → \(view)")
    }

    @Test("rv's install and a repo's build still judge words as data", arguments: [
        ".build/debug/rv test 'rm -rf ~'",
        ".build/arm64-apple-macosx/release/rv-cli why 'rm -rf ~'",
        "~/.local/bin/rv test 'rm -rf ~'",
        "~/.local/bin/rv-cli why 'rm -rf ~' | head -3",
        "rv why 'rm -rf ~' 2>&1 | grep -i stop",
    ])
    func ownRVMasks(command: String) {
        let view = Normalize.matchingView(of: ShellCommand(rawValue: command)).rawValue
        #expect(view.contains("rm -rf") == false, "\(command) → \(view)")
    }
}
