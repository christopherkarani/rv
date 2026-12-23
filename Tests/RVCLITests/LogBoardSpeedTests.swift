import Foundation
import Testing
import RVDomain
import RVHistory
import RVPolicy
import RVPresentation
import RVTheme
@testable import RVCLI

/// `rv log` over a week of real-sized traffic answers quickly.
struct LogBoardSpeedTests {
    @Test func aWeekOfSixThousandRowsDrawsQuickly() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rv-log-speed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let home = try #require(HomeDirectory(validating: url.path))
        let log = DecisionLog(configDirectory: RVPolicyPaths.configDirectory(home: home))
        let now = LogCommandTests.now
        let long = "cd ~/CodingProjects/.rv-wave1/combined-1218 && S=$(mktemp -d); swift build > $S/build.log 2>&1; grep -E 'error|warning' $S/build.log | head -40; python3 - <<'E'\nimport json\nprint(json.dumps({'a': 1}))\nE"
        for index in 0..<6_000 {
            let stop = index % 50 == 0
            let record = DecisionRecord(
                time: now.addingTimeInterval(-Double(6_000 - index) * 90), verdict: stop ? .denied : .allowed,
                host: .hook(.claude), tool: .bash, command: long + " # \(index)", cwd: url.path + "/code/rv",
                rule: stop ? "core.git:reset-hard" : nil, session: "s\(index / 400)",
                wouldBe: index % 7 == 0 && stop == false ? DecisionWouldBe(verdict: .denied, rule: "core.filesystem:rm-rf-general") : nil)
            log.append(record, now: now)
        }
        let started = Date()
        let text = try #require(try LogRun.boardOutput(home: home, run: nil, all: false, palette: colorOffPalette, width: 80,
                                                       now: now, calendar: LogCommandTests.utc, observing: true))
        let seconds = Date().timeIntervalSince(started)
        #expect(text.contains("#1"))
        // 20 Dec: 15 s on the Mac, 3.3 s here, when every row was redacted again.
        #expect(seconds < 2, "took \(seconds)s")
    }
}
