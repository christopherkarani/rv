#if os(macOS) || os(Linux)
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

    @Test("a command whose VM is still starting is not one nobody is at")
    func aStartingRuntimeIsNotLeft() {
        func fact(
            established: Bool, subscribed: Bool = false, running: Bool = true, backend: RuntimeIsolationBackend = .microvm
        ) -> WorkspaceRuntimeFact {
            WorkspaceRuntimeFact(
                id: UUID(), hookHost: nil, running: running, terminal: true, rows: 24, columns: 80, inputOwner: false,
                backend: backend, established: established, subscribed: subscribed)
        }
        let nobody = fact(established: true)
        let facts = [
            fact(established: false), fact(established: true, subscribed: true), fact(established: true, running: false),
            nobody,
        ]
        #expect(End.left(among: facts) == [nobody.id])
        // The lighter box's command as well; the Mac's cage has its own end.
        let lighter = fact(established: true, backend: .landlock)
        #expect(End.left(among: [lighter, fact(established: true, backend: .seatbelt)]) == [lighter.id])
        // It still counts as running, so the box does not close under it.
        #expect(facts.count(where: \.running) == 3)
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
