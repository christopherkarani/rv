import Foundation
import RVDomain
import RVIsolation
import RVPolicy

/// Every box, read from the machine: for `rv box list`, `rv box close` and
/// bare `rv`.
extension BoxRun {
    /// Open workspaces and leftovers, with the walls their runtimes used.
    static func listings(home: HomeDirectory) -> [BoxListing] {
        let runtimeLog = RVPolicyPaths.configDirectory(home: home)
            .appendingPathComponent("runtime-sessions.jsonl", isDirectory: false)
        let runtimes = RuntimeSessionLog.records(at: runtimeLog).map { (workspace: $0.workspaceSession, backend: $0.backend) }
        let found = WorkspaceHosts.unclosedWorkspaces().compactMap { found -> BoxListing? in
            var workspace = found.workspace
            let state: BoxListing.State
            var runningNow: Int?
            switch found.attachment {
            case .live(let endpoint):
                state = .open
                workspace = endpoint.workspace
                runningNow = runtimesRunning(endpoint)
            case .starting: state = .starting
            case .orphaned, .staleEndpoint: state = .unfinished
            case .recovering: state = .recovering
            case .blocked: state = .blocked
            case .absent, .unsupported: return nil
            }
            let configDirectory = RVPolicyPaths.configDirectory(home: home)
            let roster = BoxSharedBox.roster(configDirectory: configDirectory, project: found.project)
            let seats = roster?.seats ?? []
            let running = running(
                BoxRunNotes(configDirectory: configDirectory).live(in: found.project), seats: seats, now: Date())
            return BoxListing(
                project: found.project, workspace: workspace, state: state, lastActive: found.recordedAt,
                walls: BoxListRender.walls(for: workspace, runtimes: runtimes), agents: seats, running: running,
                runningNow: runningNow.map { $0 + seats.filter(\.detached).count },
                restingSince: roster?.restingSince.map { Date(timeIntervalSince1970: $0) })
        }
        return withHolds(found, holds: BoxHelperProbe.vmHolds() ?? [], inUse: BoxVMMemory.inUse())
    }

    /// What runs in a box: who the notes name, and the seats they don't
    /// (stepped away, or started by an older rv).
    static func running(_ notes: [BoxRunNote], seats: [BoxSeatRoster.Seat], now: Date) -> [BoxEndRender.Other] {
        var running = notes.map {
            BoxEndRender.Other(agent: $0.agent, place: $0.tty, seconds: now.timeIntervalSince($0.startedAt))
        }
        // A note says `antigravity` where the seat says `agy`; a command that
        // is no agent has its own name in one and none in the other.
        var named = running.map { BoxAgentLogin(agentName: $0.agent) }
        for seat in seats {
            if seat.detached {
                running.append(.init(agent: seat.agent, place: "stepped away (Ctrl-] d)", seconds: nil))
            } else if let index = named.firstIndex(of: BoxAgentLogin(agentName: seat.agent)) {
                named.remove(at: index)
            } else {
                running.append(.init(agent: seat.agent, place: nil, seconds: nil))
            }
        }
        return running
    }

    /// Micro-VMs still on: their memory on their box's row, and a row of
    /// their own when the box itself ended (an older rv left the VM on).
    static func withHolds(_ boxes: [BoxListing], holds: [BoxVMHold], inUse: [String: Int] = [:]) -> [BoxListing] {
        var boxes = boxes
        var orphans: [String: [BoxVMHold]] = [:]
        for hold in holds {
            guard let workspace = hold.workspace else { continue }
            let folder = canonical(workspace) ?? workspace
            if let index = boxes.firstIndex(where: { $0.project == workspace || (canonical($0.project) ?? $0.project) == folder }) {
                boxes[index].holds.append(hold.pid)
            } else {
                orphans[workspace, default: []].append(hold)
            }
        }
        for (workspace, held) in orphans.sorted(by: { $0.key < $1.key }) {
            boxes.append(BoxListing(
                project: workspace, workspace: UUID(), state: .vmOnly, lastActive: Date(), walls: ["vm"],
                holds: held.map(\.pid)))
        }
        // What each VM really holds, read from its own process: one VM per
        // box, found by the box disk it has open.
        for index in boxes.indices { boxes[index].memoryInUseMiB = BoxVMMemory.of(boxes[index].project, in: inUse) }
        return boxes
    }

    /// The runtimes a live host runs now; nil when it won't say.
    static func runtimesRunning(_ endpoint: WorkspaceEndpoint) -> Int? {
        guard case .success(let client) = WorkspaceClient.connect(endpoint) else { return nil }
        defer { _ = client.detach() }
        guard case .success(let runtimes) = client.listRuntimes() else { return nil }
        return runtimes.filter(\.running).count
    }

    /// rv images mounted over folders with no host and no record: a box
    /// that died mid-start, which `listings` cannot see.
    static func strandedMounts() -> [StrandedBoxMount] {
        #if os(Linux)
        // A box is a folder there: nothing is mounted over a project.
        []
        #else
        let disk = WorkspaceHosts.diskLeftovers()
        return disk.strandedMounts.compactMap { image in
            guard let folder = image.mountPoint,
                let mount = WorkspaceHosts.strandedMount(over: folder, disk: disk)
            else { return nil }
            return StrandedBoxMount(
                folder: folder, device: image.device ?? image.imagePath, restoresOnStart: mount.restoresOnStart)
        }
        #endif
    }
}
