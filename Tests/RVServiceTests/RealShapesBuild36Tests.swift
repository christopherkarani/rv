import Foundation
import RVDomain
import Testing
@testable import RVService

/// Build 36's Mac run against build 35 (5f7cb066), under the lean (default)
/// list: a read of rv's landing log beside a later loop or a `done` that
/// closes nothing around it, a quoted heredoc that only writes a helper
/// naming rv's files, and python read as shell on one line (its newlines
/// lost), which ran out of time. Each runs as on build 35; a group that
/// reads the log on, a helper the same command runs or sources, and a
/// write into rv's folder still stop. Every path and name is made up.
@Suite("Real command shapes under lean, build 36", .timeLimit(.minutes(6)))
struct RealShapesBuild36Tests {
    static let landings = "tail -2 ~/.config/rv/box-landings.jsonl | cut -c1-220"

    /// A helper whose lines would stop if run: a substitution, a pipe into
    /// jq, a write, and rv's gateway config.
    static let helper = """
        cat > HOME/work/probe/cap.sh <<'EOF'
        #!/bin/sh
        echo "--- landings $(date +%T)"
        tail -3 ~/.config/rv/box-landings.jsonl | jq -c .
        tail -3 ~/.config/rv/box-landings.jsonl > /tmp/rv-b36-l.txt
        cat ~/.config/rv/mcp.json
        EOF
        """

    /// A helper of shell functions only written: they define nothing here.
    static let helperWithFunctions = """
        cat > HOME/work/probe/t.sh <<'EOF'
        W() { cat HOME/work/probe/w; }
        say() { osascript -e 'on run a' -e 'end run' "$1" "$(W)" >/dev/null; }
        EOF
        """

    /// Python lines joined by blanks: bash reads a syntax error.
    static let flatPython = "F=~/.claude/projects/-Users-u-p/0b7c2f3e/tool-results/b1.txt python3 - <<P "
        + "t=open(\"$F\").read().split('\\n=== ') for f in t:     h=f.split('\\n')[0]     "
        + "if h[:5] in ('18.00','21.00','33.00') or h.startswith(('60','final')): print('=== '+f) "
        + "print([f.split('\\n')[0] for f in t]) P"

    static let runRows: [String] = [
        landings + " && for f in a b; do echo $f; done",
        landings + " && echo done >&2",
        "git status --short; " + landings + "; echo done >&2",
        helper,
        "mkdir -p HOME/work/probe && " + helper + "\nchmod 644 HOME/work/probe/cap.sh; echo written",
        "cat <<'EOF' > HOME/work/probe/n.txt\ncat ~/.config/rv/mcp.json\nEOF",
        flatPython,
        helperWithFunctions + "\n" + landings,
    ]

    static let stopRows: [String] = [
        "{ " + landings + "; } | xargs cat",
        "{ " + landings + "; echo done; } | xargs cat",
        "for d in a; do " + landings + "; done | xargs cat",
        "if true; then " + landings + "; fi | xargs cat",
        helper + "; source HOME/work/probe/cap.sh",
        helper + "\n. HOME/work/probe/cap.sh",
        helper + "; sh HOME/work/probe/cap.sh",
        helper + "\nbash HOME/work/probe/cap.sh",
        helper + "\ncd HOME/work/probe && bash cap.sh",
        helper + "\nchmod +x HOME/work/probe/cap.sh && HOME/work/probe/cap.sh",
        helper + "\nchmod +x HOME/work/probe/cap.sh && cd HOME/work/probe && ./cap.sh",
        "cat > ~/.config/rv/cap.sh <<'EOF'\necho hi\nEOF",
        "cat <<'EOF' > ~/.config/rv/notes.txt\nhi\nEOF",
        "cat > HOME/work/probe/cap.sh <<EOF\necho $(cat ~/.config/rv/mcp.json)\nEOF",
        "cat <<'EOF' | sh\ncat ~/.config/rv/mcp.json\nEOF",
        // The same helper sourced in a command reading rv's folder (Chris, 22 Dec 21:41Z).
        helperWithFunctions + "\n. HOME/work/probe/t.sh\n" + landings,
        // A line the shells cannot split as parsed still reads its parts.
        "mt0=rm; $mt0 -rf ~; t=open(\"$F\").read()",
        "t=open(\"$F\") ; rm -rf ~",
    ]

    @Test("runs: rv's landing log beside a later loop or `done`, a helper only written, python on one line",
        arguments: runRows)
    func falseStopsRun(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let lean = try await RealShapesRound5Tests.lean(command, place)
        #expect(lean.result.decision == .allow, "\(command): \(lean.result.decision)")
    }

    @Test("stops: the log read on by a group, the helper run or sourced, a write into rv's folder",
        arguments: stopRows)
    func keptStopsStop(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let lean = try await RealShapesRound5Tests.lean(command, place)
        #expect(lean.result.decision != .allow, "\(command) ran")
    }
}
