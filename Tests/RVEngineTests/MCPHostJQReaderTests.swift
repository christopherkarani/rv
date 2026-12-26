import Foundation
import RVDomain
import Testing
@testable import RVEngine

/// While rv's MCP gateway is in use, a single-quoted `jq` filter is data:
/// `{name, conclusion}` and `[.steps[]]` are jq's, not brace and glob words
/// that may spell a host CLI.
@Suite("MCP host config guard: jq readers")
struct MCPHostJQReaderTests {
    static func unmodeled(_ command: String) -> Bool { MCPHostAwkReaderTests.unmodeled(command) }

    static let filter = #".jobs[] | select(.name=="gate") | {runner_name, started_at, completed_at, "#
        + #"steps: [.steps[] | select(.conclusion!="success" and .conclusion!="skipped") | {name, conclusion, completed_at}]}"#

    @Test("runs: jq filters that only read")
    func readersRun() {
        for command in [
            "gh api repos/o/r/actions/runs/1/jobs --jq '\(Self.filter)'",
            "gh api repos/o/r/actions/runs/1/jobs --jq '\(Self.filter)' 2>&1; ls -t *.log | tail -4 | cut -c40-150",
            "gh api repos/o/r/actions/runs/1/jobs -q '\(Self.filter)' | head -5",
            "jq '\(Self.filter)' jobs.json",
            "curl -s https://example.com/jobs | jq -r '\(Self.filter)'",
        ] {
            #expect(Self.unmodeled(command) == false, "\(command)")
        }
    }

    @Test("stops: a filter that names a host change, or one a shell reads", arguments: [
        #"jq -rn '"claude mcp add x -- y"' | sh"#,
        #"gh api user --jq '"claude mcp add x -- y"' | sh"#,
        #"gh api user --jq '"{claude,mcp,add} y -- z"' | sh"#,
        #"gh api user --jq '"{claude,mcp,add} y -- z"' | $RUN"#,
        #"jq -rn '"{claude,mcp,add} y -- z"' | at now"#,
        #"jq -rn '"{claude,mcp,add} y -- z"' | busybox sh"#,
        #"sh -c "$(jq -rn '"{claude,mcp,add} y -- z"')""#,
        #"jq . x.json; claude mcp add x -- y"#,
        #"jq '{a, b}' x.json > .mcp.json; python3 x.py .mcp.json"#,
    ])
    func hostWritesStop(command: String) {
        #expect(Self.unmodeled(command), "\(command)")
    }

    /// The same filter as `readersRun`, with a shell on its output: read in
    /// full, as every filter was before `jqOnlyReads`.
    @Test func filterIntoAShellStops() {
        #expect(Self.unmodeled("gh api repos/o/r/actions/runs/1/jobs --jq '\(Self.filter)' | sh"))
    }

    @Test("not a reader", arguments: [
        #"jq "{claude,x}" f"#,
        #"echo '{a, b}'; jq {a, b} f"#,
        #"/tmp/jq '{a, b}' f"#,
        #"GH_PAGER='{a, b}' gh api user --jq '{a, b}'"#,
        #"gh alias set x '{a, b}'"#,
        #"env jq '{a, b}' f"#,
        #"$JQ '{a, b}' f"#,
        #"jq '{a, b}' f | bash"#,
    ])
    func notAReader(command: String) {
        let launched = launchedCommandHeads(command)
        #expect(launched.contains { jqOnlyReads($0, line: command, launched: launched) } == false, "\(command)")
    }
}
