#if os(macOS)
import Darwin
import Foundation
import RVDomain
import Synchronization

/// The box ends when its agents do, even with nobody at it (approved 19 Dec
/// 2026, choice 4). The agent's own `rv` lands the box when the agent exits;
/// this watch, inside the workspace host, covers the rest:
///
/// - A micro-VM runtime nobody is attached to was left: its window closed or
///   its `rv` died (Ctrl-] d ends the run itself, so detaching never looks
///   like this). After ``leftGrace`` it gets the SIGHUP a closed terminal
///   sends, and the agent ends the normal way, its work exported first.
/// - Once every runtime has ended, no agent sits detached in the box's VM,
///   and no client has come for ``landGrace``, the host lands the work
///   (``BoxLanding``, nothing that runs on the Mac let in), closes the box
///   and exits. The VM's helper stops the VM when its last agent ends.
///   Never while the owner is being asked, or said no (``BoxLandingHold``).
///
/// A box the host can't land on its own (a path changed kind, a name was
/// replaced outside it) stays open, with a record bare `rv` shows.
enum WorkspaceHostSelfEnd {
    static let tick: TimeInterval = 2
    static let leftGrace: TimeInterval = 6
    static let landGrace: TimeInterval = 12
    /// How long a micro-VM runtime may run before its rv first attaches:
    /// the box boots and brings the folder in first, which took over six
    /// seconds on 22 Dec 2026 (``leftGrace`` then hung up Codex before it
    /// started). Past this its rv is taken to have died while starting.
    static let unattendedGrace: TimeInterval = 90
    /// How long a hung-up runtime still nobody's may run before it is
    /// ended, then this long again before it is killed: an agent may
    /// ignore SIGHUP (22 Dec 2026: a Claude in Pantaa_Website sat in its
    /// box for an hour with no window, and every new start for the folder
    /// waited on it and failed).
    static let endGrace: TimeInterval = 15

    /// What the watch saw on one tick.
    struct Look: Equatable, Sendable {
        var everRan: Bool
        var running: Int
        /// Micro-VM runtimes running whose rv attached once and let go.
        var left: [UUID]
        /// Micro-VM runtimes running that no rv has attached to yet.
        var unattended: [UUID] = []
        var detachedSeats: Int
        var connections: Int
        var accepting: Bool
        /// The owner kept the work in the box: only they bring it home.
        var held = false
    }

    enum Act: Equatable, Sendable {
        case wait
        case hangUp([UUID])
        /// Still running past ``endGrace``: SIGTERM, then (`force`) SIGKILL.
        case end([UUID], force: Bool)
        case land
    }

    /// The watch's state between ticks.
    struct Clock: Equatable, Sendable {
        var leftSince: [UUID: Double] = [:]
        var unattendedSince: [UUID: Double] = [:]
        var hungUp: Set<UUID> = []
        /// When each hung-up runtime got its SIGHUP, and how far its end went.
        var hungUpAt: [UUID: Double] = [:]
        var ending: [UUID: Bool] = [:]
        var idleSince: Double?
        var gaveUp = false
    }

    /// Pure: what to do now.
    static func next(_ look: Look, clock: inout Clock, now: Double) -> Act {
        guard look.accepting, clock.gaveUp == false else { return .wait }
        var due: [UUID] = []
        var still: [UUID: Double] = [:]
        for runtime in look.left where clock.hungUp.contains(runtime) == false {
            let since = clock.leftSince[runtime] ?? now
            still[runtime] = since
            if now - since >= leftGrace { due.append(runtime) }
        }
        clock.leftSince = still
        var waiting: [UUID: Double] = [:]
        for runtime in look.unattended where clock.hungUp.contains(runtime) == false {
            let since = clock.unattendedSince[runtime] ?? now
            waiting[runtime] = since
            if now - since >= unattendedGrace { due.append(runtime) }
        }
        clock.unattendedSince = waiting
        if due.isEmpty == false {
            clock.hungUp.formUnion(due)
            for runtime in due { clock.hungUpAt[runtime] = now }
            return .hangUp(due.sorted { $0.uuidString < $1.uuidString })
        }
        // Hung up and still nobody's: end it, then kill it. One that
        // someone came back to, or that ended, drops out.
        let nobodys = Set(look.left + look.unattended)
        clock.hungUpAt = clock.hungUpAt.filter { nobodys.contains($0.key) }
        clock.ending = clock.ending.filter { nobodys.contains($0.key) }
        // `ending`: absent = hung up only, false = SIGTERM sent, true = SIGKILL sent.
        for force in [false, true] {
            let ripe = clock.hungUpAt.filter { runtime, at in
                clock.ending[runtime] == (force ? false : nil) && now - at >= endGrace * (force ? 2 : 1)
            }.keys.sorted { $0.uuidString < $1.uuidString }
            if ripe.isEmpty == false {
                for runtime in ripe { clock.ending[runtime] = force }
                return .end(ripe, force: force)
            }
        }
        let idle = look.held == false && look.everRan && look.running == 0 && look.detachedSeats == 0 && look.connections == 0
        guard idle else {
            clock.idleSince = nil
            return .wait
        }
        let since = clock.idleSince ?? now
        clock.idleSince = since
        return now - since >= landGrace ? .land : .wait
    }

    /// The runtimes whose rv attached and let go.
    static func left(among facts: [WorkspaceRuntimeFact]) -> [UUID] {
        facts.filter { $0.running && $0.backend == .microvm && $0.left }.map(\.id)
    }

    /// The runtimes no rv has attached to yet. One whose VM is still coming
    /// up is not among them: whoever started it attaches once it runs, and
    /// a boot can take longer than any grace here.
    static func unattended(among facts: [WorkspaceRuntimeFact]) -> [UUID] {
        facts.filter { $0.running && $0.backend == .microvm && $0.established && $0.unattended }.map(\.id)
    }

    static func watch(_ server: WorkspaceHostServer) {
        guard let configDirectory = server.supervisor.boxConfigDirectory else { return }
        let thread = Thread { run(server, configDirectory: configDirectory) }
        thread.name = "rv-workspace-self-end"
        thread.start()
    }

    private static func run(_ server: WorkspaceHostServer, configDirectory: URL) {
        let origin = Date()
        var clock = Clock()
        while server.registry.withLock({ $0.retired }) == false {
            Thread.sleep(forTimeInterval: tick)
            let supervisor = server.supervisor
            let facts = supervisor.runtimeFacts()
            let project = supervisor.snapshot.originalPath.rawValue
            let seats = BoxSharedBox.roster(configDirectory: configDirectory, project: project)?.seats ?? []
            let look = Look(
                everRan: facts.isEmpty == false,
                running: facts.filter(\.running).count,
                left: left(among: facts), unattended: unattended(among: facts),
                detachedSeats: seats.filter(\.detached).count,
                connections: server.registry.withLock { $0.connections.count },
                accepting: supervisor.snapshot.phase.acceptsRuntime,
                held: BoxLandingHold(configDirectory: configDirectory, workspace: supervisor.id.rawValue).isHeld)
            switch next(look, clock: &clock, now: Date().timeIntervalSince(origin)) {
            case .wait:
                continue
            case .hangUp(let runtimes):
                runtimes.forEach { supervisor.hangUp($0) }
            case .end(let runtimes, let force):
                runtimes.forEach { supervisor.hangUp($0, signal: force ? SIGKILL : SIGTERM) }
            case .land:
                switch land(server, configDirectory: configDirectory, project: project) {
                case .closed: return
                // Someone came back, or another landing held the lock: watch again.
                case .again: clock.idleSince = nil
                case .stuck: clock.gaveUp = true
                }
            }
        }
    }

    enum Landed: Equatable { case closed, again, stuck }

    /// Lands and closes. `again`: try once the box is idle again; `stuck`:
    /// a record tells bare `rv`, and the watch stops.
    private static func land(_ server: WorkspaceHostServer, configDirectory: URL, project: String) -> Landed {
        let supervisor = server.supervisor
        let log = BoxLandingLog(configDirectory: configDirectory)
        guard let source = BoxHomecomingSource.read(
            workspace: supervisor.id.rawValue,
            lifecycleLog: WorkspaceHostLocation.lifecycleLog(in: configDirectory))
        else {
            log.append(stuck(project, "rv can't read where the box started"))
            return .stuck
        }
        let machine = BoxLandingMachine(
            source: source, boxRoot: project, trash: BoxTrash(configDirectory: configDirectory), log: log,
            agent: nil, by: .rv, now: Date.init,
            stillRunning: {
                let running = supervisor.runtimeFacts().filter(\.running).count
                let seats = BoxSharedBox.roster(configDirectory: configDirectory, project: project)?.seats ?? []
                return running + seats.filter(\.detached).count
                    + (server.registry.withLock { $0.connections.count } > 0 ? 1 : 0)
                    + (BoxLandingHold(configDirectory: configDirectory, workspace: supervisor.id.rawValue).isHeld ? 1 : 0)
            },
            letIn: { _ in [] },
            close: {
                switch server.closeAnnounced(excluding: nil) {
                case .success where supervisor.snapshot.phase == .closed:
                    return nil
                case .success:
                    return BoxLanding.CloseRefusal(reason: "the box did not close", retainedImage: nil)
                case .failure(.publishRejected(let image, let reason)):
                    return BoxLanding.CloseRefusal(
                        reason: reason.isEmpty ? "the host refused to publish the box" : reason,
                        retainedImage: image.isEmpty ? nil : image)
                case .failure(let error):
                    return BoxLanding.CloseRefusal(
                        reason: workspaceControlDetail(error) ?? "the box could not close", retainedImage: nil)
                }
            })
        switch BoxLanding.run(machine) {
        case .landed:
            server.retire(excluding: nil, notify: false)
            return .closed
        case .stillRunning(_, let trash?):
            // Landed next time, but without what was set aside now.
            log.append(stuck(project, "an agent came back while it landed" + setAside(trash)))
            return .again
        case .stillRunning(_, nil), .busy:
            return .again
        case .blocked(let paths):
            log.append(stuck(project, "\(paths.first ?? "a path") changed between a file and a folder"))
        case .replaced(let names, let trash):
            log.append(stuck(project, "\(names.first ?? "a file") was replaced outside the box" + setAside(trash)))
        case .editedWhileLanding(let names, _):
            log.append(stuck(project, "you edited \(names.first ?? "a file") while it landed"))
        case .unreadable(let path, let trash):
            log.append(stuck(project, "rv can't read \(path)" + setAside(trash)))
        case .tooLarge:
            log.append(stuck(project, "the box holds too many files to review"))
        case .notTheBox:
            log.append(stuck(project, "the box's folder is not the one rv recorded"))
        case .applyFailed(let path, _):
            log.append(stuck(project, "rv could not copy \(path)"))
        case .closeRefused(let refusal, _):
            log.append(stuck(project, refusal.reason))
        }
        return .stuck
    }

    /// Where a landing that stopped partway left what it took out of the box.
    static func setAside(_ trash: BoxTrashEntry?) -> String {
        trash.map { "; what rv set aside is in \($0.path)" } ?? ""
    }

    /// A record for bare `rv`: this box is still open and needs you.
    static func stuck(_ project: String, _ why: String) -> BoxLandingRecord {
        var record = BoxLandingRecord(
            project: project, agent: nil, startedAt: Date(), landedAt: Date(), files: 0, linesAdded: 0,
            linesRemoved: 0, by: .rv, undo: nil, held: [], heldIn: nil, yours: [], seen: false)
        record.stuck = String(why.prefix(200))
        return record
    }
}
#endif
