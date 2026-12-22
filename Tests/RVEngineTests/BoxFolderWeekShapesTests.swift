import Testing
import RVDomain
@testable import RVEngine

/// Chris, 22 Dec 2026 13:31Z ("Yes, keep only key files"): the shapes a
/// week of box work used to list and read rv's box folders. A loop that
/// lists each box, a `find` that lists or reads inside a log folder, `file`,
/// `sed -n`, `dumpe2fs`/`debugfs` on a project disk, the warm-start stamp,
/// and a revealed `grep -E "a|b";` pattern run; the same shapes reaching a
/// sign-in, a home disk or a write stop. Every path and name is made up.
@Suite("box folder shapes from a week of box work (22 Dec)")
struct BoxFolderWeekShapesTests {
    /// The secret fold of the whole command, as `Evaluate` folds a command
    /// no pack stops (`RVConfigReadShapesTests.denied` also folds each
    /// top-level piece, which `Evaluate` does only behind a pack deny: a
    /// loop's `for d in …` piece alone has no body to judge).
    static func denied(_ command: String) -> Bool {
        let shell = ShellCommand(rawValue: command)
        let folded = SecretPathDecider.dayOne.fold(
            EvaluationResult(outcome: .plain, matchingView: Normalize.matchingView(of: shell)), command: shell)
        if case .deny = folded.outcome { return true }
        return false
    }

    @Test("box listings and reads run", arguments: [
        "cd ~/.config/rv/microvm/projects; for d in */; do echo \"== $d\"; ls -la \"$d\" | tail -n +4 | head -12; done | head -90",
        "cd ~/.config/rv/microvm/projects; find . -name 'vm.json' -exec ls -la {} \\; 2>/dev/null",
        "file ~/.config/rv/microvm/rootfs/* 2>/dev/null | cut -c1-200",
        "cd ~/.config/rv/microvm/projects; for p in 0a1b 2c3d; do echo \"== $p\"; "
            + "/opt/e2/sbin/dumpe2fs -h $p/project.ext4 2>/dev/null | grep -E \"features:|state\"; "
            + "/opt/e2/sbin/debugfs -c -R 'ls -l /' $p/project.ext4 2>/dev/null; done",
        "dumpe2fs -h ~/.config/rv/microvm/projects/0a1b/project.ext4",
        "cd ~/.config/rv/microvm/steps/0123abcd; find . -name '*.jsonl' -newer /tmp/mark -exec cat {} \\;; tmux ls",
        "cd ~/.config/rv/microvm/steps/0123abcd; rv box list",
        "sed -n 330,900p ~/.config/rv/microvm/guest/rv-review",
        "cat ~/.config/rv/microvm/ready-stamp 2>/dev/null | head -c 300",
        "for d in ~/.config/rv/workspaces/app*; do echo \"== $(basename $d)\"; ls -la $d | head -20; done",
    ])
    func listingsRun(command: String) {
        #expect(Self.denied(command) == false, "\(command)")
    }

    @Test("the same shapes stop on sign-ins, home disks and writes", arguments: [
        "cat ~/.config/rv/microvm/claude-login/.credentials.json",
        "cd ~/.config/rv/microvm/projects; for d in */; do cat $d/vm.json; done",
        "cd ~/.config/rv/microvm/projects; for p in 0a1b; do cat $p/home.ext4; done",
        "cd ~/.config/rv/microvm/projects; for p in ../claude-login; do cat $p/.credentials.json; done",
        "cd ~/.config/rv/microvm/projects; for d in */; do ls $d | xargs cat; done",
        "for d in ~/.config/rv/workspaces/app*; do cat $d/home/.claude.json; done",
        "for d in ~/.config/rv/workspaces/app*; do ls $d | xargs cat; done",
        "for d in ~/.config/rv/workspaces/app*; do ls $d > /tmp/x; done",
        "for d in ~/.config/rv/microvm/*; do ls $d; done | xargs cat",
        "cd ~/.config/rv/microvm/projects; find . -name '*.ext4' -exec cat {} \\;",
        "cd ~/.config/rv/microvm/steps/0123abcd; find ../../claude-login -exec cat {} \\;",
        "cd ~/.config/rv/microvm/steps/0123abcd; find . -exec cat {} \\; -exec cat ../../claude-login/.credentials.json \\;",
        "cd ~/.config/rv/microvm/steps/0123abcd; tmux ls; cat ../../claude-login/.credentials.json",
        "cd ~/.config/rv/microvm/steps/0123abcd; find . -exec grep -f../../claude-login/.credentials.json {} \\;",
        "cd ~/.config/rv/microvm/projects/0a1b; grep -E \"a|b\" seats.json",
        "sed -i s/a/b/ ~/.config/rv/microvm/guest/rv-review",
        "sed -n 1w/tmp/x ~/.config/rv/microvm/guest/rv-review",
        "sed -n 1p ~/.config/rv/microvm/projects/0a1b/home-stage/ab/.claude.json",
        "file -C -m /tmp/m ~/.config/rv/microvm/rootfs/abc.ext4",
        "debugfs -w -R 'rm /x' ~/.config/rv/microvm/projects/0a1b/project.ext4",
        "debugfs -R 'dump /etc/passwd /tmp/p' ~/.config/rv/microvm/projects/0a1b/project.ext4",
        "dumpe2fs -h ~/.config/rv/microvm/projects/0a1b/home.ext4",
        "debugfs -c -R 'ls -l /' ~/.config/rv/microvm/projects/0a1b/home.ext4",
        "cp /tmp/x ~/.config/rv/microvm/ready-stamp",
    ])
    func keysStop(command: String) {
        #expect(Self.denied(command), "\(command)")
    }

    /// The secret-scan view shows a quoted search pattern as one word, also
    /// with its `;` glued on (`grep -E "a|b"; done`): its `|` is no pipe.
    @Test("a revealed pattern with its separator glued stays one word")
    func revealedGluedPattern() {
        let view = Normalize.secretScanView(of: ShellCommand(rawValue: "a; cat f | grep -E \"x|y\"; b")).rawValue
        #expect(view == "a; cat f | grep -E x_y; b")
        let file = Normalize.secretScanView(of: ShellCommand(rawValue: "grep k \".env\"; b")).rawValue
        #expect(file == "grep k .env; b")
    }
}
