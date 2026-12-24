#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import Testing
@testable import RVEgress
@testable import RVIsolation
@testable import RVSecrets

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

    @Test func theHolderStopsOnTheLastSession() {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "claude", relayPorts: [1], now: 0)
        holder.ready(now: 1)
        #expect(holder.end(1, now: 2) == .stop)
        #expect(holder.warmth == .cold && holder.bootedRelayPorts == nil)
        // The next run boots afresh on its own relays.
        #expect(holder.admit(agent: "claude", relayPorts: [1], now: 3)
            == .start(session: 2, ordinal: 0, stopFirst: false, action: .boot))
    }

    /// Ctrl-C during a box's first boot, then the same command again: the
    /// bookkeeping says boot a second time while the first boot still runs.
    /// The slot has the second one wait until the first VM is gone.
    @Test func aRunThatLeavesWhileItsBoxBootsNeverLeavesTwoVMs() {
        var holder = BoxWarmHolder()
        var slot = BoxVMSlot()
        #expect(holder.admit(agent: "claude", relayPorts: [1], now: 0)
            == .start(session: 1, ordinal: 0, stopFirst: false, action: .boot))
        let first = slot.begin()
        #expect(first == 1)
        #expect(holder.end(1, now: 1) == .stop)
        #expect(slot.vacate() == true, "a boot under way is a VM to stop")
        #expect(slot.vacate() == false, "once")
        #expect(holder.admit(agent: "claude", relayPorts: [2], now: 2)
            == .start(session: 2, ordinal: 0, stopFirst: false, action: .boot))
        #expect(slot.begin() == nil)
        // The first boot ends: its VM is nobody's but the stop's.
        #expect(slot.booted(1) == false)
        #expect(slot.failed(1) == false, "and it takes no session of the second run with it")
        #expect(slot.begin() == nil)
        slot.stopped()
        #expect(slot.begin() == 2)
        #expect(slot.booted(2) == true)
        #expect(slot.begin() == nil)
    }

    @Test func aFailedBootLeavesRoomForTheNext() {
        var slot = BoxVMSlot()
        #expect(slot.vacate() == false)
        #expect(slot.begin() == 1)
        #expect(slot.failed(1) == true)
        #expect(slot.begin() == 2)
        #expect(slot.booted(1) == false)
        #expect(slot.booted(2) == true)
        #expect(slot.vacate() == true)
    }

    /// The boot run leaves while a lane session runs: the boot relays to
    /// the departed run's Mac ports shut, a port both runs relay stays open
    /// until the last of them ends, and then the VM stops.
    @Test func bootRelaysShutPerPortOnceNoLiveSessionRelaysThem() {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "claude", relayPorts: [1, 2], now: 0)
        holder.ready(now: 1)
        #expect(holder.admit(agent: "codex", relayPorts: [3, 2], now: 2)
            == .start(session: 2, ordinal: 1, stopFirst: false, action: .reattach, lane: 0, lanePorts: [3]))
        #expect(holder.openRelayPorts == [1, 2, 3])
        #expect(holder.relayReferences[2] == 2)
        #expect(holder.end(1, now: 3) == .nothing)
        #expect(holder.relaysOpen)
        #expect(holder.openRelayPorts == [2, 3])
        #expect(holder.end(2, now: 4) == .stop)
        #expect(holder.openRelayPorts.isEmpty && holder.relaysOpen == false)
    }

    @Test func aDetachedSessionKeepsItsRelayPortsOpen() {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "claude", relayPorts: [1, 2], now: 0)
        holder.ready(now: 1)
        holder.detach(1)
        #expect(holder.openRelayPorts == [1, 2])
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

    /// Runs `round` until it returns a value, on a fresh port each time.
    /// Nothing reserves a port between one listener's stop and the next one's
    /// start: a test running beside this one can take it, and a probe that
    /// gets no answer in time counts it as taken. Both rightly end in another
    /// port, so one lost port proves nothing. A listener that never takes a
    /// free warm port loses every round.
    private static func regained<Value>(rounds: Int = 10, _ round: () throws -> Value?) throws -> Value {
        for _ in 0..<rounds {
            if let value = try round() { return value }
        }
        return try #require(nil as Value?, "no free warm port was taken in \(rounds) rounds")
    }

    @Test func theEgressProxyTakesTheWarmPortWhenFreeAndNeverAnotherProcesssPort() throws {
        let (again, port) = try Self.regained { () -> (EgressProxy, Int)? in
            let first = EgressProxy(policy: EgressHostPolicy(allowedHosts: ["api.example.com"]), record: { _ in })
            let port = try first.start().get()
            first.stop()
            let again = EgressProxy(policy: EgressHostPolicy(allowedHosts: ["api.example.com"]), record: { _ in })
            let clock = ContinuousClock()
            let began = clock.now
            guard try again.start(preferring: port).get() == port else {
                again.stop()
                return nil
            }
            print("rv warm start: egress proxy rebinds its warm port in \(began.duration(to: clock.now))")
            return (again, port)
        }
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
        let (again, port) = try Self.regained { () -> (SecretGateway, Int)? in
            let first = SecretGateway(transport: transport, audit: { _ in true })
            let port = try first.start().get()
            first.stop()
            let again = SecretGateway(transport: transport, audit: { _ in true })
            guard try again.start(preferring: port).get() == port else {
                again.stop()
                return nil
            }
            return (again, port)
        }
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
