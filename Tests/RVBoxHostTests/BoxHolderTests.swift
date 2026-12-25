#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVBoxHost
@testable import RVMicroVMCore

/// The process that holds a box's VM, over a VM made of nothing
/// (``FakeMachine``) and real sockets.
@Suite("Box holder", .timeLimit(.minutes(1)))
struct BoxHolderTests {
    /// The agent `name`, once the holder watches it.
    private func running(_ name: String, _ host: FakeHost, boot: Int = 0) async throws -> FakeProcess {
        try await eventually("\(name) running") { host.boots.count > boot && host.boots[boot].agent(name) != nil }
        let id = try #require(Int(name.split(separator: "-").last ?? ""))
        try await eventually("\(name) started") { await host.holder.sessions[id]?.process != nil }
        return try #require(host.boots[boot].agent(name))
    }

    @Test func theFirstAgentBootsTheBoxAndRunsInTheProject() async throws {
        let host = try FakeHost()
        let run = try host.attach()
        run.send(.resize(columns: 80, rows: 24))
        try await run.start(host.request("claude"))
        let agent = try await running("rv-claude-1", host)
        #expect(agent.request.directory == "/work/app")
        #expect(agent.request.terminal)
        #expect(agent.request.account == .imageUser)
        #expect(agent.request.environment?.contains("TOKEN=stand-in") == true)
        #expect(agent.request.environment?.contains("HOME=/home/rv") == true)
        try await eventually("its terminal's size") { agent.resizes.contains("80x24") }
        agent.prints("hello")
        try await eventually("its output") { run.output == "hello" }
        #expect(try host.machine().events == ["relays [41000] lanes open"])
        agent.exits(0)
        try await run.expect(.exit(0))
    }

    @Test func aKeyReachesTheAgent() async throws {
        let host = try FakeHost()
        let run = try host.attach()
        try await run.start(host.request("claude"))
        let agent = try await running("rv-claude-1", host)
        run.send(.stdin(Array("y\r".utf8)))
        var typed = try #require(agent.request.input?.makeAsyncIterator())
        #expect(await typed.next() == Data("y\r".utf8))
        agent.exits(0)
        try await run.expect(.exit(0))
    }

    @Test func nothingStartsBeforeTheRunProceeds() async throws {
        let host = try FakeHost()
        let run = try host.attach()
        try run.ask(host.request("claude"))
        try await run.expect(.started)
        #expect(await host.holder.sessions[1]?.process == nil)
        // The run went away instead: its box stops.
        run.vanish()
        try await eventually("the box stopped") { try host.machine().events.last == "stop" }
        #expect(await host.done.wait())
        #expect(await host.holder.sessions.isEmpty)
    }

    @Test func theLastAgentOutLeavesTheTreeThenTheBoxStops() async throws {
        let host = try FakeHost()
        let run = try host.attach()
        try await run.start(host.request("claude"))
        try await running("rv-claude-1", host).exits(3)
        try await run.expect(.exit(3))
        #expect(await host.done.wait())
        #expect(try host.machine().events.suffix(3) == ["rv-export", "relays [] lanes shut", "stop"])
        let layout = host.options.boxLayout
        #expect(try String(contentsOfFile: layout.homecomingArchive, encoding: .utf8) == "the tree")
        // The archive is recorded as holding all the box held.
        let session = try #require(BoxHomeProof.session(layout: layout))
        #expect(BoxHomeProof.isExported(layout: layout, session: session))
    }

    @Test func anotherAgentJoinsOnALaneInItsOwnWorktree() async throws {
        let host = try FakeHost()
        let first = try host.attach()
        try await first.start(host.request("claude"))
        let claude = try await running("rv-claude-1", host)
        let second = try host.attach()
        try await second.start(host.request("codex", relayPorts: [42000]))
        let codex = try await running("rv-codex-2", host)
        #expect(host.boots.count == 1)
        let machine = try host.machine()
        #expect(machine.events.contains("open lane 0 [42000]"))
        #expect(machine.events.contains("rv-seat"))
        let seat = try #require(BoxAgentSeat.workingDirectory(projectPath: "/work/app", agent: "codex", ordinal: 1))
        #expect(codex.request.directory == seat && seat != "/work/app")
        #expect(codex.request.environment?.filter { $0.hasPrefix("HOME=") }.count == 1)
        #expect(codex.request.environment?.contains("HOME=/home/rv") == false)
        // It leaves: its branch comes home, its lane closes, the box stays.
        codex.exits(0)
        try await second.expect(.exit(0))
        try await eventually("its lane closed") { machine.events.contains("close lane 0") }
        #expect(machine.events.contains("stop") == false)
        #expect(claude.request.directory == "/work/app")
        claude.exits(0)
        try await first.expect(.exit(0))
        #expect(await host.done.wait())
        #expect(machine.events.last == "stop")
    }

    @Test func steppingAwayKeepsTheAgentAndItsOutput() async throws {
        let host = try FakeHost()
        let run = try host.attach()
        run.send(.resize(columns: 80, rows: 24))
        try await run.start(host.request("claude"))
        let agent = try await running("rv-claude-1", host)
        run.send(.detach)
        try await run.expect(.detached)
        agent.prints("while away")
        // The run stays up for the agent's rv services, and hears nothing.
        #expect(run.output.isEmpty)
        let back = try host.attach()
        try back.ask(host.request("claude"))
        try await back.expect(.reattached)
        try await eventually("what it missed") { back.output.hasSuffix("while away") }
        #expect(host.boots.count == 1)
        agent.exits(7)
        try await back.expect(.exit(7))
        try await run.expect(.exit(7))
    }

    @Test func aRunThatVanishesEndsItsAgent() async throws {
        let host = try FakeHost()
        let run = try host.attach()
        try await run.start(host.request("claude"))
        _ = try await running("rv-claude-1", host)
        run.vanish()
        #expect(await host.done.wait())
        let events = try host.machine().events
        let hangup = try #require(events.firstIndex(of: "rv-claude-1 signal \(SIGHUP)"))
        let export = try #require(events.firstIndex(of: "rv-export"))
        #expect(hangup < export && events.last == "stop")
    }

    @Test func theFirstKeyWakesARestingBox() async throws {
        let host = try FakeHost()
        let run = try host.attach()
        try await run.start(host.request("claude"))
        let agent = try await running("rv-claude-1", host)
        let machine = try host.machine()
        await host.holder.restNow(machine)
        #expect(machine.events.last == "rest")
        run.send(.stdin([0x20]))
        try await eventually("the wake") { machine.events.last == "wake" }
        try await eventually("awake") { await host.holder.rest == .awake }
        agent.exits(0)
        try await run.expect(.exit(0))
    }

    @Test func aRestingBoxWakesBeforeItsWorkIsExported() async throws {
        let host = try FakeHost()
        let run = try host.attach()
        try await run.start(host.request("claude"))
        _ = try await running("rv-claude-1", host)
        let machine = try host.machine()
        await host.holder.restNow(machine)
        await host.holder.endAll()
        #expect(await host.done.wait())
        let order = machine.events.filter { $0.hasPrefix("relays") == false }
        #expect(order == ["rest", "wake", "rv-claude-1 signal \(SIGHUP)", "rv-export", "stop"])
    }

    @Test func endingTheBoxBringsEveryAgentsWorkHomeFirst() async throws {
        let host = try FakeHost()
        let first = try host.attach()
        try await first.start(host.request("claude"))
        _ = try await running("rv-claude-1", host)
        let second = try host.attach()
        try await second.start(host.request("codex"))
        _ = try await running("rv-codex-2", host)
        await host.holder.endAll()
        #expect(await host.done.wait())
        let events = try host.machine().events
        // The joining agent's branch, and the tree.
        #expect(events.count { $0 == "rv-export" } >= 2)
        #expect(events.last == "stop")
        #expect(events.count { $0 == "stop" } == 1)
    }

    @Test func anotherImageOrProjectIsRefused() async throws {
        let host = try FakeHost()
        let run = try host.attach()
        try await run.start(host.request("claude"))
        let agent = try await running("rv-claude-1", host)
        var other = host.request("codex")
        other.image = "newer"
        let second = try host.attach()
        try second.ask(other)
        try await eventually("the refusal") { second.refusal != nil }
        other = host.request("codex")
        other.project = "/work/else"
        let third = try host.attach()
        try third.ask(other)
        try await eventually("the refusal") { third.refusal != nil }
        #expect(host.boots.count == 1)
        #expect(try host.machine().events.contains("stop") == false)
        agent.exits(0)
        try await run.expect(.exit(0))
    }

    // MARK: Claude's sign-out

    /// Asks `host`'s box to sign Claude out, over a connection of its own.
    private func signOut(_ host: FakeHost, _ request: BoxAttachRequest = .signOut) throws -> FakeRun {
        let asking = try host.attach()
        try asking.ask(request)
        return asking
    }

    @Test func signingOutRemovesTheLoginAsRootAndLeavesTheAgentRunning() async throws {
        let host = try FakeHost()
        let run = try host.attach()
        try await run.start(host.request("claude"))
        let agent = try await running("rv-claude-1", host)
        await host.holder.restNow(try host.machine())
        let asking = try signOut(host)
        try await eventually("the removal") { host.boots[0].agent("rv-sign-out") != nil }
        let removal = try #require(try host.machine().agent("rv-sign-out"))
        #expect(removal.request.arguments == BoxClaudeLogin.removeArguments)
        #expect(removal.request.account == .root)
        // A paused guest removes nothing: it is woken first.
        #expect(try host.machine().events.suffix(2) == ["rest", "wake"])
        #expect(asking.frames.isEmpty)
        removal.exits(0)
        try await asking.expect(.exit(0))
        #expect(run.frames.contains(.exit(0)) == false)
        agent.exits(0)
        try await run.expect(.exit(0))
    }

    @Test func aLoginThatStayedIsNeverSaidToBeGone() async throws {
        let host = try FakeHost()
        let run = try host.attach()
        try await run.start(host.request("claude"))
        let agent = try await running("rv-claude-1", host)
        let asking = try signOut(host)
        try await eventually("the removal") { host.boots[0].agent("rv-sign-out") != nil }
        try #require(try host.machine().agent("rv-sign-out")).exits(1)
        try await eventually("the refusal") { asking.refusal != nil }
        #expect(asking.frames.contains(.exit(0)) == false)
        agent.exits(0)
        try await run.expect(.exit(0))
    }

    @Test func onlyThePlainSignOutIsTakenAndItBootsNothing() async throws {
        let host = try FakeHost()
        let early = try signOut(host)
        try await eventually("the refusal") { early.refusal != nil }
        #expect(host.boots.isEmpty)
        let run = try host.attach()
        try await run.start(host.request("claude"))
        let agent = try await running("rv-claude-1", host)
        var other = BoxAttachRequest.signOut
        other.command = ["/bin/sh"]
        let odd = try signOut(host, other)
        try await eventually("the refusal") { odd.refusal != nil }
        #expect(try host.machine().agent("rv-sign-out") == nil)
        agent.exits(0)
        try await run.expect(.exit(0))
    }

    @Test func aBootThatFailsSaysWhyAndLetsTheHolderExit() async throws {
        let host = try FakeHost()
        let run = try host.attach()
        // A port outside the range: the plan refuses it.
        try run.ask(host.request("claude", relayPorts: [0]))
        try await eventually("the refusal") { run.refusal != nil }
        #expect(await host.done.wait())
        #expect(run.frames.contains(.started) == false)
    }
}
