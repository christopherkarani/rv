/// A shared box for parallel agents (plan piece 1.6): several agents in one
/// project share its VM, each joining agent in its own git worktree on its
/// own branch (`rv/<agent>-<n>`), with its own guest home and its own rv
/// services, and each one's work comes home on its own as that branch.
///
/// - Seats: the first agent works in the project tree; a joining agent
///   gets a worktree beside it, a branch and a home (``BoxAgentSeat``).
/// - Lanes: the VM's relays to the Mac are fixed at boot, and every rv run
///   brings its own proxy port. A joining run takes a spare relay lane the
///   VM was booted with; a guest relay started for that session listens on
///   the run's own ports, so its proxy and gateway URLs keep their values
///   (``BoxSeatLanes``).
/// - The way home: when a joining agent ends, its worktree (commits and
///   uncommitted edits, as one snapshot commit) leaves the VM as a git
///   bundle (``BoxSeatExport``); rv fetches it into your repository as the
///   seat's branch and writes no other ref (`BoxSeatHomecoming`).
/// - The roster: the holder lists the seats it holds (``BoxSeatRoster``),
///   which `rv box list` shows.
///
/// Agents in one box run as one guest user: the VM walls them off from the
/// Mac, not from each other.
///
/// Compiled into two modules like `BoxProjectVM.swift`:
/// `Packages/rv-microvm/Sources/RVMicroVMCore/BoxSharedSeat.swift` is a
/// symlink to this file. Keep it pure: no imports, no I/O, no clock reads.

// MARK: - Seats

extension BoxAgentSeat {
    /// Seat numbers a branch name can carry (`rv/codex-1` ... `rv/codex-99`).
    package static let maxOrdinal = 99
    /// Where joining agents' homes live, inside the guest home.
    package static let seatHomes = ".rv-seats"

    /// `<agent>-<n>` for a joining agent; nil for the first (ordinal 0),
    /// an unusable agent name or a seat past ``maxOrdinal``.
    package static func seatName(agent: String, ordinal: Int) -> String? {
        guard (1...maxOrdinal).contains(ordinal), isAgentName(agent) else { return nil }
        return "\(agent)-\(ordinal)"
    }

    /// The branch a joining agent works on: `rv/<agent>-<n>`.
    package static func branch(agent: String, ordinal: Int) -> String? {
        seatName(agent: agent, ordinal: ordinal).map { "rv/\($0)" }
    }

    /// Whether `name` has the form ``seatName(agent:ordinal:)`` makes. Names
    /// that come back from the VM or from disk are checked with this before
    /// they reach a path, a ref or a line.
    package static func isSeatName(_ name: String) -> Bool {
        guard let dash = name.lastIndex(of: "-") else { return false }
        let agent = String(name[..<dash])
        let number = name[name.index(after: dash)...]
        guard isAgentName(agent), !number.isEmpty, number.count <= 2, number.first != "0",
            number.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let ordinal = Int(number)
        else { return false }
        return (1...maxOrdinal).contains(ordinal)
    }

    /// Whether `branch` is a seat branch, `rv/<seat name>`.
    package static func isSeatBranch(_ branch: String) -> Bool {
        branch.hasPrefix("rv/") && isSeatName(String(branch.dropFirst(3)))
    }

    /// A joining agent's own home: rv stages its settings and login
    /// stand-ins (which name its own rv services) there, never over the
    /// first agent's.
    package static func homeDirectory(home: String, seat: String) -> String {
        var root = home
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        return "\(root)/\(seatHomes)/\(seat)"
    }

    /// Guest argv, run as the image's user, that prepares a joining
    /// agent's seat: its home folder, then its worktree on `branch`, made
    /// once. A branch that exists is checked out again (the seat's earlier
    /// work); a new one starts at the project's HEAD, which is recorded as
    /// `refs/rv/base/<seat>` so the way home sends only what is new. Paths
    /// and names travel as positional arguments, never inside the script.
    /// Fails (nonzero) when the project is not a git repository.
    package static func seatArguments(projectPath: String, directory: String, branch: String, home: String) -> [String] {
        [
            "/bin/sh", "-c",
            """
            set -eu
            mkdir -p -m 700 -- "$4"
            test -e "$2/.git" && exit 0
            git -C "$1" rev-parse --verify --quiet HEAD >/dev/null
            git -C "$1" worktree prune
            if git -C "$1" show-ref --verify --quiet "refs/heads/$3"; then
                exec git -C "$1" worktree add --quiet "$2" "$3"
            fi
            git -C "$1" update-ref "refs/rv/base/${3#rv/}" HEAD
            exec git -C "$1" worktree add --quiet -b "$3" "$2" HEAD
            """,
            "rv-seat", projectPath, directory, branch, home,
        ]
    }
}

// MARK: - The way home for a joining agent

/// The guest half of bringing a joining agent's work home: its worktree
/// as one commit (the agent's commits, plus a snapshot commit of anything
/// uncommitted, made through a scratch index so the agent's own index and
/// branch are untouched), written to stdout as a git bundle of
/// `refs/rv/home/<seat>` without what the project already had when the
/// seat was made. Nothing on stdout (exit 0) when there is nothing new.
package enum BoxSeatExport {
    /// The ref the bundle carries, in the guest and in the bundle.
    package static func homeRef(seat: String) -> String { "refs/rv/home/\(seat)" }

    package static func guestArguments(worktree: String, seat: String) -> [String] {
        [
            "/bin/sh", "-c",
            """
            set -eu
            cd -- "$1"
            seat=$2
            head=$(git rev-parse --verify --quiet HEAD)
            scratch=$(mktemp -d)
            trap 'rm -rf "$scratch"' EXIT
            GIT_INDEX_FILE="$scratch/index" git read-tree "$head"
            GIT_INDEX_FILE="$scratch/index" git add -A .
            tree=$(GIT_INDEX_FILE="$scratch/index" git write-tree)
            snap=$head
            if [ "$tree" != "$(git rev-parse "$head^{tree}")" ]; then
                name=$(git config user.name || echo rv)
                email=$(git config user.email || echo rv@localhost)
                snap=$(GIT_AUTHOR_NAME="$name" GIT_AUTHOR_EMAIL="$email" GIT_COMMITTER_NAME="$name" \\
                    GIT_COMMITTER_EMAIL="$email" git commit-tree "$tree" -p "$head" -m "rv: uncommitted work of $seat")
            fi
            git update-ref "refs/rv/home/$seat" "$snap"
            if base=$(git rev-parse --verify --quiet "refs/rv/base/$seat"); then
                git merge-base --is-ancestor "$snap" "$base" && exit 0
                exec git bundle create --quiet - "refs/rv/home/$seat" "^$base"
            fi
            exec git bundle create --quiet - "refs/rv/home/$seat"
            """,
            "rv-seat-export", worktree, seat,
        ]
    }
}

extension BoxProjectVMLayout {
    /// Joining agents' bundles, `<seat>.bundle`, for rv to fetch home.
    package var seatBundles: String { "\(homecoming)/seats" }
    /// The holder's list of the seats it holds (``BoxSeatRoster``).
    package var seatRoster: String { "\(directory)/seats.json" }

    package func seatBundle(_ seat: String) -> String? {
        BoxAgentSeat.isSeatName(seat) ? "\(seatBundles)/\(seat).bundle" : nil
    }
}

// MARK: - Relay lanes

/// Spare relays a VM is booted with, so runs that bring other rv services
/// can join it. Each lane is ``portsPerLane`` guest unix sockets that the
/// runtime relays to host sockets the holder listens on; nothing listens
/// on guest loopback for them until a joining session's own guest relay
/// does, on that run's ports, and the holder points the lane's host side
/// at the same ports. The lane goes back when the session ends.
package enum BoxSeatLanes {
    /// Joining agents at once beside the agents on the boot relays.
    package static let lanes = 3
    /// A run's ports beyond the boot relays: its proxy and MCP bridge (the
    /// gateway is the workspace's and usually relayed already).
    package static let portsPerLane = 3

    /// The guest socket of one lane slot, inside `socketDirectory`.
    package static func guestSocket(socketDirectory: String, lane: Int, slot: Int) -> String {
        "\(socketDirectory)/lane\(lane)-\(slot).sock"
    }

    /// The host socket of one lane slot, inside the boot's relay folder.
    package static func hostSocket(relayDirectory: String, lane: Int, slot: Int) -> String {
        "\(relayDirectory)/l\(lane)-\(slot).sock"
    }

    /// Every lane slot, lane by lane.
    package static var slots: [(lane: Int, slot: Int)] {
        (0..<lanes).flatMap { lane in (0..<portsPerLane).map { (lane: lane, slot: $0) } }
    }

    /// The ports of `relayPorts` a joining run needs relayed on a lane: the
    /// ones the VM does not relay already, in order, without duplicates.
    package static func lanePorts(relayPorts: [Int], booted: [Int]) -> [Int] {
        var out: [Int] = []
        for port in relayPorts where !booted.contains(port) && !out.contains(port) { out.append(port) }
        return out
    }

    /// argv of the guest relay for one joining session: each port on guest
    /// loopback, forwarded to its slot's socket. Nil for an unknown lane,
    /// too many ports or a port out of range.
    package static func relayArguments(relayPath: String, socketDirectory: String, lane: Int, ports: [Int]) -> [String]? {
        relayArguments(relayPath: relayPath, lane: lane, ports: ports) { slot in
            guestSocket(socketDirectory: socketDirectory, lane: lane, slot: slot)
        }
    }

    /// The same with the way out of the guest that `end` names for a slot.
    package static func relayArguments(
        relayPath: String, lane: Int, ports: [Int], end: (_ slot: Int) -> String
    ) -> [String]? {
        guard (0..<lanes).contains(lane), ports.count <= portsPerLane, ports.allSatisfy(BoxPortGrants.isPort),
            Set(ports).count == ports.count
        else { return nil }
        return [relayPath] + ports.enumerated().map { slot, port in
            "\(port)=\(end(slot))"
        }
    }
}

// MARK: - The roster (`rv box list`)

/// The seats one holder holds, written beside the VM's disks whenever they
/// change and removed when the holder exits. rv reads it as data from
/// another process: names that are not seat names are dropped, and a
/// roster whose holder is gone is no roster.
package struct BoxSeatRoster: Codable, Equatable, Sendable {
    package struct Seat: Codable, Equatable, Sendable {
        package var agent: String
        /// 0 for the agent in the project tree.
        package var ordinal: Int
        /// `rv/<agent>-<n>`; nil in the project tree, or when the project
        /// is not a git repository and the agent shares the tree.
        package var branch: String?
        package var detached: Bool

        package init(agent: String, ordinal: Int, branch: String?, detached: Bool) {
            self.agent = agent
            self.ordinal = ordinal
            self.branch = branch
            self.detached = detached
        }
    }

    package var schema: Int = 1
    package var holderPID: Int32
    package var seats: [Seat]
    /// When the box's VM began resting (``BoxRest``), seconds since 1970;
    /// nil while it is awake. Older holders never write it.
    package var restingSince: Double? = nil
    /// Box ports open on this Mac now (`http://localhost:<port>`), for
    /// `rv box list` and the line when the box ends (Chris, 23 Dec 2026:
    /// there, never over the agent's screen). Older holders never write it.
    package var ports: [Int]? = nil

    package init(holderPID: Int32, seats: [Seat], restingSince: Double? = nil, ports: [Int]? = nil) {
        self.holderPID = holderPID
        self.seats = seats
        self.restingSince = restingSince
        self.ports = ports
    }

    /// The open ports worth naming: real port numbers, once each, in order.
    package var openPorts: [Int] {
        Array(Set((ports ?? []).filter { (1...65535).contains($0) })).sorted()
    }

    /// The holder's sessions as seats, by ordinal. `branches` maps a
    /// session id to the branch its worktree is on.
    package static func of(
        _ holder: BoxWarmHolder, branches: [Int: String], holderPID: Int32, restingSince: Double? = nil,
        ports: [Int] = []
    ) -> BoxSeatRoster {
        BoxSeatRoster(
            holderPID: holderPID,
            seats: holder.sessions.sorted { $0.ordinal < $1.ordinal }.map {
                Seat(agent: $0.agent, ordinal: $0.ordinal, branch: branches[$0.id], detached: $0.detached)
            },
            restingSince: restingSince.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
            ports: ports.isEmpty ? nil : ports.sorted())
    }

    /// Only the seats whose names rv would have made; nil for another schema.
    package func checked() -> BoxSeatRoster? {
        guard schema == 1, holderPID > 0 else { return nil }
        let kept = seats.filter { seat in
            guard BoxAgentSeat.isAgentName(seat.agent), (0...BoxAgentSeat.maxOrdinal).contains(seat.ordinal) else {
                return false
            }
            guard let branch = seat.branch else { return true }
            return BoxAgentSeat.isSeatBranch(branch)
        }
        let since = restingSince.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let open = openPorts
        return BoxSeatRoster(
            holderPID: holderPID, seats: kept, restingSince: kept.isEmpty ? nil : since,
            ports: kept.isEmpty || open.isEmpty ? nil : open)
    }
}

// MARK: - Lines

package enum BoxSeatLines {
    /// The joining agent's start line.
    package static func joined(branch: String) -> String { "joined · worktree \(branch)" }

    /// The branch a `joined` line names; the Ready row says it instead.
    package static func joinedBranch(_ line: String) -> String? {
        let prefix = "joined · worktree "
        guard line.hasPrefix(prefix) else { return nil }
        var branch = Substring(line.dropFirst(prefix.count))
        while let last = branch.last, last.isWhitespace { branch = branch.dropLast() }
        return BoxAgentSeat.isSeatBranch(String(branch)) ? String(branch) : nil
    }

    /// The run's note as the guest command starts (terminal runs only).
    /// A run that prints nothing until it is done (`pi -p`) is Ready at
    /// this note rather than at its first output.
    package static let agentStarting = "agent starting"

    /// Lines the run prints as they are, without its own prefix.
    package static func isStartLine(_ line: String) -> Bool { line.hasPrefix("joined · ") }
}

// MARK: - One VM on one box's disks

/// The holder's one VM: never two on a box's disks. ``BoxWarmHolder`` says
/// what the agents need (its VM is cold as soon as the last one leaves, a
/// boot under way included); this says what is really there, so a new boot
/// waits until the one everybody left has ended and its VM stopped.
package struct BoxVMSlot: Equatable, Sendable {
    private enum State: Equatable, Sendable {
        case empty
        case booting(Int)
        case up
        case stopping
    }

    private var state = State.empty
    private var boots = 0

    package init() {}

    /// A boot begins: its number, or nil while a VM is up, booting or
    /// stopping here.
    package mutating func begin() -> Int? {
        guard state == .empty else { return nil }
        boots += 1
        state = .booting(boots)
        return boots
    }

    /// `boot` finished: true when its VM is the box's now, false when
    /// everybody left meanwhile (whoever called ``vacate()`` stops it).
    package mutating func booted(_ boot: Int) -> Bool {
        guard state == .booting(boot) else { return false }
        state = .up
        return true
    }

    /// `boot` failed and left nothing. False when it was given up already.
    package mutating func failed(_ boot: Int) -> Bool {
        guard state == .booting(boot) else { return false }
        state = .empty
        return true
    }

    /// Nobody needs the VM: true when the caller has one to stop, up or
    /// still booting.
    package mutating func vacate() -> Bool {
        switch state {
        case .empty, .stopping: return false
        case .booting, .up:
            state = .stopping
            return true
        }
    }

    /// The VM ``vacate()`` handed over is gone.
    package mutating func stopped() {
        if state == .stopping { state = .empty }
    }
}

// MARK: - The warm holder (1.6)

/// Bookkeeping of the process that holds one project's VM: which agent
/// sessions live in it, which seats they took, and what the VM does next.
/// Wraps ``BoxVMLifecycle``; a session that detached still counts as
/// attached, so the VM never stops under a running agent.
///
/// The VM's relays to the Mac (rv's proxy and gateway ports of the run
/// that booted it) are fixed at boot, and those ports belong to that
/// run's rv runtime. So:
/// - A run with other rv services joins a busy VM on a spare relay lane
///   (``BoxSeatLanes``), while one is free.
/// - A detached session is handed back only to a run with the same relay
///   ports and guest environment, i.e. the same rv services. When every
///   session is detached, a run with other ones ends the stale detached
///   sessions and boots the VM afresh with its own relays.
/// - A run with the VM's boot relay ports (the same rv services) starts in
///   a seat on the boot relays, no lane; one that matches a detached
///   session of its agent reattaches it.
/// - The VM stops when the last session ends; the next run boots it.
/// - A boot relay carries connections only while a live session relays
///   its port (``openRelayPorts``); the lanes only while ``relaysOpen``,
///   and a lane is the session's and closes with it.
package struct BoxWarmHolder: Equatable, Sendable {
    package struct Session: Equatable, Sendable {
        package let id: Int
        package let agent: String
        /// ``BoxAgentSeat`` ordinal: 0 works in the project tree.
        package let ordinal: Int
        /// The owner detached; the guest process keeps running.
        package var detached: Bool
        /// The run's relay ports and guest environment (`NAME=VALUE`).
        package var relayPorts: [Int] = []
        package var environment: [String] = []
        /// The relay lane a run with other rv services took; nil on the
        /// boot relays.
        package var lane: Int? = nil
        /// The ports relayed on `lane`.
        package var lanePorts: [Int] = []
        /// The run that stepped away stays up, parked, so the agent keeps
        /// its rv services (proxy, gateway) while nobody watches; any run
        /// of its agent can then take it back.
        package var parked: Bool = false
    }

    package enum Admission: Equatable, Sendable {
        /// Start a new guest process. `stopFirst`: the VM was booted for
        /// other rv services and must be stopped before `action`; `ending`
        /// lists the stale detached sessions that stop with it. `lane`:
        /// the relay lane the session takes, relaying `lanePorts`.
        case start(
            session: Int, ordinal: Int, stopFirst: Bool, action: BoxVMAction, ending: [Int] = [], lane: Int? = nil,
            lanePorts: [Int] = [])
        /// Hand the terminal back to a detached session.
        case reattach(session: Int)
        case refuse(String)
    }

    package private(set) var warmth: BoxVMWarmth = .cold
    package private(set) var sessions: [Session] = []
    /// The relay ports the running VM was booted with.
    package private(set) var bootedRelayPorts: [Int]?
    private var nextSessionID = 1

    package init() {}

    /// Whether the VM's relays to the Mac may carry connections: only
    /// while a session (attached or detached) runs behind its rv services.
    package var relaysOpen: Bool { sessions.isEmpty == false }

    /// How many live sessions (attached or detached) relay each Mac port,
    /// on the boot relays or a lane. A port a departed run brought has no
    /// count: its relay stays shut, as that port may have changed hands.
    package var relayReferences: [Int: Int] {
        var counts: [Int: Int] = [:]
        for session in sessions {
            for port in Set(session.relayPorts) { counts[port, default: 0] += 1 }
        }
        return counts
    }

    /// The Mac ports the VM's relays may reach now: those some live
    /// session relays (``relayReferences``). Every other relay is shut.
    package var openRelayPorts: Set<Int> { Set(relayReferences.keys) }

    /// One agent asks to run with `relayPorts` and `environment`. A
    /// detached session of the same agent on the same rv services is
    /// reattached; otherwise it takes the lowest free seat, on a spare
    /// relay lane when it brings other rv services than the VM booted with.
    package mutating func admit(agent: String, relayPorts: [Int], environment: [String] = [], now: Double) -> Admission {
        if let index = sessions.firstIndex(where: {
            $0.agent == agent && $0.detached
                && ($0.parked
                    || ($0.relayPorts == relayPorts && $0.environment == environment
                        && (bootedRelayPorts == relayPorts || $0.lane != nil)))
        }) {
            sessions[index].detached = false
            return .reattach(session: sessions[index].id)
        }
        var stopFirst = false
        var ending: [Int] = []
        var lane: Int?
        var lanePorts: [Int] = []
        if let booted = bootedRelayPorts, booted != relayPorts {
            if sessions.allSatisfy({ $0.detached && $0.parked == false }) {
                // Detached sessions behind rv services that ended: they stop
                // with the VM, which boots again on this run's relays.
                ending = sessions.map(\.id)
                sessions = []
                stopFirst = warmth != .cold
                warmth = .cold
            } else {
                switch joinLane(relayPorts: relayPorts, booted: booted) {
                case .failure(let refusal): return .refuse(refusal.line)
                case .success(let taken):
                    lane = taken.lane
                    lanePorts = taken.ports
                }
            }
        }
        let taken = Set(sessions.map(\.ordinal))
        guard let ordinal = (0...BoxAgentSeat.maxOrdinal).first(where: { !taken.contains($0) }) else {
            return .refuse("this box already holds as many agents as it seats; finish one first")
        }
        let (state, action) = BoxVMLifecycle.next(warmth, .attach, now: now)
        warmth = state
        if action == .boot || stopFirst { bootedRelayPorts = relayPorts }
        let session = Session(
            id: nextSessionID, agent: agent, ordinal: ordinal, detached: false, relayPorts: relayPorts,
            environment: environment, lane: lane, lanePorts: lanePorts)
        nextSessionID += 1
        sessions.append(session)
        return .start(
            session: session.id, ordinal: ordinal, stopFirst: stopFirst, action: action, ending: ending, lane: lane,
            lanePorts: lanePorts)
    }

    /// A free lane for a run whose ports differ from the boot relays. Its
    /// ports must not be relayed by another lane already: that relay goes
    /// when its session ends.
    private func joinLane(relayPorts: [Int], booted: [Int]) -> Result<(lane: Int, ports: [Int]), JoinRefusal> {
        let ports = BoxSeatLanes.lanePorts(relayPorts: relayPorts, booted: booted)
        guard ports.count <= BoxSeatLanes.portsPerLane, ports.allSatisfy(BoxPortGrants.isPort) else {
            return .failure(JoinRefusal("another agent in this project runs behind different rv services; finish it first"))
        }
        let busy = Set(sessions.flatMap(\.lanePorts))
        guard busy.isDisjoint(with: ports) else {
            return .failure(JoinRefusal("another agent in this box already relays one of this run's ports; finish it first"))
        }
        let used = Set(sessions.compactMap(\.lane))
        guard let lane = (0..<BoxSeatLanes.lanes).first(where: { !used.contains($0) }) else {
            return .failure(JoinRefusal(
                "this box already runs \(sessions.count) agents, as many as share it at once; finish one first"))
        }
        return .success((lane, ports))
    }

    private struct JoinRefusal: Error {
        let line: String
        init(_ line: String) { self.line = line }
    }

    /// The VM finished booting or resuming.
    package mutating func ready(now: Double) {
        warmth = BoxVMLifecycle.next(warmth, .ready, now: now).state
    }

    /// The owner detached `session`; the VM stays as it is.
    package mutating func detach(_ session: Int, parked: Bool = false) {
        guard let index = sessions.firstIndex(where: { $0.id == session }) else { return }
        sessions[index].detached = true
        if parked { sessions[index].parked = true }
    }

    /// The parked run of `session` went away, and its rv services with it.
    package mutating func unpark(_ session: Int) {
        guard let index = sessions.firstIndex(where: { $0.id == session }) else { return }
        sessions[index].parked = false
    }

    /// The session's guest process ended (or its start failed). Returns
    /// `.stop` when it was the last one: the VM stops (its guest processes
    /// and relays with it) and the next run boots it again. Its lane, if it
    /// had one, is free again.
    @discardableResult
    package mutating func end(_ session: Int, now: Double) -> BoxVMAction {
        guard let index = sessions.firstIndex(where: { $0.id == session }) else { return .nothing }
        sessions.remove(at: index)
        let wasRunning = warmth != .cold
        warmth = BoxVMLifecycle.next(warmth, .detach, now: now).state
        guard sessions.isEmpty, wasRunning else { return .nothing }
        warmth = .cold
        bootedRelayPorts = nil
        return .stop
    }

    /// The VM died or was stopped; every session is gone with it.
    package mutating func lost() {
        warmth = .cold
        sessions = []
        bootedRelayPorts = nil
    }
}
