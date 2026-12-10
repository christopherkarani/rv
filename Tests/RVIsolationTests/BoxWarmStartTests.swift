#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import Testing
@testable import RVIsolation

/// Fast warm start: the VM stays warm between runs, each run asks for the
/// ports the VM relays to, and the image probe is skipped when nothing
/// changed. Timings here are printed, never asserted (VERIFY rule 4).
@Suite("Box warm start")
struct BoxWarmStartTests {
    static func temporaryFolder() throws -> String {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("rv-warm-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    // MARK: The holder

    @Test func aLingeringHolderKeepsTheVMWarmWithItsRelaysShut() {
        var holder = BoxWarmHolder(lingers: true)
        _ = holder.admit(agent: "claude", relayPorts: [1, 2], now: 0)
        holder.ready(now: 1)
        #expect(holder.relaysOpen)
        #expect(holder.end(1, now: 100) == .nothing)
        #expect(holder.warmth == .idle(since: 100))
        #expect(holder.relaysOpen == false)
        #expect(holder.bootedRelayPorts == [1, 2])
        // The next run with the same ports gets the running VM: no boot.
        #expect(holder.admit(agent: "claude", relayPorts: [1, 2], now: 120)
            == .start(session: 2, ordinal: 0, stopFirst: false, action: .reattach))
        #expect(holder.relaysOpen)
    }

    /// The boot run leaves while a lane session runs: the boot relays to
    /// the departed run's Mac ports shut, a port both runs relay stays open
    /// until the last of them ends.
    @Test func bootRelaysShutPerPortOnceNoLiveSessionRelaysThem() {
        var holder = BoxWarmHolder(lingers: true)
        _ = holder.admit(agent: "claude", relayPorts: [1, 2], now: 0)
        holder.ready(now: 1)
        _ = holder.admit(agent: "codex", relayPorts: [3, 2], now: 2)
        #expect(holder.openRelayPorts == [1, 2, 3])
        #expect(holder.relayReferences[2] == 2)
        #expect(holder.end(1, now: 3) == .nothing)
        #expect(holder.relaysOpen)
        #expect(holder.openRelayPorts == [2, 3])
        #expect(holder.end(2, now: 4) == .nothing)
        #expect(holder.openRelayPorts.isEmpty)
    }

    @Test func aDetachedSessionKeepsItsRelayPortsOpen() {
        var holder = BoxWarmHolder(lingers: true)
        _ = holder.admit(agent: "claude", relayPorts: [1, 2], now: 0)
        holder.ready(now: 1)
        holder.detach(1)
        #expect(holder.openRelayPorts == [1, 2])
    }

    @Test func otherPortsStopTheIdleVMAndBootAfresh() {
        var holder = BoxWarmHolder(lingers: true)
        _ = holder.admit(agent: "claude", relayPorts: [1, 2], now: 0)
        holder.ready(now: 1)
        holder.end(1, now: 2)
        #expect(holder.admit(agent: "codex", relayPorts: [3, 2], now: 3)
            == .start(session: 2, ordinal: 0, stopFirst: true, action: .boot))
        #expect(holder.bootedRelayPorts == [3, 2])
    }

    @Test func anIdleWarmVMSleepsThenWakesForTheSamePorts() {
        var holder = BoxWarmHolder(lingers: true)
        _ = holder.admit(agent: "claude", relayPorts: [1], now: 0)
        holder.ready(now: 0)
        holder.end(1, now: 10)
        #expect(holder.tick(now: 10 + BoxVMLifecycle.idleSleepSeconds) == .sleep)
        #expect(holder.admit(agent: "claude", relayPorts: [1], now: 2000)
            == .start(session: 2, ordinal: 0, stopFirst: false, action: .wake))
    }

    @Test func theDefaultHolderStillStopsOnTheLastSession() {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "claude", relayPorts: [1], now: 0)
        holder.ready(now: 1)
        #expect(holder.end(1, now: 2) == .stop)
    }

    /// Warm start with a shared box: other rv ports take a spare relay lane
    /// only while agents run; once the warm VM is idle they boot it afresh,
    /// and no relay (lanes included) carries anything in between.
    @Test func aLingeringHolderTakesALaneOnlyWhileAgentsRun() {
        var holder = BoxWarmHolder(lingers: true)
        _ = holder.admit(agent: "claude", relayPorts: [1, 2], now: 0)
        holder.ready(now: 1)
        #expect(holder.admit(agent: "codex", relayPorts: [3, 2], now: 2)
            == .start(session: 2, ordinal: 1, stopFirst: false, action: .reattach, lane: 0, lanePorts: [3]))
        #expect(holder.end(2, now: 3) == .nothing)
        #expect(holder.relaysOpen)
        #expect(holder.end(1, now: 4) == .nothing)
        #expect(holder.relaysOpen == false)
        #expect(holder.warmth == .idle(since: 4))
        // The same ports as the boot: the main seat, no lane, no boot.
        #expect(holder.admit(agent: "claude", relayPorts: [1, 2], now: 5)
            == .start(session: 3, ordinal: 0, stopFirst: false, action: .reattach))
        #expect(holder.end(3, now: 6) == .nothing)
        // Other ports on the idle VM: a fresh boot on their own relays.
        #expect(holder.admit(agent: "codex", relayPorts: [3, 2], now: 7)
            == .start(session: 4, ordinal: 0, stopFirst: true, action: .boot))
        #expect(holder.bootedRelayPorts == [3, 2])
    }

    // MARK: Ports

    @Test func warmPortsRoundTripAndDropUnusablePorts() throws {
        let root = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let layout = BoxProjectVMLayout(stateRoot: root, project: BoxProjectID(String(repeating: "a", count: 64))!)
        try FileManager.default.createDirectory(atPath: layout.directory, withIntermediateDirectories: true)
        #expect(BoxWarmPorts.read(layout: layout) == nil)
        BoxWarmPorts.write(BoxWarmPorts(egress: 50_001, gateway: 80, mcp: nil), layout: layout)
        #expect(BoxWarmPorts.read(layout: layout) == BoxWarmPorts(egress: 50_001))
        BoxWarmPorts.write(BoxWarmPorts(egress: 0), layout: layout)
        #expect(BoxWarmPorts.read(layout: layout) == BoxWarmPorts(egress: 50_001))
        #expect(BoxWarmPorts.decode(Data(#"{"egress": 70000, "mcp": 40000}"#.utf8)) == BoxWarmPorts(mcp: 40_000))
        #expect(BoxWarmPorts.decode(Data("not json".utf8)) == nil)
        // A link in the record's place is never followed.
        let other = root + "/other.json"
        try Data(#"{"egress": 40001}"#.utf8).write(to: URL(fileURLWithPath: other))
        unlink(BoxWarmPorts.path(layout: layout))
        symlink(other, BoxWarmPorts.path(layout: layout))
        #expect(BoxWarmPorts.read(layout: layout) == nil)
    }

    @Test func theEgressProxyTakesTheWarmPortWhenFreeAndNeverAnotherProcesssPort() throws {
        let first = EgressProxy(policy: EgressHostPolicy(allowedHosts: ["api.example.com"]), record: { _ in })
        let port = try first.start().get()
        first.stop()
        let again = EgressProxy(policy: EgressHostPolicy(allowedHosts: ["api.example.com"]), record: { _ in })
        let clock = ContinuousClock()
        let began = clock.now
        #expect(try again.start(preferring: port).get() == port)
        print("rv warm start: egress proxy rebinds its warm port in \(began.duration(to: clock.now))")
        // Held by another listener: a fresh port, never a failure.
        let squatter = EgressProxy(policy: EgressHostPolicy(allowedHosts: ["api.example.com"]), record: { _ in })
        let fallback = try squatter.start(preferring: port).get()
        #expect(fallback != port && fallback > 0)
        again.stop()
        squatter.stop()
        // Unusable preferences are not asked for.
        let any = EgressProxy(policy: EgressHostPolicy(allowedHosts: ["api.example.com"]), record: { _ in })
        #expect(try any.start(preferring: 80).get() != 80)
        any.stop()
    }

    @Test func theSecretGatewayTakesTheWarmPortWhenFree() throws {
        let transport = SecretUpstreamTransport { _, _ in }
        let first = SecretGateway(transport: transport, audit: { _ in true })
        let port = try first.start().get()
        first.stop()
        let again = SecretGateway(transport: transport, audit: { _ in true })
        #expect(try again.start(preferring: port).get() == port)
        let other = SecretGateway(transport: transport, audit: { _ in true })
        #expect(try other.start(preferring: port).get() != port)
        again.stop()
        other.stop()
    }

    // MARK: The image probe

    @Test func theReadyStampVouchesOnlyForTheSameHelperAndImageWhileFresh() throws {
        let root = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let helper = root + "/rv-microvm"
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: helper))
        let key = try #require(MicroVMReadyStamp.key(image: "ghcr.io/rv/agent:1", helper: helper))
        #expect(MicroVMReadyStamp.isFresh(key, stateRoot: root) == false)
        MicroVMReadyStamp.record(key, stateRoot: root)
        #expect(MicroVMReadyStamp.isFresh(key, stateRoot: root))
        #expect(MicroVMReadyStamp.isFresh(key, stateRoot: root, now: Date().addingTimeInterval(MicroVMReadyStamp.maximumAge + 1)) == false)
        let otherImage = try #require(MicroVMReadyStamp.key(image: "ghcr.io/rv/agent:2", helper: helper))
        #expect(MicroVMReadyStamp.isFresh(otherImage, stateRoot: root) == false)
        // A new helper binary (another size) probes again.
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: URL(fileURLWithPath: helper))
        let newHelper = try #require(MicroVMReadyStamp.key(image: "ghcr.io/rv/agent:1", helper: helper))
        #expect(MicroVMReadyStamp.isFresh(newHelper, stateRoot: root) == false)
        MicroVMReadyStamp.clear(stateRoot: root)
        #expect(MicroVMReadyStamp.isFresh(key, stateRoot: root) == false)
        #expect(MicroVMReadyStamp.key(image: "x", helper: root + "/missing") == nil)
    }

    // MARK: The start line's key count

    @Test func theKeyCountReadsWhatTheMaskWouldMaskAndChangesNothing() throws {
        let root = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let env = "OPENAI_API_KEY=sk-live-0123456789abcdefghijklmnop\nSTRIPE_SECRET_KEY=sk_live_0123456789abcdefghijkl\nDEBUG=1\n"
        try env.write(toFile: root + "/.env", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: root + "/node_modules/x", withIntermediateDirectories: true)
        for index in 0..<2000 {
            try "x".write(toFile: root + "/node_modules/x/f\(index).js", atomically: false, encoding: .utf8)
        }
        let clock = ContinuousClock()
        let began = clock.now
        let count = BoxCopySecretMask.keyCount(project: URL(fileURLWithPath: root))
        print("rv warm start: key count over 2001 files in \(began.duration(to: clock.now))")
        #expect(count == 2)
        #expect(try String(contentsOfFile: root + "/.env", encoding: .utf8) == env)
    }
}
