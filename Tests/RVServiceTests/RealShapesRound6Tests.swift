import Foundation
import RVDomain
import RVPolicy
import Testing
@testable import RVService

/// Round six of real command shapes under the lean (default) list with rv's
/// MCP gateway in use: false stops from a week of build-29 hook logs on a
/// Mac (reads of rv's own logs from inside its config folder, input
/// redirects, `find -exec ls`, a `;` glued to a quoted `rv why` argument,
/// the agent's scratch folder, one-frame `rv term`, reads of rv's install),
/// and the stops each fix must keep (SPEC pack fixes 1, 2 and 4). Every
/// path and name is made up.
@Suite("Real command shapes under lean, round six", .timeLimit(.minutes(6)))
struct RealShapesRound6Tests {
    @Test(
        "runs: reads of rv's logs, rv judging words, and reads of rv's install",
        arguments: [
            "wc -l < ~/.config/rv/judge-log.jsonl",
            "tail -3 ~/.config/rv/judge-log.jsonl < /dev/null | cut -c1-80",
            "cd ~/.config/rv; tail -2 judge-log.jsonl",
            "cd ~/.config/rv && ls -la && wc -l judge-log.jsonl | sort -n",
            "cd ~/.config/rv; ls 2>/dev/null; grep -c allow judge-log.jsonl; cd /tmp; ls",
            "find ~/.config/rv/box-runs -type f -exec ls -l {} +",
            "find ~/.config/rv/box-runs -name '*.log' -exec ls -l {} \\;",
            "ls ~/.config/rv | grep jsonl",
            "rv why \"cat ~/.ssh/id_rsa\"; echo done",
            "rv test 'git reset --hard'; echo \"exit=$?\"",
            "python3 -I /tmp/claude-501/s/x/a.py in.json out.html",
            "~/.local/bin/rv box list; mv .build/a .build/b",
            "rm -rf /tmp/rv-r6-x; ls -l ~/.local/bin/rvd",
            "cmp .build/release/rv ~/.local/bin/rv && echo same",
            "rv term cc8a1 --once",
            "~/.local/bin/rv term A1B2C3D4 --once </dev/null 2>&1 | head -30",
        ]
    )
    func falseStopsRun(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let lean = try await RealShapesRound5Tests.lean(command, place)
        #expect(lean.result.decision == .allow, "\(command): \(lean.result.decision)")
    }

    @Test(
        "stops: token-holding files, writes in rv's folders and MCP config edits",
        arguments: [
            "wc -l < ~/.config/rv/seats.json",
            "cd ~/.config/rv; cat seats.json",
            "cd ~/.config/rv; grep -rIl x .",
            "cd ~/.config/rv; cat *",
            "cd ~/.config/rv; tail -2 judge-log.jsonl > config.json",
            "cd ~/.config/rv; cd ..; cat rv/seats.json",
            "cd ~/.config/rv && cat $F",
            "cd ~/.config/rv; rm judge-log.jsonl",
            "find ~/.config/rv -type f -exec cat {} \\;",
            "find ~/.config/rv -type f -exec ls -l {} \\; -delete",
            "ls ~/.config/rv | grep -f ~/.config/rv/seats.json",
            "rv why \"x\"; rm -rf ~",
            "rv why 'x' ; claude mcp add y -- z",
            "/tmp/claude-501/s/claude mcp add x -- y",
            "f=~/.local/bin/rvd; rm $f",
            "cmp a ~/.local/bin/rv-cli; cp a ~/.local/bin/rv-cli",
            "find ~/.local -name rvd -exec rm {} +",
            "rv term cc8a1",
        ]
    )
    func stillStops(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let lean = try await RealShapesRound5Tests.lean(command, place)
        #expect(lean.result.decision != .allow, "\(command) ran")
    }
}
