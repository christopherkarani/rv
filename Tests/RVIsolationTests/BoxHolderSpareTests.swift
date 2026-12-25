#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVIsolation
@testable import RVIsolationCore

/// When the run that started a box's holder ends, the holder is not killed
/// with it: the box's other agents run in its VM (19 Dec 2026, a second Pi
/// died with exit 137 the moment the first agent's window closed).
@Suite("Box holder survives the run that started it")
struct BoxHolderSpareTests {
    final class Table: ProcessTable {
        struct Entry {
            var identity: ProcessIdentity
            var session: pid_t?
            var running: ProcessExecutable?
        }
        var entries: [pid_t: Entry]
        /// A pid whose second lookup shows another process (reused).
        var reusedOnSecondLookup: pid_t?
        private var looked: [pid_t: Int] = [:]
        let failedListingIsEmptySession = false

        init(_ entries: [pid_t: Entry]) { self.entries = entries }

        func lookup(_ pid: pid_t) -> ProcessLookup {
            guard var entry = entries[pid] else { return .absent }
            looked[pid, default: 0] += 1
            if pid == reusedOnSecondLookup, looked[pid] == 2 { entry.identity.startSeconds += 1 }
            return .found(entry.identity)
        }
        func session(of pid: pid_t) -> pid_t? { entries[pid]?.session }
        func children(of pid: pid_t) -> [pid_t]? { [] }
        func userProcesses() -> [pid_t]? { [] }
        func holdsSocket(_ pid: pid_t, _ peer: GatewayPeer) -> Bool? { nil }
        func executable(_ pid: pid_t) -> ProcessExecutable? { entries[pid]?.running }
    }

    private func files() throws -> (directory: URL, helper: String, other: String) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-spare-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let helper = directory.appendingPathComponent("rv-microvm").path
        let other = directory.appendingPathComponent("node").path
        #expect(FileManager.default.createFile(atPath: helper, contents: Data("bin".utf8)))
        #expect(FileManager.default.createFile(atPath: other, contents: Data("js".utf8)))
        return (directory, helper, other)
    }

    private func entry(_ pid: pid_t, session: pid_t?, running: String?) -> Table.Entry {
        Table.Entry(
            identity: ProcessIdentity(pid: UInt32(pid), parent: 500, group: UInt32(pid), startSeconds: 9, startMicroseconds: 1),
            session: session, running: running.map(ProcessExecutable.path))
    }

    @Test func theHolderIsSparedAndEverythingElseStillDies() throws {
        let (directory, helper, other) = try files()
        defer { try? FileManager.default.removeItem(at: directory) }
        let table = Table([
            500: entry(500, session: 500, running: helper),  // the run itself
            501: entry(501, session: 501, running: helper),  // rv-microvm hold, own session
            502: entry(502, session: 500, running: helper),  // rv-microvm in the run's session
            503: entry(503, session: 503, running: other),  // another session leader
            504: entry(504, session: nil, running: helper),  // session unreadable
        ])
        let spared = BoxHolderSpare.holders(among: [500, 501, 502, 503, 504, 505], root: 500, helper: helper, in: table)
        #expect(spared == [501])
    }

    /// On Linux the VM is the holder's own child: a second command in the
    /// box lost it when the first one ended.
    @Test func whatTheHolderStartedStaysWithIt() throws {
        let (directory, helper, other) = try files()
        defer { try? FileManager.default.removeItem(at: directory) }
        func child(_ pid: pid_t, of parent: pid_t) -> Table.Entry {
            var entry = entry(pid, session: pid, running: other)
            entry.identity.parent = UInt32(parent)
            return entry
        }
        let table = Table([
            500: entry(500, session: 500, running: helper),
            501: child(501, of: 1),
            510: child(510, of: 501),  // the VM's keeper
            511: child(511, of: 510),  // the VM
            520: child(520, of: 500),  // something else the run left
            521: child(521, of: 520),
            530: child(530, of: 531), 531: child(531, of: 530),
        ])
        table.entries[501]?.running = .path(helper)
        let recorded: Set<pid_t> = [500, 501, 510, 511, 520, 521, 530, 599]
        #expect(BoxHolderSpare.holdersAndTheirs(among: recorded, root: 500, helper: helper, in: table) == [501, 510, 511])
        table.entries[501]?.running = .path(other)
        #expect(BoxHolderSpare.holdersAndTheirs(among: recorded, root: 500, helper: helper, in: table) == [])
    }

    @Test func aPidReusedDuringTheCheckIsNotSpared() throws {
        let (directory, helper, _) = try files()
        defer { try? FileManager.default.removeItem(at: directory) }
        let table = Table([501: entry(501, session: 501, running: helper)])
        table.reusedOnSecondLookup = 501
        #expect(BoxHolderSpare.holders(among: [501], root: 500, helper: helper, in: table).isEmpty)
    }

    @Test func aHelperPathThatNamesNothingSparesNothing() throws {
        let (directory, helper, _) = try files()
        defer { try? FileManager.default.removeItem(at: directory) }
        let table = Table([501: entry(501, session: 501, running: helper)])
        let gone = directory.appendingPathComponent("gone").path
        #expect(BoxHolderSpare.holders(among: [501], root: 500, helper: gone, in: table).isEmpty)
    }
}
