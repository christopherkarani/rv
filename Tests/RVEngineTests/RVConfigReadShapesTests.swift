import Testing
import RVDomain
@testable import RVEngine

/// SPEC pack fix 1 under the day-one secret catalog: a plain read of rv's
/// own logs runs, from anywhere or from inside rv's config folder (`cd`
/// there first, `<` input, `find -exec ls`), while a token-holding file,
/// any write and anything rv can't read stays `home-rv-config`. Pack fix 4:
/// a `;` glued to `rv why`'s quoted argument still ends it. Every path and
/// name is made up.
@Suite("rv config folder reads (pack fix 1)")
struct RVConfigReadShapesTests {
    /// The secret fold of the whole command and of each top-level piece,
    /// as `Evaluate` runs them.
    static func denied(_ command: String) -> Bool {
        let decider = SecretPathDecider.dayOne
        for text in [command] + splitTopLevel(command) {
            let shell = ShellCommand(rawValue: text)
            let folded = decider.fold(
                EvaluationResult(outcome: .plain, matchingView: Normalize.matchingView(of: shell)), command: shell)
            if case .deny = folded.outcome { return true }
        }
        return false
    }

    @Test("plain reads of rv's logs run", arguments: [
        "wc -l < ~/.config/rv/judge-log.jsonl",
        "tail -3 ~/.config/rv/judge-log.jsonl < /dev/null | cut -c1-80",
        "cd ~/.config/rv; tail -2 judge-log.jsonl",
        "cd ~/.config/rv && ls -la && wc -l judge-log.jsonl | sort -n",
        "cd ~/.config/rv; grep -c allow judge-log.jsonl; cd /tmp; ls",
        "cd /Users/u/.config/rv; head -1 judge-log.jsonl | grep -v x",
        "find ~/.config/rv/box-runs -type f -exec ls -l {} +",
        "find ~/.config/rv/box-runs -name '*.log' -exec ls -l {} \\;",
        "ls ~/.config/rv | grep jsonl",
        "rv why \"cat ~/.ssh/id_rsa\"; echo done",
    ])
    func readsRun(command: String) {
        #expect(Self.denied(command) == false, "\(command)")
    }

    @Test("token files, writes and unreadable shapes stop", arguments: [
        "wc -l < ~/.config/rv/seats.json",
        "cat < ~/.config/rv/judge-log.jsonl > ~/.config/rv/config.json",
        "cd ~/.config/rv; cat seats.json",
        "cd ~/.config/rv; grep -rIl x .",
        "cd ~/.config/rv; cat *",
        "cd ~/.config/rv; tail -2 judge-log.jsonl > config.json",
        "cd ~/.config/rv; cd ..; cat rv/seats.json",
        "cd ~/.config/rv && cat $F",
        "cd ~/.config/rv; rm judge-log.jsonl",
        "cd ~/.config/rv; sort -o config.json judge-log.jsonl",
        "cd ~/.config/rv; cat judge-log.jsonl | sh",
        "find ~/.config/rv -type f -exec cat {} \\;",
        "find ~/.config/rv -type f -exec ls -l {} \\; -delete",
        "find ~/.config/rv -type f -exec ls {} \\; -exec cat {} \\;",
        "find ~/.config/rv -type f -exec ls {} ';' -exec cat {} +",
        "ls ~/.config/rv | grep -f ~/.config/rv/seats.json",
        "rv why \"x\"; cat ~/.ssh/id_rsa",
    ])
    func othersStop(command: String) {
        #expect(Self.denied(command), "\(command)")
    }

    /// Chris, 22 Dec 2026 13:31Z ("Yes, keep only key files"): box VM
    /// settings, step logs, disk headers and the runtime session log read.
    @Test("box folders and the runtime session log read (22 Dec)", arguments: [
        "cat /Users/u/.config/rv/microvm/projects/0123456789abcdef/vm.json",
        "jq . /Users/u/.config/rv/microvm/projects/0123456789abcdef/vm.json",
        "tail -5 /Users/u/.config/rv/microvm/steps/0123456789abcdef/.codex~sessions~2026~12~22~rollout-a.jsonl",
        "grep -h use /Users/u/.config/rv/microvm/steps/*/*.jsonl | head",
        "grep -r use /Users/u/.config/rv/microvm/steps",
        "head -c 4096 /Users/u/.config/rv/microvm/projects/0123456789abcdef/project.ext4 | od -c | head",
        "xxd -l 64 /Users/u/.config/rv/microvm/projects/0123456789abcdef/build.ext4",
        "hexdump -C -n 64 /Users/u/.config/rv/microvm/rootfs/abc.ext4",
        "head -c 1024 /Users/u/.config/rv/microvm/projects/0123456789abcdef/project.ext4 | xxd | head",
        "cat /Users/u/.config/rv/microvm/projects/0123456789abcdef/boot/plan",
        "cat /Users/u/.config/rv/microvm/guest/rv-review | head -50",
        "ls -la /Users/u/.config/rv/microvm/projects/0123456789abcdef",
        "ls -R /Users/u/.config/rv/microvm",
        "du -sh /Users/u/.config/rv/microvm/projects/*",
        "ls -la /Users/u/.config/rv/workspaces/app-0123456789abcdef",
        "du -sh /Users/u/.config/rv/workspaces/app-0123456789abcdef/cache",
        "cat /Users/u/.config/rv/workspaces/app-0123456789abcdef/bin/git",
        "tail -8 /Users/u/.config/rv/runtime-sessions.jsonl",
        "jq -c . /Users/u/.config/rv/runtime-sessions.jsonl | tail -3",
        "cd /Users/u/.config/rv; tail -8 runtime-sessions.jsonl",
        "cd /Users/u/.config/rv/microvm/projects/0123456789abcdef; cat vm.json; ls -la",
        "cd /Users/u/.config/rv/microvm/steps/0123456789abcdef && wc -l *.jsonl",
        "python3 -c \"print(open('/Users/u/.config/rv/runtime-sessions.jsonl').read())\"",
    ])
    func boxReadsRun(command: String) {
        #expect(Self.denied(command) == false, "\(command)")
    }

    /// The same day's keeps: box sign-ins, homes, seats, the workspace
    /// session log (its `created` lines carry the workspace host's owner
    /// token), and a recursive read that reaches any of them. Writes there
    /// are the service's (`RealShapesRound4Tests`).
    @Test("box sign-ins, homes, seats and writes still stop (22 Dec)", arguments: [
        "cat /Users/u/.config/rv/microvm/claude-login/.credentials.json",
        "head -c 4096 /Users/u/.config/rv/microvm/projects/0123456789abcdef/home.ext4",
        "strings /Users/u/.config/rv/microvm/projects/0123456789abcdef/home.ext4",
        "cat /Users/u/.config/rv/microvm/projects/0123456789abcdef/home-stage/ab12/copied/.claude.json",
        "cat /Users/u/.config/rv/microvm/projects/0123456789abcdef/seats.json",
        "cat /Users/u/.config/rv/microvm/projects/0123456789abcdef/homecoming/seats/b.bundle",
        "grep -r . /Users/u/.config/rv/microvm/projects/0123456789abcdef/homecoming",
        "cat /Users/u/.config/rv/microvm/unknown/x.json",
        "cat /Users/u/.config/rv/workspaces/app-0123456789abcdef/home/.codex/auth.json",
        "cat /Users/u/.config/rv/workspace-sessions.jsonl",
        "cat /Users/u/.config/rv/microvm/projects/*/vm.json",
        "cat /Users/u/.config/rv/microvm/*/x",
        "grep -r token /Users/u/.config/rv/microvm",
        "grep -r token /Users/u/.config/rv/microvm/projects",
        "grep -rI x /Users/u/.config/rv/workspaces/app-0123456789abcdef",
        "cat /Users/u/.config/rv/microvm/steps/../claude-login/.credentials.json",
        "find /Users/u/.config/rv/microvm -type f -exec cat {} \\;",
        "cd /Users/u/.config/rv/microvm; grep -rI x .",
        "cd /Users/u/.config/rv/microvm/projects/0123456789abcdef; cat home.ext4",
        "xxd /Users/u/.config/rv/microvm/projects/0123456789abcdef/project.ext4 /tmp/out",
        "xxd -r /tmp/x /Users/u/.config/rv/microvm/projects/0123456789abcdef/project.ext4",
    ])
    func boxKeysStop(command: String) {
        #expect(Self.denied(command), "\(command)")
    }
}
