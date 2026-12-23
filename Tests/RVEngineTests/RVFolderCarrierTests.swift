import Testing
import RVDomain
@testable import RVEngine

/// `RVFolderReadGate.relaxation`: build 35's rv-folder relaxations apply
/// to any command with no carrier; the ones added on 22 Dec 2026 only
/// where the gate passes too. Every path and name is made up.
@Suite("rv-folder carriers")
struct RVFolderCarrierTests {
    @Test("a carrier turns every relaxation off", arguments: [
        "ls ~/.config/rv/mcp.json; cat $_",
        "tail -1 ~/.config/rv/judge-log.jsonl; cat ${_%/*}/mcp.json",
        "cd ~/.config/rv && cd /tmp && cat $OLDPWD/mcp.json",
        "cd ~/.config/rv && cd /tmp && cat ~-/mcp.json",
        "cd ~/.config/rv && cd /tmp && cat ~+/mcp.json",
        "cd ~/.config/rv && cd /tmp && cd - && cat mcp.json",
        "pushd ~/.config/rv; popd; cat mcp.json",
        "ls -d ~/.config/rv/mcp.json | while read d; do cat $d; done",
        "ls ~/.config/rv | mapfile -t a",
        "ls -d ~/.config/rv/* | xargs cat",
        "ls ~/.config/rv | nice xargs cat",
        "printf -v x %s ~/.config/rv/mcp.json; cat $x",
        "eval cat ~/.config/rv/mcp.json",
        "source /tmp/lib.sh; tail -3 ~/.config/rv/judge-log.jsonl",
        ". /tmp/lib.sh; tail -3 ~/.config/rv/judge-log.jsonl",
        "exec cat ~/.config/rv/judge-log.jsonl",
        "exec 3< ~/.config/rv/mcp.json; tail -3 ~/.config/rv/judge-log.jsonl",
        "functions[tail]='cat ~/.config/rv/mcp.json'; tail -3 ~/.config/rv/judge-log.jsonl",
        "alias tail=cat; tail -3 ~/.config/rv/judge-log.jsonl",
        "tail() { cat ~/.config/rv/mcp.json; }; tail -3 ~/.config/rv/judge-log.jsonl",
        "function tail { cat x; }; tail -3 ~/.config/rv/judge-log.jsonl",
        "HOME=/tmp tail -3 ~/.config/rv/judge-log.jsonl",
        "export CDPATH=~/.config/rv; cd microvm; cat x",
        "declare IFS=/; tail -3 ~/.config/rv/judge-log.jsonl",
        "cat <(cat ~/.config/rv/mcp.json)",
        "x=$(echo ~/.config/rv/mcp.json); tail -3 ~/.config/rv/judge-log.jsonl; cat $x",
        "x=`echo $_`; tail -3 ~/.config/rv/judge-log.jsonl",
        "f=~/.config/rv/judge-log.jsonl; tail -3 $f; cat ${f%/*}/mcp.json",
        "bash -c 'ls ~/.config/rv/mcp.json; cat $_'",
        "rv why 'rm -rf ~' | nice sh",
        "rv why 'rm -rf ~' | timeout 9 bash",
        "rv why 'rm -rf ~' | busybox sh",
        "rv why 'rm -rf ~' | $SHELL",
        "rv why 'rm -rf ~' | tee >(sh)",
        "rv why 'rm -rf ~' > >(sh)",
        "rv why 'rm -rf ~' > /tmp/a.sh; sh /tmp/a.sh",
        "rv why 'rm -rf ~' | awk '{system($0)}'",
        "rv why 'rm -rf ~' |\n  sh",
    ])
    func carriers(command: String) {
        #expect(RVFolderReadGate.carrier(in: command), "\(command)")
        #expect(RVFolderReadGate.relaxation(command) == .none, "\(command)")
    }

    /// A long quoted word, or a long run of blanks, is read in one pass:
    /// the patterns' `\s*` once tried every blank against the rest.
    static let longWord: String = {
        let words: [String] = (0..<20_000).map { "w\($0)" }
        return "grep '" + words.joined(separator: " ") + "' notes.txt"
    }()
    static let longBlanks: String = "echo" + String(repeating: " ", count: 100_000) + "x"
    static let longMixedBlanks: String = "echo" + String(repeating: " \t\n", count: 30_000) + "x"

    @Test("a long quoted word or run of blanks is read quickly", arguments: [longWord, longBlanks, longMixedBlanks])
    func longBlankRuns(command: String) {
        let clock = ContinuousClock()
        var found = true
        let took = clock.measure { found = RVFolderReadGate.mayReadListingBack(command) }
        #expect(found == false)
        #expect(took < .seconds(2), "\(took)")
        #expect(RVFolderReadGate.mayReadListingBack(command + "; while read d; do cat $d; done"))
    }

    @Test("no carrier: build 35's relaxations", arguments: [
        "H=$(git rev-parse --short=9 HEAD); echo \"(now) $H\"; tail -2 ~/.config/rv/box-landings.jsonl | cut -c1-220",
        "echo \"pids: [$(pgrep -x rvd | tr '\\n' ' ')]\"; tail -3 ~/.config/rv/hook-misses.jsonl",
        "rv doctor 2>&1; tail -3 ~/.config/rv/hook-misses.jsonl",
        "tail -3 ~/.config/rv/judge-log.jsonl; rv log --json | python3 -I -c 'import json'",
        "exec </dev/null; tail -3 ~/.config/rv/judge-log.jsonl",
        "git status; rv why 'rm -rf ~'",
    ])
    func older(command: String) {
        #expect(RVFolderReadGate.carrier(in: command) == false, "\(command)")
        #expect(RVFolderReadGate.relaxation(command) == .older, "\(command)")
    }

    @Test("the gate passes: every relaxation", arguments: [
        "tail -3 ~/.config/rv/judge-log.jsonl",
        "tail -8 ~/.config/rv/decisions/$(date -u +%F).jsonl | cut -c1-330",
        "rv why 'rm -rf ~' 2>&1 | grep -i stop",
        // A newline after `|` continues the pipeline.
        "du -sh ~/.config/rv/microvm/* 2>/dev/null |\n  sort |\n  head",
    ])
    func all(command: String) {
        #expect(RVFolderReadGate.relaxation(command) == .all, "\(command)")
    }

    @Test("a pipe with nothing after it, even over lines, does not pass the gate", arguments: [
        "tail -3 ~/.config/rv/judge-log.jsonl |",
        "tail -3 ~/.config/rv/judge-log.jsonl |\n",
        "tail -3 ~/.config/rv/judge-log.jsonl |\n; cat x",
    ])
    func danglingPipe(command: String) {
        #expect(RVFolderReadGate.allows(command) == false, "\(command)")
    }

    @Test("build 35 reads run with a substitution or another program around them", arguments: [
        "H=$(git rev-parse --short=9 HEAD); echo \"(now) $H\"; tail -2 ~/.config/rv/box-landings.jsonl | cut -c1-220",
        "rv doctor 2>&1; echo \"exit $?\"; tail -3 ~/.config/rv/hook-misses.jsonl",
        "rm -rf /tmp/rv-sanity9; rv status | head -3; shasum -a 256 ~/.config/rv/config.json",
        "git status; cd ~/.config/rv; ls -la; tail -3 judge-log.jsonl",
    ])
    func olderReadsRun(command: String) {
        #expect(BoxFolderWeekShapesTests.denied(command) == false, "\(command)")
    }

    @Test("reads added on 22 Dec need the gate", arguments: [
        "git status; cat ~/.config/rv/microvm/ready-stamp",
        "git status; tail -3 ~/.config/rv/runtime-sessions.jsonl",
        "git status; tail -8 ~/.config/rv/decisions/$(date -u +%F).jsonl",
        "git status; /usr/bin/tail -3 ~/.config/rv/judge-log.jsonl",
        "git status; for d in ~/.config/rv/workspaces/app*; do ls $d; done",
    ])
    func newReadsNeedGate(command: String) {
        #expect(BoxFolderWeekShapesTests.denied(command), "\(command)")
    }

    @Test("pack fix 4 with no carrier keeps a bare rv's words as data", arguments: [
        "git status; rv why 'rm -rf ~'",
        "git fetch -q origin x && git log --oneline HEAD..FETCH_HEAD; rv why 'rm -rf ~'",
    ])
    func olderPackFix4(command: String) {
        let view = Normalize.matchingView(of: ShellCommand(rawValue: command)).rawValue
        #expect(view.contains("rm -rf") == false, "\(command) → \(view)")
    }

    @Test("pack fix 4 without the gate reads a path head's words as a command", arguments: [
        "git status; .build/debug/rv test 'rm -rf ~'",
    ])
    func newHeadsNeedGate(command: String) {
        let view = Normalize.matchingView(of: ShellCommand(rawValue: command)).rawValue
        #expect(view.contains("rm -rf"), "\(command) → \(view)")
    }

    /// Lean reads a stopped line's parts alone; rv's words carried on are a
    /// command only on the whole line, so its parts may not decide.
    @Test("rv's verdict words carried on to another program", arguments: [
        ("rv why 'rm -rf ~' | $SHELL", true),
        ("rv why 'rm -rf ~' | \"${SHELL}\"", true),
        ("rv test 'git reset --hard' | $SH", true),
        ("rv why 'rm -rf ~' | nice sh", true),
        ("rv why 'rm -rf ~' | less", false),
        ("rv why 'rm -rf ~'", false),
        ("echo hi | $SHELL", false),
        ("ls -d ~/.config/rv/* | xargs cat", false),
    ])
    func carriesRVVerdict(command: String, carried: Bool) {
        #expect(RVFolderReadGate.carriesRVVerdict(command) == carried, "\(command)")
    }
}
