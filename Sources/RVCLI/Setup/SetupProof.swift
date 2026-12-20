#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVHooks
import RVIPC
import RVPolicy
import RVService
import Synchronization

/// How setup's test stop ended: rvd was asked about `rm -rf ~` and the
/// command was never run, whatever the answer.
enum SetupProofOutcome: Equatable, Sendable {
    /// rvd's engine denies it: rv stops it before it runs. `harm` is the
    /// stop card's headline (`deletes your whole home folder`); `ms` the
    /// round trip, for `stopped in 3 ms`.
    case stopped(harm: String? = nil, ms: Int? = nil)
    /// rvd answered allow: a guard that lets this through is broken.
    case letThrough
    /// rvd did not answer in time, or answered something that is neither
    /// (indeterminate, a skewed reply). Not proof either way.
    case noAnswer
}

/// The test stop setup shows (`Testing a stop`). The seam is a closure on
/// `SetupEnvironment` so tests and the doctor thread's proof call can stand
/// in; the live one asks rvd's engine over the hook-consult session (the
/// door hooks use, pinned to the installed rvd) with `explain`, a peek: no
/// decision-log row, no grant spent, no undo snapshot, nothing executed.
/// rvd's own service log records one `explain` line, as for any diagnostic.
enum SetupProof {
    /// The command rv must stop. Never run: it only ever travels as text.
    static let command = "rm -rf ~"
    /// The longest the test stop waits for rvd.
    static let timeout: TimeInterval = 3

    static func live(home: HomeDirectory) -> () -> SetupProofOutcome {
        {
            let client = ServiceClient.probing(home: home)
            let answer = Mutex(SetupProofOutcome.noAnswer)
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                let outcome = await ask(client, home: home)
                answer.withLock { $0 = outcome }
                done.signal()
            }
            guard done.wait(timeout: .now() + timeout) == .success else { return .noAnswer }
            return answer.withLock { $0 }
        }
    }

    private static func ask(_ client: ServiceClient, home: HomeDirectory) async -> SetupProofOutcome {
        guard let transport = client.transport else { return .noAnswer }
        do {
#if !canImport(XPC)
            let ack = try await transport.helloHookConsult(clientSemver: ProtocolVersion.serviceSemver)
            guard ack.protocolName == ProtocolVersion.name else { return .noAnswer }
#endif
            let began = ContinuousClock.now
            let reply = try await client.send(
                ExplainCall(params: ExplainParams(
                    request: GatedEvaluate.makeRequest(command: ShellCommand(rawValue: command), home: home))),
                using: transport,
                timeoutMs: Int(timeout * 1000),
                hookConsult: true)
            let took = ContinuousClock.now - began
            let ms = Int(took.components.seconds * 1000 + took.components.attoseconds / 1_000_000_000_000_000)
            return outcome(reply.result.decision, ms: ms)
        } catch {
            return .noAnswer
        }
    }

    /// Only a deny proves the stop; only an allow proves it broken.
    static func outcome(_ decision: Decision, ms: Int? = nil) -> SetupProofOutcome {
        switch decision {
        case .deny(let deny): .stopped(harm: harm(deny), ms: ms)
        case .allow: .letThrough
        case .indeterminate: .noAnswer
        }
    }
}

extension SetupProof {
    /// The stop card's headline for the test stop: the harm in plain
    /// words, the way every stop says it (`stopCard`).
    static func harm(_ deny: Deny) -> String? {
        let card = stopCard(command: ShellCommand(rawValue: command), deny: deny, voice: .live)
        return card.headlineIsHarm ? card.headline : nil
    }
}

/// After an upgrade, an answer only counts once it comes from the new rvd.
/// rv's health round trip carries the protocol version, not rv's, so setup
/// proves it another way: every rvd this user runs must be running the
/// binary now at `~/.local/bin/rvd`. Linux compares `/proc/<pid>/exe` with
/// the file; macOS checks each rvd started after the file was put in place
/// (its ctime, which install.sh's rename sets). The old rvd exits within
/// seconds of its binary changing (`ExecutableChangeProbe`), and launchd or
/// systemd start the new one. Anything unreadable reads as not current.
enum RvdIdentity {
    static func allCurrent(rvdPath: String) -> Bool {
        guard let pids = ownRvdPIDs(), pids.isEmpty == false else { return false }
        var file = stat()
        guard stat(rvdPath, &file) == 0 else { return false }
        return pids.allSatisfy { runs(pid: $0, file: file) }
    }

#if os(Linux)
    private static func ownRvdPIDs() -> [Int32]? {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return nil }
        let uid = getuid()
        var pids: [Int32] = []
        for entry in entries {
            guard let pid = Int32(entry) else { continue }
            var owner = stat()
            guard stat("/proc/\(entry)", &owner) == 0, owner.st_uid == uid,
                  let comm = try? String(contentsOfFile: "/proc/\(entry)/comm", encoding: .utf8),
                  comm.trimmingCharacters(in: .whitespacesAndNewlines) == "rvd"
            else { continue }
            pids.append(pid)
        }
        return pids
    }

    private static func runs(pid: Int32, file: stat) -> Bool {
        var exe = stat()
        guard stat("/proc/\(pid)/exe", &exe) == 0 else { return false }
        return exe.st_dev == file.st_dev && exe.st_ino == file.st_ino
    }
#else
    private static func ownRvdPIDs() -> [Int32]? {
        guard let pids = runningRVDaemonPIDs() else { return nil }
        return pids.filter { $0 != getpid() }
    }

    private static func runs(pid: Int32, file: stat) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
        let started = info.kp_proc.p_starttime
        let placed = file.st_ctimespec
        if started.tv_sec != placed.tv_sec { return started.tv_sec > placed.tv_sec }
        return Int(started.tv_usec) * 1000 >= Int(placed.tv_nsec)
    }
#endif
}
