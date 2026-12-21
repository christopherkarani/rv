import Foundation
import Testing
import RVDomain
@testable import RVEngine

struct ZZMCPProbeTests {
    struct Row: Decodable { let c: String; let tag: String }
    @Test func probe() throws {
        guard let path = ProcessInfo.processInfo.environment["RV_MCP_CASES"] else { return }
        let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        var out = ""
        for row in rows {
            let raw = row.c
            let launched = launchedCommandHeads(raw)
            var r = HostTextReads()
            r.commandsArePlain = commandsMayBeRedefined(raw, launched) == false
            out += "[\(row.tag)] plain=\(r.commandsArePlain)\n"
            var r1 = r; out += "  runMutation=\(launchedRunHostMCPMutation(launched, reads: &r1))\n"
            var b = SpellingBudget()
            out += "  truncOrUnscanned=\(launched.contains(where: { $0.truncated || isUnscannedLaunch($0) })) mayName=\(mayNameHostMCP(raw, budget: &b))\n"
            var r2 = r; out += "  unfollowable=\(hostMCPTextIsUnfollowable(raw, launched, reads: &r2)) hasUnf=\(hasUnfollowableShellText(raw))\n"
            var r3 = r; out += "  carries=\(carriesHostMCPText(launched, reads: &r3, line: raw)) exceeded=\(r3.exceeded) unf=\(r3.unfollowable)\n"
            var r4 = r; out += "  namesMutation=\(hostMCPTextNamesMutation(raw, reads: &r4))\n"
            for l in launched { out += "   L argv=\(l.argv) trunc=\(l.truncated) dyn=\(l.headIsDynamic)\n" }
        }
        try out.write(toFile: path + ".probe.txt", atomically: true, encoding: .utf8)
    }
}
