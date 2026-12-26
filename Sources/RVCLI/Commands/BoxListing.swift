import Foundation
import RVDomain
import RVIsolation

/// One box `rv box list` shows: a project whose workspace never closed.
struct BoxListing: Equatable, Sendable {
    /// Where the box stands now, from the workspace host's own records.
    enum State: String, Equatable, Sendable, Encodable {
        /// A live workspace host holds it.
        case open
        /// Its host is still mounting.
        case starting
        /// Its host died before closing; starting the project recovers it.
        case unfinished
        /// Recovery is running now.
        case recovering
        /// Recovery stopped without destroying either copy of the work.
        case blocked
        /// No box record, but its micro-VM is still on (an older rv left
        /// its `rv-microvm hold` running after the box ended).
        case vmOnly = "vm-left-on"
    }

    /// Why a blocked box can't be put back by itself.
    enum Block: Equatable, Sendable {
        /// Its disk went away in a logout or restart. The folder is as it
        /// was before the box; the box's changes are safe in an image.
        case lostDisk
        /// rv can't prove which copy of the work is the person's.
        case unsure
    }

    var project: String
    /// The workspace session, to match runtime records.
    var workspace: UUID
    var state: State
    /// The newest lifecycle event's time.
    var lastActive: Date
    /// `cage` and/or `vm`, from the runtimes started in this workspace.
    var walls: [String] = []
    /// The agents in its shared VM now (``BoxSeatRoster``), seat by seat.
    var agents: [BoxSeatRoster.Seat] = []
    /// Who works in it now, as the agents' own `rv` and the VM name them.
    var running: [BoxEndRender.Other] = []
    /// Agents its host runs now; nil when rv could not ask (it then
    /// counts as working: nothing is closed over an agent).
    var runningNow: Int? = nil
    /// Its micro-VM's holds still running, and the memory its VM really
    /// holds on the Mac (nil when unknown; never the allowance).
    var holds: [Int32] = []
    var memoryInUseMiB: Int? = nil
    /// When its VM began resting (``BoxRest``); nil while awake.
    var restingSince: Date? = nil
    /// Set for a `blocked` box.
    var block: Block? = nil
    /// Box ports open on this Mac now (``BoxSeatRoster/openPorts``).
    var ports: [Int] = []
}

/// An rv image mounted over a folder with no box behind it: a host died
/// mid-start, and the folder's own files are hidden under the mount.
struct StrandedBoxMount: Equatable, Sendable {
    var folder: String
    var device: String
    /// The next start detaches it and puts the folder back (an orphan
    /// marker names it); otherwise it needs a hand detach.
    var restoresOnStart: Bool
}

/// What each box is doing, and `rv.boxes.v1`. Pure; ``BoxRows`` makes the
/// list's rows from it and ``BoxListView`` draws them.
enum BoxListRender {
    /// The wall words of the runtimes started in `workspace`, cage first.
    /// A macOS VM records as `microvm` too, so both VMs read `vm`.
    static func walls(for workspace: UUID, runtimes: [(workspace: UUID?, backend: String)]) -> [String] {
        let backends = Set(runtimes.filter { $0.workspace == workspace }.map(\.backend))
        var words: [String] = []
        if backends.contains(RuntimeIsolationBackend.seatbelt.rawValue)
            || backends.contains(RuntimeIsolationBackend.landlock.rawValue)
        {
            words.append("cage")
        }
        if backends.contains(RuntimeIsolationBackend.microvm.rawValue) { words.append("vm") }
        return words
    }

    /// Seconds a box with agents has rested; nil when it is awake.
    static func restingSince(_ box: BoxListing, now: Date) -> Double? {
        guard kind(box, now: now) == .working, let since = box.restingSince else { return nil }
        return max(0, now.timeIntervalSince(since))
    }

    static func isResting(_ box: BoxListing, now: Date) -> Bool { restingSince(box, now: now) != nil }

    /// What a box is doing, as the list and the close picker say it.
    enum Kind: Equatable {
        /// An agent works in it now.
        case working
        /// Its host is up but nothing runs: an older rv left it on.
        case idle
        /// Its host died; its work waits for the next start or a close.
        case unfinished
        /// Its host is mounting, and only just began.
        case starting
        /// Its host has been mounting for longer than any start takes.
        case stuck
        case recovering
        case blocked
        /// The box ended; its micro-VM did not.
        case vmOnly
    }

    /// A start past this is stuck, not slow.
    static let stuckAfter: TimeInterval = 180

    static func kind(_ box: BoxListing, now: Date) -> Kind {
        switch box.state {
        case .open: box.runningNow == 0 ? .idle : .working
        case .starting: now.timeIntervalSince(box.lastActive) > stuckAfter ? .stuck : .starting
        case .unfinished: .unfinished
        case .recovering: .recovering
        case .blocked: .blocked
        case .vmOnly: .vmOnly
        }
    }

    /// What the box's VM really holds on the Mac; nil when unknown.
    static func memoryMiB(_ box: BoxListing) -> Int? { box.memoryInUseMiB }

    struct Row: Encodable, Equatable {
        let project: String
        let state: BoxListing.State
        let walls: [String]
        let lastActive: Date
        let agents: [BoxSeatRoster.Seat]
        /// The memory its micro-VM holds while still on; nil when off.
        var vmMemoryMiB: Int? = nil
        /// Box ports open on this Mac (`http://localhost:<port>`).
        var ports: [Int] = []

        enum CodingKeys: String, CodingKey {
            case project, state, walls, agents, ports
            case lastActive = "last_active"
            case vmMemoryMiB = "vm_memory_mib"
        }

        /// `agents` only for a box with agents in it: rv.boxes.v1 rows
        /// without one read as before.
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(project, forKey: .project)
            try container.encode(state, forKey: .state)
            try container.encode(walls, forKey: .walls)
            try container.encode(lastActive, forKey: .lastActive)
            if !agents.isEmpty { try container.encode(agents, forKey: .agents) }
            if let vmMemoryMiB { try container.encode(vmMemoryMiB, forKey: .vmMemoryMiB) }
            if !ports.isEmpty { try container.encode(ports, forKey: .ports) }
        }
    }

    struct StrandedRow: Encodable, Equatable {
        let folder: String
        let device: String
        let restoresOnStart: Bool

        enum CodingKeys: String, CodingKey {
            case folder, device
            case restoresOnStart = "restores_on_start"
        }
    }

    struct Document: Encodable, Equatable {
        let schema = "rv.boxes.v1"
        let boxes: [Row]
        var stranded: [StrandedRow] = []

        enum CodingKeys: String, CodingKey {
            case schema, boxes
            case stranded = "stranded_mounts"
        }

        /// `stranded_mounts` only when there is one: rv.boxes.v1 reads as before.
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(schema, forKey: .schema)
            try container.encode(boxes, forKey: .boxes)
            if !stranded.isEmpty { try container.encode(stranded, forKey: .stranded) }
        }
    }

    static func document(_ boxes: [BoxListing], stranded: [StrandedBoxMount] = []) -> Document {
        Document(
            boxes: boxes.sorted { $0.lastActive > $1.lastActive }.map {
                Row(project: $0.project, state: $0.state, walls: $0.walls, lastActive: $0.lastActive, agents: $0.agents,
                    vmMemoryMiB: BoxListRender.memoryMiB($0), ports: $0.ports)
            },
            stranded: stranded.sorted { $0.folder < $1.folder }.map {
                StrandedRow(folder: $0.folder, device: $0.device, restoresOnStart: $0.restoresOnStart)
            }
        )
    }
}
