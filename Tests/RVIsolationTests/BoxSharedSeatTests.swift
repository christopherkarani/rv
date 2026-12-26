import Foundation
import Testing
@testable import RVIsolation

/// A shared box for parallel agents: seats, branches, relay lanes, the
/// roster, and the way home as a branch. The guest scripts run here with
/// the host's own sh and git, the way the guest runs them.
@Suite("Shared box for parallel agents")
struct BoxSharedSeatTests {
    // MARK: names

    @Test func joiningAgentsGetSeatBranchesTheFirstDoesNot() {
        #expect(BoxAgentSeat.branch(agent: "codex", ordinal: 1) == "rv/codex-1")
        #expect(BoxAgentSeat.branch(agent: "claude", ordinal: 2) == "rv/claude-2")
        #expect(BoxAgentSeat.branch(agent: "claude", ordinal: 0) == nil)
        #expect(BoxAgentSeat.branch(agent: "claude", ordinal: 100) == nil)
        #expect(BoxAgentSeat.branch(agent: "../x", ordinal: 1) == nil)
        #expect(BoxAgentSeat.homeDirectory(home: "/home/rv/", seat: "codex-1") == "/home/rv/.rv-seats/codex-1")
    }

    /// Names that come back from the VM or from disk are checked before
    /// they reach a path, a ref or a line.
    @Test func onlyNamesRvMakesPassAsSeats() {
        for good in ["codex-1", "claude-99", "my_agent-2", "a-b-3"] {
            #expect(BoxAgentSeat.isSeatName(good), "\(good)")
        }
        for bad in [
            "codex", "codex-0", "codex-01", "codex-100", "-1", "Codex-1", "codex-1/../x", "../codex-1", "codex-1\n",
            "codex- 1", "", "codex-", "x/y-1",
        ] {
            #expect(!BoxAgentSeat.isSeatName(bad), "\(bad)")
        }
        #expect(BoxAgentSeat.isSeatBranch("rv/codex-1"))
        #expect(!BoxAgentSeat.isSeatBranch("main"))
        #expect(!BoxAgentSeat.isSeatBranch("rv/codex-1/x"))
        #expect(!BoxAgentSeat.isSeatBranch("refs/heads/rv/codex-1"))
    }

    // MARK: lanes

    @Test func aJoiningRunRelaysOnlyItsNewPortsOnItsLane() {
        #expect(BoxSeatLanes.lanePorts(relayPorts: [5001, 6000, 5002], booted: [4000, 6000]) == [5001, 5002])
        #expect(BoxSeatLanes.relayArguments(relayPath: "/.rv/rv-guest-relay", socketDirectory: "/run/rv", lane: 1, ports: [5001, 5002])
            == ["/.rv/rv-guest-relay", "5001=/run/rv/lane1-0.sock", "5002=/run/rv/lane1-1.sock"])
        #expect(BoxSeatLanes.relayArguments(relayPath: "/r", socketDirectory: "/run/rv", lane: 3, ports: [1]) == nil)
        #expect(BoxSeatLanes.relayArguments(relayPath: "/r", socketDirectory: "/run/rv", lane: 0, ports: [1, 2, 3, 4]) == nil)
        #expect(BoxSeatLanes.relayArguments(relayPath: "/r", socketDirectory: "/run/rv", lane: 0, ports: [0]) == nil)
        #expect(BoxSeatLanes.relayArguments(relayPath: "/r", socketDirectory: "/run/rv", lane: 0, ports: [7, 7]) == nil)
        #expect(BoxSeatLanes.slots.count == BoxSeatLanes.lanes * BoxSeatLanes.portsPerLane)
    }

    @Test func runsWithTheirOwnServicesJoinUntilTheLanesAreFull() {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "claude", relayPorts: [10, 20], now: 0)
        holder.ready(now: 0)
        // The gateway (20) is the workspace's: already relayed, not on the lane.
        #expect(holder.admit(agent: "codex", relayPorts: [11, 20], now: 1)
            == .start(session: 2, ordinal: 1, stopFirst: false, action: .reattach, lane: 0, lanePorts: [11]))
        #expect(holder.admit(agent: "claude", relayPorts: [12, 20, 30], now: 2)
            == .start(session: 3, ordinal: 2, stopFirst: false, action: .reattach, lane: 1, lanePorts: [12, 30]))
        #expect(holder.admit(agent: "agy", relayPorts: [13, 20], now: 3)
            == .start(session: 4, ordinal: 3, stopFirst: false, action: .reattach, lane: 2, lanePorts: [13]))
        guard case .refuse(let line) = holder.admit(agent: "codex", relayPorts: [14, 20], now: 4) else {
            Issue.record("a fifth run with its own services has no lane")
            return
        }
        #expect(line.contains("finish one first"))
        // One leaves: its lane and seat are free; the others run on.
        #expect(holder.end(2, now: 5) == .nothing)
        #expect(holder.warmth == .warm(attached: 3))
        #expect(holder.admit(agent: "codex", relayPorts: [14, 20], now: 6)
            == .start(session: 5, ordinal: 1, stopFirst: false, action: .reattach, lane: 0, lanePorts: [14]))
    }

    @Test func aRunNeverTakesAPortAnotherLaneRelays() {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "claude", relayPorts: [10], now: 0)
        holder.ready(now: 0)
        _ = holder.admit(agent: "codex", relayPorts: [11, 30], now: 1)
        guard case .refuse = holder.admit(agent: "agy", relayPorts: [12, 30], now: 2) else {
            Issue.record("port 30 goes when the codex seat ends; agy must not lean on it")
            return
        }
        guard case .refuse = holder.admit(agent: "agy", relayPorts: [1, 2, 3, 4], now: 3) else {
            Issue.record("more ports than a lane holds")
            return
        }
    }

    @Test func aDetachedJoinerComesBackToItsOwnLane() {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "claude", relayPorts: [10], now: 0)
        holder.ready(now: 0)
        _ = holder.admit(agent: "codex", relayPorts: [11], environment: ["A=1"], now: 1)
        holder.detach(2)
        #expect(holder.admit(agent: "codex", relayPorts: [11], environment: ["A=1"], now: 2) == .reattach(session: 2))
    }

    // MARK: roster

    @Test func theRosterListsSeatsAndDropsNamesRvNeverMade() throws {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "codex", relayPorts: [1], now: 0)
        _ = holder.admit(agent: "claude", relayPorts: [1], now: 0)
        let roster = BoxSeatRoster.of(holder, branches: [2: "rv/claude-1"], holderPID: 42)
        #expect(roster.seats == [
            .init(agent: "codex", ordinal: 0, branch: nil, detached: false),
            .init(agent: "claude", ordinal: 1, branch: "rv/claude-1", detached: false),
        ])
        let data = try JSONEncoder().encode(roster)
        #expect(try JSONDecoder().decode(BoxSeatRoster.self, from: data).checked() == roster)
        let forged = BoxSeatRoster(holderPID: 42, seats: [
            .init(agent: "codex", ordinal: 1, branch: "main", detached: false),
            .init(agent: "../x", ordinal: 1, branch: nil, detached: false),
            .init(agent: "agy", ordinal: 2, branch: "rv/agy-2", detached: true),
        ])
        #expect(forged.checked()?.seats == [.init(agent: "agy", ordinal: 2, branch: "rv/agy-2", detached: true)])
        #expect(BoxSeatRoster(holderPID: 0, seats: []).checked() == nil)
    }

    /// `rv box list` and the end line name what the box serves (23 Dec 2026).
    @Test func theRosterNamesTheBoxsOpenPortsAndAnOlderOneNone() throws {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "claude", relayPorts: [1], now: 0)
        let roster = BoxSeatRoster.of(holder, branches: [:], holderPID: 42, ports: [5173, 4173])
        #expect(roster.ports == [4173, 5173])
        let data = try JSONEncoder().encode(roster)
        #expect(try JSONDecoder().decode(BoxSeatRoster.self, from: data).checked()?.openPorts == [4173, 5173])
        let older = #"{"schema":1,"holderPID":42,"seats":[{"agent":"claude","ordinal":0,"detached":false}]}"#
        #expect(try JSONDecoder().decode(BoxSeatRoster.self, from: Data(older.utf8)).checked()?.openPorts == [])
        let seats = roster.seats
        let odd = BoxSeatRoster(holderPID: 42, seats: seats, ports: [0, 70_000, 4173, 4173, -1])
        #expect(odd.checked()?.openPorts == [4173])
        #expect(BoxSeatRoster.of(holder, branches: [:], holderPID: 42).ports == nil)
        #expect(BoxSeatRoster(holderPID: 42, seats: [], ports: [4173]).checked()?.openPorts == [])
    }

    @Test func theStartLineNamesTheBranch() {
        #expect(BoxSeatLines.joined(branch: "rv/codex-1") == "joined · worktree rv/codex-1")
        #expect(BoxSeatLines.isStartLine(BoxSeatLines.joined(branch: "rv/codex-1")))
        #expect(!BoxSeatLines.isStartLine("the box VM is gone"))
    }

    // MARK: the way home, with real git

    static let git = "/usr/bin/git"

    struct Scratch {
        let root: URL
        var tree: String { root.appendingPathComponent("tree").path }
        var real: String { root.appendingPathComponent("real").path }
        var worktree: String { root.appendingPathComponent("worktrees/codex-1").path }
        var home: String { root.appendingPathComponent("home/.rv-seats/codex-1").path }
        var layout: BoxProjectVMLayout {
            BoxProjectVMLayout(stateRoot: root.appendingPathComponent("state").path, project: BoxProjectID(String(repeating: "ab", count: 16))!)
        }
    }

    /// `tree` stands for the guest's project copy, `real` for your repo.
    static func scratch() throws -> Scratch {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-seat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let scratch = Scratch(root: root)
        try FileManager.default.createDirectory(atPath: scratch.tree, withIntermediateDirectories: true)
        try sh(["git", "init", "-q", "-b", "main", scratch.tree])
        try "one\n".write(toFile: scratch.tree + "/a.txt", atomically: true, encoding: .utf8)
        try sh(["git", "-C", scratch.tree, "add", "a.txt"])
        try sh(["git", "-C", scratch.tree, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "one"])
        try sh(["git", "clone", "-q", scratch.tree, scratch.real])
        return scratch
    }

    @discardableResult
    static func sh(_ argv: [String], stdout: URL? = nil) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = argv
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        process.environment = environment
        if let stdout {
            _ = FileManager.default.createFile(atPath: stdout.path, contents: nil)
            process.standardOutput = try FileHandle(forWritingTo: stdout)
        }
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    static func output(_ argv: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = argv
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func seat(_ scratch: Scratch) throws -> Int32 {
        try sh(BoxAgentSeat.seatArguments(
            projectPath: scratch.tree, directory: scratch.worktree, branch: "rv/codex-1", home: scratch.home))
    }

    /// Runs the guest export into the layout's bundle; the byte count.
    static func export(_ scratch: Scratch) throws -> (status: Int32, bytes: Int) {
        try FileManager.default.createDirectory(atPath: scratch.layout.seatBundles, withIntermediateDirectories: true)
        let bundle = URL(fileURLWithPath: scratch.layout.seatBundle("codex-1")!)
        let status = try sh(BoxSeatExport.guestArguments(worktree: scratch.worktree, seat: "codex-1"), stdout: bundle)
        let bytes = (try? FileManager.default.attributesOfItem(atPath: bundle.path)[.size] as? Int) ?? 0
        if bytes == 0 { try? FileManager.default.removeItem(at: bundle) }
        return (status, bytes)
    }

    @Test func aJoiningAgentWorksOnItsOwnBranchInItsOwnWorktree() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        #expect(try Self.seat(scratch) == 0)
        #expect(FileManager.default.fileExists(atPath: scratch.worktree + "/a.txt"))
        #expect(FileManager.default.fileExists(atPath: scratch.home))
        #expect(try Self.output(["git", "-C", scratch.worktree, "branch", "--show-current"]) == "rv/codex-1")
        // The first agent's checkout is untouched.
        #expect(try Self.output(["git", "-C", scratch.tree, "branch", "--show-current"]) == "main")
        // Made once: a second start reuses it.
        try "two\n".write(toFile: scratch.worktree + "/b.txt", atomically: true, encoding: .utf8)
        #expect(try Self.seat(scratch) == 0)
        #expect(FileManager.default.fileExists(atPath: scratch.worktree + "/b.txt"))
    }

    @Test func aProjectWithoutGitGetsNoWorktree() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-seat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("tree"), withIntermediateDirectories: true)
        let status = try Self.sh(BoxAgentSeat.seatArguments(
            projectPath: root.appendingPathComponent("tree").path, directory: root.appendingPathComponent("wt").path,
            branch: "rv/codex-1", home: root.appendingPathComponent("home").path))
        #expect(status != 0)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("wt").path))
    }

    /// Commits and uncommitted edits come home as one branch; the agent's
    /// index and your HEAD, index and other refs stay as they were.
    @Test func theSeatsWorkComesHomeAsABranchAndNothingElse() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        #expect(try Self.seat(scratch) == 0)
        // Nothing new: nothing to bring home.
        let nothing = try Self.export(scratch)
        #expect(nothing.status == 0 && nothing.bytes == 0)
        #expect(BoxSeatHomecoming.waiting(layout: scratch.layout).isEmpty)

        try "two\n".write(toFile: scratch.worktree + "/b.txt", atomically: true, encoding: .utf8)
        try "edited\n".write(toFile: scratch.worktree + "/a.txt", atomically: true, encoding: .utf8)
        let exported = try Self.export(scratch)
        #expect(exported.status == 0 && exported.bytes > 0)
        // The agent's own worktree state is untouched by the snapshot.
        let status = try Self.output(["git", "-C", scratch.worktree, "status", "--porcelain"])
        #expect(status.contains("M a.txt") && status.contains("?? b.txt"))
        #expect(BoxSeatHomecoming.waiting(layout: scratch.layout) == ["codex-1"])

        let refsBefore = try Self.output(["git", "-C", scratch.real, "for-each-ref", "--format=%(refname) %(objectname)"])
        let headBefore = try Self.output(["git", "-C", scratch.real, "symbolic-ref", "HEAD"])
        let outcomes = BoxSeatHomecoming.bringHome(layout: scratch.layout, repository: scratch.real, git: Self.git)
        #expect(outcomes == [.brought(seat: "codex-1", branch: "rv/codex-1")])
        #expect(try Self.output(["git", "-C", scratch.real, "show", "rv/codex-1:b.txt"]) == "two")
        #expect(try Self.output(["git", "-C", scratch.real, "show", "rv/codex-1:a.txt"]) == "edited")
        // Exactly one new ref; nothing else moved, no FETCH_HEAD, no tags.
        let refsAfter = try Self.output(["git", "-C", scratch.real, "for-each-ref", "--format=%(refname) %(objectname)"])
        let added = Set(refsAfter.split(separator: "\n")).subtracting(refsBefore.split(separator: "\n"))
        #expect(added.count == 1 && added.first?.hasPrefix("refs/heads/rv/codex-1 ") == true)
        #expect(Set(refsBefore.split(separator: "\n")).isSubset(of: Set(refsAfter.split(separator: "\n"))))
        #expect(try Self.output(["git", "-C", scratch.real, "symbolic-ref", "HEAD"]) == headBefore)
        #expect(!FileManager.default.fileExists(atPath: scratch.real + "/.git/FETCH_HEAD"))
        #expect(try Self.output(["git", "-C", scratch.real, "status", "--porcelain"]).isEmpty)
        // The bundle is gone once it is home.
        #expect(BoxSeatHomecoming.waiting(layout: scratch.layout).isEmpty)
    }

    /// `url.<base>.insteadOf` rewrites any path a fetch names, the bundle's too.
    @Test func aURLRewriteInYourGitSettingsDoesNotRedirectTheBundle() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        #expect(try Self.seat(scratch) == 0)
        try "two\n".write(toFile: scratch.worktree + "/b.txt", atomically: true, encoding: .utf8)
        _ = try Self.export(scratch)
        // The repository's own config is read like the global one.
        try Self.sh(["git", "-C", scratch.real, "config", "url./elsewhere/.insteadOf",
                     (scratch.layout.seatBundles as NSString).deletingLastPathComponent + "/"])
        let outcomes = BoxSeatHomecoming.bringHome(layout: scratch.layout, repository: scratch.real, git: Self.git)
        #expect(outcomes == [.brought(seat: "codex-1", branch: "rv/codex-1")])
        // git refuses a `-c` name with "=" in it, and with it the whole fetch.
        let odd = try #require(BoxSeatHomecoming.fetchArguments(
            repository: "/r", bundle: "/a=b/codex-1.bundle", seat: "codex-1", branch: "rv/codex-1"))
        #expect(odd.contains { $0.hasPrefix("url.") } == false)
    }

    /// Your own branch of that name, or one checked out, is never moved:
    /// the work lands on the next free name.
    @Test func aBranchYouMovedOrCheckedOutIsNeverOverwritten() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        #expect(try Self.seat(scratch) == 0)
        try "two\n".write(toFile: scratch.worktree + "/b.txt", atomically: true, encoding: .utf8)
        _ = try Self.export(scratch)
        // You made rv/codex-1 yourself and checked it out.
        try Self.sh(["git", "-C", scratch.real, "checkout", "-q", "-b", "rv/codex-1"])
        let mine = try Self.output(["git", "-C", scratch.real, "rev-parse", "rv/codex-1"])
        let outcomes = BoxSeatHomecoming.bringHome(layout: scratch.layout, repository: scratch.real, git: Self.git)
        #expect(outcomes == [.brought(seat: "codex-1", branch: "rv/codex-1-2")])
        #expect(try Self.output(["git", "-C", scratch.real, "rev-parse", "rv/codex-1"]) == mine)
        #expect(try Self.output(["git", "-C", scratch.real, "show", "rv/codex-1-2:b.txt"]) == "two")
    }

    @Test func aBundleThatIsNotWholeStaysAndSaysSo() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        try FileManager.default.createDirectory(atPath: scratch.layout.seatBundles, withIntermediateDirectories: true)
        let bundle = scratch.layout.seatBundle("codex-1")!
        try "# v2 git bundle\nnot really\n".write(toFile: bundle, atomically: true, encoding: .utf8)
        // A name rv never makes is not even looked at.
        try "x".write(toFile: scratch.layout.seatBundles + "/main.bundle", atomically: true, encoding: .utf8)
        let refsBefore = try Self.output(["git", "-C", scratch.real, "for-each-ref"])
        let outcomes = BoxSeatHomecoming.bringHome(layout: scratch.layout, repository: scratch.real, git: Self.git)
        guard case .kept(let seat, let path, _) = outcomes.first, outcomes.count == 1 else {
            Issue.record("expected the bundle kept, got \(outcomes)")
            return
        }
        #expect(seat == "codex-1" && path == bundle)
        #expect(FileManager.default.fileExists(atPath: bundle))
        #expect(try Self.output(["git", "-C", scratch.real, "for-each-ref"]) == refsBefore)
    }

    @Test func fetchTouchesOnlyTheSeatBranch() {
        let argv = BoxSeatHomecoming.fetchArguments(repository: "/r", bundle: "/b/codex-1.bundle", seat: "codex-1", branch: "rv/codex-1")
        #expect(argv?.last == "refs/rv/home/codex-1:refs/heads/rv/codex-1")
        #expect(argv?.contains("--no-write-fetch-head") == true)
        #expect(argv?.contains("core.hooksPath=/dev/null") == true)
        #expect(argv?.contains("--update-head-ok") == false)
        #expect(argv?.contains(where: { $0.hasPrefix("+") }) == false)
        #expect(BoxSeatHomecoming.fetchArguments(repository: "/r", bundle: "/b", seat: "codex-1", branch: "main") == nil)
        #expect(BoxSeatHomecoming.fetchArguments(repository: "/r", bundle: "/b", seat: "../x", branch: "rv/../x") == nil)
        #expect(BoxSeatHomecoming.candidateBranches(seat: "codex-1").prefix(2) == ["rv/codex-1", "rv/codex-1-2"])
        #expect(BoxSeatHomecoming.candidateBranches(seat: "main").isEmpty)
    }
}
