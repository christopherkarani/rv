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
}
