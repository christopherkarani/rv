import Foundation
import RVDomain
import RVHistory
import RVPacks
import RVPolicy
import Testing
@testable import RVService

/// The week `rv protect` leads with, and the check before a tool goes on.
@Suite("packs, the last seven days")
struct PackWeekTests {
    /// A home whose decision log holds `rows`, each some hours old.
    static func home(_ rows: [(hours: Double, fields: [String: String])]) throws -> HomeDirectory {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rv-week-\(UUID().uuidString)")
        let folder = url.appendingPathComponent(".config/rv/decisions")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for (hours, fields) in rows {
            let time = format.string(from: Date().addingTimeInterval(-hours * 60 * 60))
            var row = ["cwd": "~", "host": "claude", "tool": "Bash", "verdict": "allowed", "time": time]
            row.merge(fields) { $1 }
            let file = folder.appendingPathComponent("\(time.prefix(10)).jsonl")
            let old = (try? Data(contentsOf: file)) ?? Data()
            let line = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])
            try (old + line + Data("\n".utf8)).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        return try #require(HomeDirectory(validating: url.resolvingSymlinksInPath().path))
    }

    @Test func countsRealStopsByPack_builtInOnesUnderTheirPack() throws {
        let home = try Self.home([
            (1, ["command": "git reset --hard", "verdict": "denied", "rule": "core.git:reset-hard"]),
            (2, ["command": "git clean -fd", "verdict": "denied", "rule": "builtin.action:working-tree-discard"]),
            (3, ["command": "rm -rf ~/x", "verdict": "denied", "rule": "builtin.action:out-of-repo-write"]),
            (4, ["command": "git status"]),
            (24 * 8, ["command": "git reset --hard", "verdict": "denied", "rule": "core.git:reset-hard"]),
        ])
        let week = PackWeek.load(home: home, watching: false)
        #expect(week.count(in: [.coreGit]) == 2)
        #expect(week.count(in: [.coreFilesystem]) == 1)
        #expect(week.count(of: RuleID(pack: .coreGit, pattern: "clean-force")) == 1)
    }

    @Test func checkFindsWhatATurnedOnPackWouldStop() async throws {
        let docker = PackID(unchecked: "containers.docker")
        let home = try Self.home([
            (1, ["command": "docker system prune -af"]),
            (2, ["command": "docker system prune -af", "host": "codex"]),
            (3, ["command": "docker ps"]),
            (4, ["command": "echo 'docker system prune -af'"]),
            (5, ["command": "git reset --hard"]),
        ])
        // What it finds, not how fast: a cold pack load on a loaded runner
        // took over a minute. The time limit has its own test below.
        let week = await PackWeekCheck.run(home: home, packs: [docker], limit: 60 * 60)
        #expect(week.isComplete)
        #expect(week.finds.map(\.command) == ["docker system prune -af"])
        #expect(week.finds.first?.times == 2)
        #expect(week.count(in: [docker]) == 2)
        #expect(try PacksFacade.effectiveIDs(home: home).contains(docker) == false)
    }

    /// Out of time is said, never "nothing".
    @Test func anUnfinishedCheckIsNotComplete() async throws {
        let home = try Self.home([(1, ["command": "docker ps"])])
        let week = await PackWeekCheck.run(home: home, packs: [PackID(unchecked: "containers.docker")], limit: 0)
        #expect(week.isComplete == false)
    }

    /// `rv protect docker off 1h`: off while it lasts, back by itself, and
    /// `[packs]` never says off.
    @Test func aPausedPackIsBackWhenItsHourEnds() throws {
        let home = try Self.home([])
        let docker = PackID(unchecked: "containers.docker")
        _ = try PacksFacade.enableTightening(home: home, ids: [docker.rawValue])
        let now = Date()
        try PackPauseStore(home: home).save(GuardWindow(startingAt: now, lasting: 60 * 60), for: [docker], by: .testOwner)
        #expect(try PacksFacade.effectiveIDs(home: home, now: now.addingTimeInterval(60)).contains(docker) == false)
        #expect(try PacksFacade.configuredIDs(home: home).contains(docker))
        #expect(try PacksFacade.effectiveIDs(home: home, now: now.addingTimeInterval(60 * 60)).contains(docker))
        // Turning it on ends the hour now.
        _ = try PacksFacade.enableTightening(home: home, ids: [docker.rawValue])
        #expect(try PacksFacade.effectiveIDs(home: home, now: now.addingTimeInterval(60)).contains(docker))
    }

    /// Longer than a day is no window: a hand-edited one reads as closed.
    @Test func aWindowPastADayIsNotOne() throws {
        let home = try Self.home([])
        let now = Int(Date().timeIntervalSince1970)
        try "{\"guard\":{\"packs_off\":{\"core.git\":{\"from\":\(now - 10),\"until\":\(now + 90_000)}}}}".write(
            to: RVPolicyPaths.configDirectory(home: home).appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        #expect(try PacksFacade.effectiveIDs(home: home).contains(.coreGit))
    }
}
