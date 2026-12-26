import Foundation
import RVDomain
import RVPolicy
import Testing
@testable import RVService
import RVHistory

/// Found by replaying 1,179 agent commands from the owner's Mac log
/// (11-12 Dec 2026) through the gate: `rv pause` stopped commands guarding
/// lets run, and guarding stopped plain reads in a folder that is no git
/// repository (an agent started in `~/CodingProjects`).
@Suite("Pause and reads outside a repository", .timeLimit(.minutes(4)))
struct PauseAndReadsReplayTests {
    static let now = Date(timeIntervalSince1970: 1_700_000_000)

    /// Guarding lets these run; the observe floor's unanalyzable rule
    /// stopped them under a pause.
    static let guardAllows = [
        #"f() { grep -q DONE a.log || return 1; }; until f; do sleep 30; done"#,
        #"cd logs; done3() { for f in a.log b.log; do grep -qE "^DONE|Traceback" $f || return 1; done; }; until done3; do sleep 30; done; grep -hE "^DONE|Traceback" *.log"#,
    ]

    @Test("a pause is never stricter than guarding", arguments: guardAllows)
    func pauseNeverStricter(command: String) async throws {
        let place = try Place()
        defer { place.remove() }
        let guarding = await place.apply(command, config: "{}")
        #expect(guarding.decision == .allow, "\(command): \(guarding.decision)")
        let paused = await place.apply(command, config: Self.pause)
        #expect(paused.decision == .allow, "\(command): \(paused.decision)")
    }

    /// Stored watch mode keeps its floor: there the hook steps aside when
    /// rvd is absent, which a pause never does.
    @Test("watch mode keeps the unanalyzable floor", arguments: guardAllows)
    func watchKeepsFloor(command: String) async throws {
        let place = try Place()
        defer { place.remove() }
        let watched = await place.apply(command, config: #"{"guard":{"mode":"observe"}}"#)
        #expect(watched.decision == .indeterminate(.observeUnanalyzable), "\(command): \(watched.decision)")
        let both = await place.apply(command, config: Self.pause(over: #""mode":"observe","#))
        #expect(both.decision == .indeterminate(.observeUnanalyzable), "\(command): \(both.decision)")
    }

    @Test("a read outside any repository runs under the lean list", arguments: [
        "cat /tmp/rv-replay-task.output",
        "cat ~/notes.txt",
        "head -5 ~/notes.txt; echo ===; grep -n error /tmp/rv-replay-task.output",
    ])
    func readOutsideRepoRuns(command: String) async throws {
        let place = try Place()
        defer { place.remove() }
        let lean = await place.apply(command, config: "{}")
        #expect(lean.decision == .allow, "\(command): \(lean.decision)")
        guard command.contains(";") == false else { return }
        let full = await place.apply(command, config: #"{"guard":{"stops":"full"}}"#)
        if case .deny = full.decision {} else { Issue.record("\(command): full must still stop it, got \(full.decision)") }
    }

    @Test("outside a repository, secrets, rv's files and deletes still stop", arguments: [
        "cat ~/.ssh/id_rsa",
        "cat ~/.aws/credentials",
        // Pack fix 1 (build 29): a file holding keys or logins still stops.
        "cat ~/.config/rv/seats.json",
    ])
    func outsideRepoStillStops(command: String) async throws {
        let place = try Place()
        defer { place.remove() }
        let lean = await place.apply(command, config: "{}")
        #expect(lean.decision != .allow, "\(command)")
    }

    static let pause = pause(over: "")

    static func pause(over fields: String) -> String {
        let from = Int(now.timeIntervalSince1970) - 60
        return #"{"guard":{\#(fields)"pause":{"from":\#(from),"until":\#(from + 600)}}}"#
    }

    /// A home whose working folder is no git repository.
    struct Place {
        let home: HomeDirectory
        let cwd: WorkingDirectory

        init() throws {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("rv-pause-reads-\(UUID().uuidString)", isDirectory: true)
            let folder = url.appendingPathComponent("CodingProjects", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "notes".write(to: url.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
            home = try #require(HomeDirectory(validating: url.path))
            cwd = try #require(WorkingDirectory(validating: folder.path))
            try FileManager.default.createDirectory(
                at: RVPolicyPaths.configDirectory(home: home), withIntermediateDirectories: true)
        }

        func apply(_ command: String, config: String) async -> EvaluationResult {
            let file = RVPolicyPaths.configDirectory(home: home).appendingPathComponent("config.json")
            try? config.write(to: file, atomically: true, encoding: .utf8)
            return await GatedEvaluate().apply(
                command: ShellCommand(rawValue: command), cwd: cwd, home: home,
                grants: EphemeralAllowOnceTable(), now: PauseAndReadsReplayTests.now,
                allowlist: { .empty }, host: .hook(.claude))
        }

        func remove() { try? FileManager.default.removeItem(atPath: home.rawValue) }
    }

    /// Build 29 ("Packs are the stop list", Cut: can't-read verdicts): a
    /// program rv cannot read runs on the host and is logged; a pause is
    /// never stricter than guarding.
    @Test("runs on the host stop list (build 29): what rv cannot read, guarding and paused", arguments: [
        #"eval "$(echo bGF1bmNoY3RsIGJvb3RvdXQgZ3VpLzUwMS9kZXYucnYuZXZhbHVhdGU= | base64 -d)""#,
        "x=$(echo bGF1bmNoY3RsIGJvb3RvdXQ= | base64 -d); $x",
    ])
    func cantReadRunsGuardingAndPaused(command: String) async throws {
        let place = try Place()
        defer { place.remove() }
        let guarding = await place.apply(command, config: "{}")
        #expect(guarding.decision == .allow, "\(command): \(guarding.decision)")
        let paused = await place.apply(command, config: Self.pause)
        #expect(paused.decision == .allow, "\(command): \(paused.decision)")
    }

    /// Build 29 (stop list item 3): a delete outside the repository runs
    /// unless it lands on a kept place (`~/notes.txt` is no dotfile).
    @Test("runs on the host stop list (build 29): a delete of a plain file in home", arguments: [
        "rm ~/notes.txt",
        "cat ~/notes.txt; rm ~/notes.txt",
    ])
    func homeDeleteRuns(command: String) async throws {
        let place = try Place()
        defer { place.remove() }
        let lean = await place.apply(command, config: "{}")
        #expect(lean.decision == .allow, "\(command): \(lean.decision)")
    }

    /// Build 29, pack fix 1: a read of a file in rv's config folder that
    /// holds no key or login runs.
    @Test("runs on the host stop list (build 29): a read of rv's config", arguments: [
        "cat ~/.config/rv/config.json",
    ])
    func rvConfigReadRuns(command: String) async throws {
        let place = try Place()
        defer { place.remove() }
        let lean = await place.apply(command, config: "{}")
        #expect(lean.decision == .allow, "\(command): \(lean.decision)")
    }
}
