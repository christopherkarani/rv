import Testing
import RVDomain
@testable import RVEngine

/// Matcher false stops from a week of agent work (week 28, groups B4 to
/// B8), each beside the nearby danger that must still stop. Every path and
/// name is made up.
@Suite("Matcher week shapes")
struct MatcherWeekShapesTests {
    // MARK: B4: a log named with a date the shell prints at run time

    @Test("a run-time date in a log name reads as that log", arguments: [
        "tail -8 ~/.config/rv/decisions/$(date -u +%F).jsonl | cut -c1-200",
        "tail -8 ~/.config/rv/decisions/$(date +%Y-%m-%d).jsonl",
        "tail -8 ~/.config/rv/decisions/$(date -u '+%Y-%m-%d').jsonl",
        "cd ~/.config/rv/decisions && tail -3 $(date +%F).jsonl",
        "cd ~/.config/rv/decisions; wc -l $(date -u +%F).jsonl | head",
    ])
    func runTimeDateReads(command: String) {
        #expect(RVConfigReadShapesTests.denied(command) == false, "\(command)")
    }

    @Test("a run-time date never hides a key file, a write or another command", arguments: [
        "cat ~/.config/rv/$(date +%F)/../seats.json",
        "tail ~/.config/rv/decisions/$(date -r ~/.config/rv/seats.json +%F).jsonl",
        "tail ~/.config/rv/decisions/$(date +%F; cat ~/.config/rv/seats.json)",
        "tail ~/.config/rv/$(date +%a)seats.json",
        "tail ~/.config/rv/decisions/$(date -u +%F).jsonl > ~/.config/rv/config.json",
        "cd ~/.config/rv/decisions && cat $(date +%F).jsonl ../seats.json",
        "cd ~/.config/rv/decisions && rm $(date +%F).jsonl",
    ])
    func runTimeDateKeepsStops(command: String) {
        #expect(RVConfigReadShapesTests.denied(command), "\(command)")
    }

    @Test("only a date that prints digits is written out")
    func datesWrittenOut() {
        #expect(SecretPathGuard.writingRunTimeDates("a/$(date +%F).x") == "a/00000000000.x")
        #expect(SecretPathGuard.writingRunTimeDates("a/$(date -u +%H:%M).x") == "a/" + String(repeating: "0", count: 17) + ".x")
        for kept in ["a/$(date).x", "a/$(date +%A).x", "a/$(date -d x +%F).x", "a/$(date +%F; ls).x", "a/$(dates +%F)"] {
            #expect(SecretPathGuard.writingRunTimeDates(kept) == kept, "\(kept)")
        }
    }

    // MARK: B5: find over rv's folder that only lists names

    @Test("find with grouping after a cd into rv's folder lists names", arguments: [
        "cd ~/.config/rv; find . -type f \\( -name '*.log' -o -name '*.jsonl' \\) -newermt '2026-01-02 03:04' 2>/dev/null | head -30",
        "cd ~/.config/rv && find . \\( -name a -o -name b \\) | head",
    ])
    func findGroupsList(command: String) {
        #expect(RVConfigReadShapesTests.denied(command) == false, "\(command)")
    }

    @Test("find that runs, deletes or writes in rv's folder still stops", arguments: [
        "cd ~/.config/rv; find . \\( -name a \\) -exec cat {} +",
        "cd ~/.config/rv; find . \\( -name a \\) -delete",
        "cd ~/.config/rv; find . -fprint x \\( -name a \\)",
        "cd ~/.config/rv; find . \\( -name a \\) | ( cat seats.json )",
        "cd ~/.config/rv; find . \\( -name a \\) -ok cat {} \\;",
    ])
    func findThatActsStops(command: String) {
        #expect(RVConfigReadShapesTests.denied(command), "\(command)")
    }

    // MARK: B6: read-only rv commands

    @Test("status and help forms of rv read; weakening forms stay rv's own", arguments: [
        ("rv auto status", false),
        ("rv auto status --json", false),
        ("~/.local/bin/rv auto status </dev/null 2>&1 | head -12", false),
        ("rv budget --help --all", false),
        ("rv term --help --all 2>&1 | grep -i once", false),
        ("rv keys --help --all", false),
        ("rv auto off", true),
        ("rv auto status off", true),
        ("rv auto $X", true),
        ("rv budget 20 --help --all", true),
        ("rv uninstall --all", true),
        ("rv allow-once mint rm x --help --all", true),
        ("rv term --all --help --all", true),
    ])
    func readOnlyForms(command: String, flagged: Bool) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)) == flagged, "\(command)")
    }

    // MARK: B7: rv's dev build named by its path

    @Test("rv by its path: the quoted command of test and why is data", arguments: [
        ".build/debug/rv test --json 'rm -rf ~/x'",
        ".build/release/rv-cli why \"git reset --hard\" --json",
        "/Users/u/code/rv/.build/debug/rv why 'git clean -fdx'",
        "rv-cli why 'git reset --hard'",
    ])
    func pathHeadMasks(command: String) {
        let view = Normalize.matchingView(of: ShellCommand(rawValue: command)).rawValue
        for words in ["rm -rf", "reset --hard", "push --force", "clean -fdx"] {
            #expect(view.contains(words) == false, "\(command) → \(view)")
        }
    }

    @Test("a dynamic head, another name, or rv redefined keeps the words", arguments: [
        "$X/rv test 'rm -rf ~/x'",
        ".build/debug/rvx test 'rm -rf ~/x'",
        ".build/$B/rv test 'rm -rf ~/x'",
        "rv-cli() { sh -c \"$2\"; }; rv-cli test 'rm -rf ~/x'",
        "PATH=/tmp/x:$PATH; .build/debug/rv test 'rm -rf ~/x'",
        // Review of 22 Dec (flips/review-1222.md): only rv's install path and
        // a repo's build count, and only with nothing in the command able to
        // put another program there.
        "./rv-cli why 'rm -rf ~/x'",
        "./rv test 'rm -rf ~/x'",
        "/tmp/rv test 'rm -rf ~/x'",
        "/tmp/.build/debug/rv test 'rm -rf ~/x'",
        "ln -sf /bin/sh .build/debug/rv; .build/debug/rv test 'rm -rf ~/x'",
        "cp /bin/sh .build/debug/rv && .build/debug/rv test 'rm -rf ~/x'",
        "chmod +x .build/debug/rv; .build/debug/rv test 'rm -rf ~/x'",
        "printf x > .build/debug/rv; .build/debug/rv test 'rm -rf ~/x'",
        "rv why 'rm -rf ~/x' | bash",
        ".build/debug/rv why 'rm -rf ~/x' | sh",
        "sh -c \"$(rv why 'rm -rf ~/x')\"",
    ])
    func otherHeadsKeepWords(command: String) {
        let view = Normalize.matchingView(of: ShellCommand(rawValue: command)).rawValue
        #expect(view.contains("rm -rf"), "\(command) → \(view)")
    }

    @Test("rv by its path that weakens rv is rv's own", arguments: [
        ".build/debug/rv uninstall",
        "./rv-cli packs disable core.git",
        ".build/release/rv auto off",
    ])
    func pathHeadWeakens(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)), "\(command)")
    }

    // MARK: B8: a variable whose name ends another word

    @Test("a name that ends another word (`cd` for `d`) still resolves")
    func nameInsideAnotherWord() {
        let resolved = resolvingLiteralAssignments(
            ShellCommand(rawValue: "d=/tmp/a.b; cd \"$d\" && rm -rf \"$d/sub\"; ls \"$d\""), home: "/home/u").rawValue
        #expect(resolved == "d=/tmp/a.b; cd \"/tmp/a.b\" && rm -rf \"/tmp/a.b/sub\"; ls \"/tmp/a.b\"")
    }

    @Test("an option glued to the name may assign it: stays as written", arguments: [
        "d=/tmp/a; printf -vd x; rm -rf $d",
        "d=/tmp/a; wait -npd; rm -rf $d",
        "d=/tmp/a; d=/; rm -rf $d",
    ])
    func gluedOptionStays(command: String) {
        #expect(resolvingLiteralAssignments(ShellCommand(rawValue: command), home: "/home/u").rawValue == command)
    }
}
