#if os(macOS)
import Foundation
import RVDomain
import Testing
@testable import RVIsolation

/// The host ends a box nobody is at: a left runtime gets SIGHUP, an idle
/// box lands after the grace, and anyone still there holds it open.
@Suite("The workspace host ends a box nobody is at")
struct WorkspaceHostSelfEndTests {
    typealias End = WorkspaceHostSelfEnd

    static func look(running: Int = 0, left: [UUID] = [], detached: Int = 0, connections: Int = 0) -> End.Look {
        End.Look(everRan: true, running: running, left: left, detachedSeats: detached, connections: connections,
                 accepting: true)
    }

    @Test("a micro-VM runtime nobody is attached to gets SIGHUP after the grace, once")
    func hangsUpALeftRuntime() {
        let runtime = UUID()
        var clock = End.Clock()
        #expect(End.next(Self.look(running: 1, left: [runtime]), clock: &clock, now: 0) == .wait)
        #expect(End.next(Self.look(running: 1, left: [runtime]), clock: &clock, now: End.leftGrace) == .hangUp([runtime]))
        #expect(End.next(Self.look(running: 1, left: [runtime]), clock: &clock, now: End.leftGrace + 2) == .wait)
    }

    @Test("a hung-up runtime still nobody's is ended, then killed; one someone came back to is not")
    func endsAnAgentThatIgnoresSIGHUP() {
        // 22 Dec 2026: a Claude with no window sat in its box for an hour,
        // and every new start for the folder failed behind it.
        let runtime = UUID()
        var clock = End.Clock()
        let left = Self.look(running: 1, left: [runtime])
        #expect(End.next(left, clock: &clock, now: 0) == .wait)
        #expect(End.next(left, clock: &clock, now: End.leftGrace) == .hangUp([runtime]))
        #expect(End.next(left, clock: &clock, now: End.leftGrace + End.endGrace - 1) == .wait)
        #expect(End.next(left, clock: &clock, now: End.leftGrace + End.endGrace) == .end([runtime], force: false))
        #expect(End.next(left, clock: &clock, now: End.leftGrace + End.endGrace + 2) == .wait)
        #expect(End.next(left, clock: &clock, now: End.leftGrace + 2 * End.endGrace) == .end([runtime], force: true))
        #expect(End.next(left, clock: &clock, now: End.leftGrace + 3 * End.endGrace) == .wait)
        var back = End.Clock()
        #expect(End.next(left, clock: &back, now: 0) == .wait)
        #expect(End.next(left, clock: &back, now: End.leftGrace) == .hangUp([runtime]))
        #expect(End.next(Self.look(running: 1), clock: &back, now: End.leftGrace + 2) == .wait)
        #expect(End.next(Self.look(running: 1), clock: &back, now: End.leftGrace + 3 * End.endGrace) == .wait)
    }

    @Test("a runtime its rv has not attached to yet is still starting: hung up only after the long grace")
    func waitsForItsRvToAttach() {
        // 22 Dec 2026: a box that took over six seconds to boot and bring
        // the folder in was hung up before Codex's rv attached.
        let runtime = UUID()
        var clock = End.Clock()
        var look = Self.look(running: 1)
        look.unattended = [runtime]
        #expect(End.next(look, clock: &clock, now: 0) == .wait)
        #expect(End.next(look, clock: &clock, now: End.leftGrace + 4) == .wait)
        #expect(End.next(look, clock: &clock, now: End.unattendedGrace) == .hangUp([runtime]))
        #expect(End.next(look, clock: &clock, now: End.unattendedGrace + 2) == .wait)
    }

    @Test("a command whose VM is still starting is not one its rv never came to")
    func aStartingRuntimeIsNotUnattended() {
        func fact(established: Bool, left: Bool = false, unattended: Bool = false, running: Bool = true) -> WorkspaceRuntimeFact {
            WorkspaceRuntimeFact(
                id: UUID(), hookHost: nil, running: running, terminal: true, rows: 24, columns: 80, inputOwner: false,
                backend: .microvm, established: established, left: left, unattended: unattended)
        }
        let nobodys = fact(established: true, unattended: true)
        let left = fact(established: true, left: true)
        let facts = [
            fact(established: false, unattended: true), fact(established: true),
            fact(established: true, unattended: true, running: false), nobodys, left,
        ]
        #expect(End.unattended(among: facts) == [nobodys.id])
        #expect(End.left(among: facts) == [left.id])
        // It still counts as running, so the box does not close under it.
        #expect(facts.count(where: \.running) == 4)
    }

    @Test("an idle box lands after the grace; an agent, a stepped-away seat or a client holds it")
    func landsWhenIdle() {
        var clock = End.Clock()
        #expect(End.next(Self.look(), clock: &clock, now: 0) == .wait)
        #expect(End.next(Self.look(), clock: &clock, now: End.landGrace) == .land)
        for busy in [Self.look(running: 1), Self.look(detached: 1), Self.look(connections: 1)] {
            var held = End.Clock()
            #expect(End.next(busy, clock: &held, now: 100) == .wait)
            #expect(End.next(busy, clock: &held, now: 200) == .wait)
        }
    }

    @Test("a box whose owner said no stays open until they bring it home")
    func ownerSaidNo() {
        var kept = Self.look()
        kept.held = true
        var clock = End.Clock()
        #expect(End.next(kept, clock: &clock, now: 0) == .wait)
        #expect(End.next(kept, clock: &clock, now: 1000) == .wait)
    }

    @Test("a box that never ran an agent, or that rv gave up on, is left alone")
    func leftAlone() {
        var clock = End.Clock()
        let never = End.Look(everRan: false, running: 0, left: [], detachedSeats: 0, connections: 0, accepting: true)
        #expect(End.next(never, clock: &clock, now: 0) == .wait)
        #expect(End.next(never, clock: &clock, now: 100) == .wait)
        var gaveUp = End.Clock()
        gaveUp.gaveUp = true
        #expect(End.next(Self.look(), clock: &gaveUp, now: 100) == .wait)
    }
}
#endif
