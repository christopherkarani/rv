#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVIsolation
@testable import RVIsolationCore
@testable import RVSecrets

/// A `/proc` tree on disk. The Linux table reads it exactly as it reads the
/// kernel's, so the scan, the binary walk and group capture are exercised on
/// every host. pid 100 is "this process"; the connection is
/// `127.0.0.1:50000 -> 127.0.0.1:8080` with the client end at inode 2222.
final class ProcFixture {
    let root: String
    let selfPID: pid_t = 100
    let uid: uid_t = 1000
    let peer = GatewayPeer(port: 50_000, gatewayPort: 8080)
    static let clientInode = 2222
    private var locked: [String] = []

    static let tcpHeader = ProcFSParseTests.header
    static var connection: String {
        let little = ProcFSParse.hostIsLittleEndian
        let loopback = little ? "0100007F" : "7F000001"
        return tcpHeader
            + ProcFSParseTests.row(0, "\(loopback):1F90", "00000000:0000", state: "0A", inode: 900)
            + ProcFSParseTests.row(1, "\(loopback):1F90", "\(loopback):C350", inode: 1111)
            + ProcFSParseTests.row(2, "\(loopback):C350", "\(loopback):1F90", inode: clientInode)
    }

    init(selfLink: String? = nil, mountOptions: String = "rw", tcp: String? = connection) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-procfs-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root + "/self", withDestinationPath: selfLink ?? "\(selfPID)")
        try process(selfPID, parent: 1, group: selfPID, session: selfPID)
        try write("\(selfPID)/mountinfo", "23 28 0:22 / \(root) rw,nosuid shared:13 - proc proc \(mountOptions)\n")
        if let tcp { try write("\(selfPID)/net/tcp", tcp) }
        try write("\(selfPID)/net/tcp6", Self.tcpHeader)
    }

    deinit {
        for path in locked { chmod(path, 0o755) }
        try? FileManager.default.removeItem(atPath: root)
    }

    var table: ProcFSProcessTable { ProcFSProcessTable(root: root, uid: uid, selfPID: selfPID, hz: 100) }

    func process(
        _ pid: pid_t, parent: pid_t, group: pid_t, session: pid_t = 50, start: UInt64 = 1_000, state: String = "S",
        uids: [uid_t]? = nil, sockets: [Int] = [], exe: String? = nil
    ) throws {
        let ids = uids ?? Array(repeating: uid, count: 4)
        try write("\(pid)/stat",
            "\(pid) (proc \(pid))) \(state) \(parent) \(group) \(session) 0 -1 4194304 0 0 0 0 0 0 0 0 20 0 1 0 \(start) 0 0"
                + String(repeating: " 0", count: 28) + "\n")
        try write("\(pid)/status", "Name:\tproc\nUid:\t" + ids.map(String.init).joined(separator: "\t") + "\nGid:\t0\t0\t0\t0\n")
        let fd = "\(root)/\(pid)/fd"
        try FileManager.default.createDirectory(atPath: fd, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: fd + "/0", withDestinationPath: "/dev/null")
        try FileManager.default.createSymbolicLink(atPath: fd + "/1", withDestinationPath: "pipe:[77]")
        for (index, inode) in sockets.enumerated() {
            try FileManager.default.createSymbolicLink(atPath: fd + "/\(index + 3)", withDestinationPath: "socket:[\(inode)]")
        }
        if let exe {
            try FileManager.default.createSymbolicLink(atPath: "\(root)/\(pid)/exe", withDestinationPath: exe)
        }
        // The main thread; its table is `fd`, which the reader does not read twice.
        try FileManager.default.createDirectory(atPath: "\(root)/\(pid)/task/\(pid)", withIntermediateDirectories: true)
    }

    /// Another thread of `pid`, with a descriptor table of its own
    /// (`unshare(CLONE_FILES)`), holding `sockets`.
    func thread(_ pid: pid_t, _ tid: pid_t, sockets: [Int]) throws {
        let fd = "\(root)/\(pid)/task/\(tid)/fd"
        try FileManager.default.createDirectory(atPath: fd, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: fd + "/0", withDestinationPath: "/dev/null")
        for (index, inode) in sockets.enumerated() {
            try FileManager.default.createSymbolicLink(atPath: fd + "/\(index + 3)", withDestinationPath: "socket:[\(inode)]")
        }
    }

    /// An io_uring instance as descriptor `descriptor` of `pid` (or of its
    /// thread `thread`), with `fdinfo` as the kernel would print it.
    func ring(_ pid: pid_t, thread: pid_t? = nil, descriptor: Int = 9, fdinfo: String?) throws {
        let task = thread.map { "\(pid)/task/\($0)" } ?? "\(pid)"
        try FileManager.default.createSymbolicLink(
            atPath: "\(root)/\(task)/fd/\(descriptor)", withDestinationPath: ProcFSParse.ringLink)
        if let fdinfo { try write("\(task)/fdinfo/\(descriptor)", fdinfo) }
    }

    /// `fdinfo` of a ring with `files` registered, as Linux 6.18 prints it.
    static func ringInfo(files: [String]) -> String {
        "pos:\t0\nflags:\t02000002\nmnt_id:\t17\nino:\t1597616\nSqMask:\t0x3\nSqThread:\t-1\n"
            + "UserFiles:\t\(files.count)\n"
            + files.enumerated().map { "    \($0.offset): \($0.element)\n" }.joined()
            + "UserBufs:\t0\nPollList:\nCqOverflowList:\nNAPI:\tdisabled\n"
    }

    func table(maximumReads: Int) -> ProcFSProcessTable {
        ProcFSProcessTable(root: root, uid: uid, selfPID: selfPID, hz: 100, maximumReads: maximumReads)
    }

    func write(_ relative: String, _ text: String) throws {
        let url = URL(fileURLWithPath: root + "/" + relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func remove(_ relative: String) throws {
        try FileManager.default.removeItem(atPath: root + "/" + relative)
    }

    /// Unreadable, as `/proc/<pid>/fd` of a non-dumpable process is.
    func lock(_ relative: String) {
        let path = root + "/" + relative
        chmod(path, 0)
        locked.append(path)
    }

    func group(_ leader: pid_t) throws -> ProcessGroupFact {
        try #require(ProcessGroupRecovery.capture(pid: leader, in: table))
    }

    func verdict(_ group: ProcessGroupFact) -> GatewayPeerVerdict {
        GatewayPeerScan.verdict(peer, group: group, in: table)
    }
}

@Suite("ProcFS process table")
struct ProcFSProcessTableTests {
    /// Running as root reads through `chmod 0`; those cases then prove nothing.
    private var unprivileged: Bool { getuid() != 0 }

    // MARK: membership

    @Test func aDescendantHoldingTheClientSocketIsAMember() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.process(201, parent: 200, group: 200)
        try proc.process(202, parent: 201, group: 202, sockets: [ProcFixture.clientInode])
        #expect(proc.verdict(try proc.group(200)) == .member)
    }

    @Test func theLeaderHoldingItIsAMember() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, sockets: [5, ProcFixture.clientInode])
        #expect(proc.verdict(try proc.group(200)) == .member)
    }

    @Test func aProcessOutsideTheTreeHoldingItIsAnOutsider() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.process(201, parent: 200, group: 200, sockets: [1111])
        try proc.process(300, parent: 1, group: 300, sockets: [ProcFixture.clientInode])
        #expect(proc.verdict(try proc.group(200)) == .outsider)
    }

    /// `POSIX_SPAWN_SETPGROUP` lets a same-session process join any group.
    @Test func joiningTheLeadersGroupIsNotMembership() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.process(300, parent: 1, group: 200, sockets: [ProcFixture.clientInode])
        #expect(proc.verdict(try proc.group(200)) == .outsider)
    }

    @Test func aLeaderThatIsGoneReusedOrNoLongerLeadingIsUnverifiable() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, sockets: [ProcFixture.clientInode])
        var stale = try proc.group(200)
        stale.startMicroseconds += 1
        #expect(proc.verdict(stale) == .unverifiable)
        let gone = ProcessGroupFact(pgid: try #require(ValidatedPGID(555)), startSeconds: 10, startMicroseconds: 0)
        #expect(proc.verdict(gone) == .unverifiable)
        try proc.process(201, parent: 1, group: 7, state: "Z")
        let zombie = ProcessGroupFact(pgid: try #require(ValidatedPGID(201)), startSeconds: 10, startMicroseconds: 0)
        #expect(proc.verdict(zombie) == .unverifiable)
    }

    /// A terminal runtime's leader leads its session; an orphan of it that
    /// left the group and the tree still belongs to it.
    @Test func anOrphanInTheSessionTheLeaderLeadsIsAMember() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, session: 200)
        try proc.process(400, parent: 1, group: 400, session: 200, sockets: [ProcFixture.clientInode])
        #expect(proc.verdict(try proc.group(200)) == .member)
    }

    @Test func aSessionTheLeaderDoesNotLeadAdmitsNobody() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, session: 50)
        try proc.process(400, parent: 1, group: 400, session: 50, sockets: [ProcFixture.clientInode])
        #expect(proc.verdict(try proc.group(200)) == .outsider)
    }

    /// Another user's process is not listed; a setuid one of this user's
    /// (real uid ours) is, and unreadable descriptors leave it undecided.
    @Test(.enabled(if: getuid() != 0, "root reads through chmod 0"))
    func aSetuidSessionMemberWithUnreadableDescriptorsIsUnverifiable() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, session: 200)
        try proc.process(400, parent: 1, group: 400, session: 200, uids: [0, 0, 0, 0], sockets: [ProcFixture.clientInode])
        #expect(proc.verdict(try proc.group(200)) == .outsider)
        try proc.process(401, parent: 1, group: 401, session: 200, uids: [1000, 0, 0, 0])
        proc.lock("401/fd")
        #expect(proc.verdict(try proc.group(200)) == .unverifiable)
    }

    // MARK: failing closed

    @Test(.enabled(if: getuid() != 0, "root reads through chmod 0"))
    func unreadableDescriptorsBelowTheLeaderAreUnverifiableUnlessAMemberIsFound() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.process(201, parent: 200, group: 200)
        proc.lock("201/fd")
        #expect(proc.verdict(try proc.group(200)) == .unverifiable)
        try proc.process(202, parent: 200, group: 200, sockets: [ProcFixture.clientInode])
        #expect(proc.verdict(try proc.group(200)) == .member)
    }

    /// Any `stat` that cannot be read could be a child of the leader.
    @Test(arguments: ["garbage", "locked"])
    func anyUnreadableStatMakesTheTreeIncomplete(kind: String) throws {
        if kind == "locked" && unprivileged == false {
            // A cancelled case still prints as passed, so say so where it shows.
            Issue.record("not tested as root: root reads through chmod 0", severity: .warning)
            try Test.cancel("root reads through chmod 0")
        }
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.process(999, parent: 1, group: 999)
        if kind == "garbage" { try proc.write("999/stat", "999 (x\n") } else { proc.lock("999/stat") }
        #expect(proc.verdict(try proc.group(200)) == .unverifiable)
    }

    /// A `/proc` whose `self` is not this process belongs to another pid
    /// namespace: its pids are other processes, so nothing is read from it,
    /// not even one process's `stat` (a group could otherwise be captured
    /// from, or reported gone by, a stranger's entry).
    @Test(arguments: ["101", "nothing"])
    func aProcThatIsNotThisProcesssCannotTell(link: String) throws {
        let proc = try ProcFixture(selfLink: link)
        try proc.process(200, parent: 1, group: 200, exe: "/bin/sh")
        try proc.process(201, parent: 200, group: 200, sockets: [ProcFixture.clientInode])
        #expect(proc.table.lookup(200) == .unavailable)
        #expect(proc.table.session(of: 200) == nil)
        #expect(proc.table.executable(200) == nil)
        #expect(ProcessGroupRecovery.capture(pid: 200, in: proc.table) == nil)
        let group = ProcessGroupFact(pgid: try #require(ValidatedPGID(200)), startSeconds: 10, startMicroseconds: 0)
        #expect(proc.verdict(group) == .unverifiable)
        #expect(GatewayPeerScan.holders(proc.peer, group: group, in: proc.table) == nil)
    }

    @Test(arguments: ["rw,hidepid=2", "rw,hidepid=invisible", "rw,hidepid=1"])
    func aProcThatHidesProcessesCannotTell(options: String) throws {
        let proc = try ProcFixture(mountOptions: options)
        try proc.process(200, parent: 1, group: 200, sockets: [ProcFixture.clientInode])
        #expect(proc.verdict(try proc.group(200)) == .unverifiable)
    }

    @Test(arguments: [0, 1, 2, 3])
    func aSocketTableThatDoesNotNameOneHeldClientEndCannotTell(variant: Int) throws {
        let loopback = ProcFSParse.hostIsLittleEndian ? "0100007F" : "7F000001"
        let gateway = ProcFSParseTests.row(1, "\(loopback):1F90", "\(loopback):C350", inode: 1111)
        let tables: [String?] = [
            nil,  // missing
            ProcFixture.tcpHeader + gateway + ProcFSParseTests.row(2, "\(loopback):C350", "\(loopback):1F90", inode: 0),
            String(ProcFixture.connection.dropLast()),  // truncated
            ProcFixture.connection + ProcFSParseTests.row(3, "\(loopback):C350", "\(loopback):1F90", inode: 3333),
        ]
        let proc = try ProcFixture(tcp: tables[variant])
        try proc.process(200, parent: 1, group: 200, sockets: [ProcFixture.clientInode])
        #expect(proc.verdict(try proc.group(200)) == .unverifiable)
    }

    @Test func noTCP6TableIsIPv6DisabledButAnUnreadableOneCannotTell() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, sockets: [ProcFixture.clientInode])
        try proc.remove("\(proc.selfPID)/net/tcp6")
        #expect(proc.verdict(try proc.group(200)) == .member)
        if unprivileged == false { try Test.cancel("the unreadable half: root reads through chmod 0") }
        try proc.write("\(proc.selfPID)/net/tcp6", ProcFixture.tcpHeader)
        proc.lock("\(proc.selfPID)/net/tcp6")
        #expect(proc.verdict(try proc.group(200)) == .unverifiable)
    }

    /// The client end may be a dual-stack socket, listed in `tcp6`.
    @Test func aV4MappedClientEndInTCP6IsFound() throws {
        let mapped = ProcFSParse.hostIsLittleEndian
            ? "0000000000000000FFFF00000100007F" : "00000000000000000000FFFF7F000001"
        let loopback = ProcFSParse.hostIsLittleEndian ? "0100007F" : "7F000001"
        let proc = try ProcFixture(
            tcp: ProcFixture.tcpHeader + ProcFSParseTests.row(0, "\(loopback):1F90", "\(loopback):C350", inode: 1111))
        try proc.write("\(proc.selfPID)/net/tcp6",
            ProcFixture.tcpHeader + ProcFSParseTests.row(0, "\(mapped):C350", "\(mapped):1F90", inode: ProcFixture.clientInode))
        try proc.process(200, parent: 1, group: 200, sockets: [ProcFixture.clientInode])
        #expect(proc.verdict(try proc.group(200)) == .member)
    }

    /// Listed, then gone before its descriptors were read: it may have been
    /// the holder, so the scan cannot call the peer an outsider. Gone before
    /// the listing, it is simply not part of the runtime.
    @Test func aDescendantThatExitsMidScanIsUnverifiableNotOutsider() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.process(201, parent: 200, group: 200)
        let group = try proc.group(200)
        let table = proc.table
        #expect(table.children(of: 200) == [201])
        try proc.remove("201")
        #expect(GatewayPeerScan.verdict(proc.peer, group: group, in: table) == .unverifiable)
        #expect(proc.verdict(group) == .outsider)
    }

    /// The child exited and its pid went to an unrelated process: the
    /// re-check after the match sees a different parent.
    @Test func aPidReusedAfterTheListingIsNotTakenForTheChild() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.process(201, parent: 200, group: 200)
        let group = try proc.group(200)
        let table = proc.table
        #expect(table.children(of: 200) == [201])
        try proc.remove("201")
        try proc.process(201, parent: 1, group: 201, start: 5_000, sockets: [ProcFixture.clientInode])
        #expect(GatewayPeerScan.verdict(proc.peer, group: group, in: table) == .outsider)
    }

    /// Two generations exited after the listing and both pids went to
    /// unrelated processes, the lower one holding the socket and naming the
    /// upper one as its parent. Its parent's pid is the one the listing
    /// recorded, but its chain of parents no longer reaches the leader.
    @Test func aHolderWhoseParentsNoLongerReachTheLeaderIsNotAMember() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.process(201, parent: 200, group: 200)
        try proc.process(202, parent: 201, group: 200)
        let group = try proc.group(200)
        let table = proc.table
        #expect(table.children(of: 201) == [202])
        try proc.remove("201")
        try proc.remove("202")
        try proc.process(201, parent: 1, group: 201, start: 5_000)
        try proc.process(202, parent: 201, group: 201, start: 5_001, sockets: [ProcFixture.clientInode])
        #expect(GatewayPeerScan.verdict(proc.peer, group: group, in: table) == .outsider)
        #expect(GatewayPeerScan.holders(proc.peer, group: group, in: table) == nil)
    }

    /// A parent cannot have started after its child, nor a leader after its
    /// descendant: one that did took the pid of the real parent, which exited.
    @Test(arguments: [201, 200] as [pid_t])
    func aParentThatStartedAfterItsChildIsAReusedPid(late: pid_t) throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, start: late == 200 ? 9_000 : 1_000)
        try proc.process(201, parent: 200, group: 200, start: late == 201 ? 9_000 : 1_000)
        try proc.process(202, parent: 201, group: 200, start: 2_000, sockets: [ProcFixture.clientInode])
        let group = try proc.group(200)
        #expect(proc.verdict(group) == .outsider)
        #expect(GatewayPeerScan.holders(proc.peer, group: group, in: proc.table) == nil)
    }

    /// A process may move itself to another group; that is not a different
    /// process, and the group is not membership.
    @Test func aDescendantInAnotherGroupIsStillAMember() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.process(201, parent: 200, group: 201, session: 201, sockets: [ProcFixture.clientInode])
        #expect(proc.verdict(try proc.group(200)) == .member)
    }

    /// With one tick a second a start time can exceed what a recorded
    /// group holds. That is a process nothing was recorded for, not a trap.
    @Test func aStartTimeTooLargeToRecordIsNotALeader() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, start: UInt64.max, sockets: [ProcFixture.clientInode])
        try proc.process(201, parent: 200, group: 200, start: UInt64.max)
        let table = ProcFSProcessTable(root: proc.root, uid: proc.uid, selfPID: proc.selfPID, hz: 1)
        guard case .found(let leader) = table.lookup(200) else {
            Issue.record("the process is not found")
            return
        }
        #expect(leader.startSeconds == UInt64.max)
        #expect(ProcessGroupRecovery.capture(pid: 200, in: table) == nil)
        let group = ProcessGroupFact(
            pgid: try #require(ValidatedPGID(200)), startSeconds: Int64.max, startMicroseconds: 0)
        #expect(GatewayPeerScan.verdict(proc.peer, group: group, in: table) == .unverifiable)
        #expect(GatewayPeerScan.holders(proc.peer, group: group, in: table) == nil)
        let pin = GatewayBinaryPin(path: "/bin/sh", device: 1, inode: 2, size: 3, changedSeconds: 4, changedNanoseconds: 5)
        #expect(GatewayBinaryScan.verdict(
            holder: GatewayHolder(pid: 201, startSeconds: UInt64.max, startMicroseconds: 0), leader: 200, pins: [pin],
            in: table) == .unverifiable)
    }

    /// A parent pid past what a pid can be is no process: the walk up from
    /// a holder that names one ends undecided, without narrowing it.
    @Test func aParentPidThatIsNotAPidEndsTheBinaryWalkUndecided() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, exe: "/bin/sh")
        try proc.process(201, parent: 200, group: 200, exe: "/bin/sh")
        try proc.write(
            "201/stat",
            "201 (x) S 4294967295 200 50 0 -1 4194304 0 0 0 0 0 0 0 0 20 0 1 0 1000 0 0"
                + String(repeating: " 0", count: 28) + "\n")
        guard case .found(let holder) = proc.table.lookup(201) else {
            Issue.record("the process is not found")
            return
        }
        #expect(holder.parent == UInt32.max)
        #expect(proc.table.executable(201) != nil)
        let pin = GatewayBinaryPin(path: "/nowhere", device: 1, inode: 2, size: 3, changedSeconds: 4, changedNanoseconds: 5)
        #expect(GatewayBinaryScan.verdict(
            holder: GatewayHolder(pid: 201, startSeconds: 10, startMicroseconds: 0), leader: 200, pins: [pin],
            in: proc.table) == .unverifiable)
    }

    /// A process that moved to another group is the same process; one with
    /// another start time, parent or pid is not.
    @Test func theSameProcessIsItsPidStartAndParentNotItsGroup() {
        let process = ProcessIdentity(pid: 7, parent: 3, group: 7, startSeconds: 10, startMicroseconds: 5)
        var moved = process
        moved.group = 9
        #expect(process.isSameProcess(as: moved))
        for change in [\ProcessIdentity.pid, \.parent] as [WritableKeyPath<ProcessIdentity, UInt32>] {
            var other = process
            other[keyPath: change] += 1
            #expect(process.isSameProcess(as: other) == false)
        }
        for change in [\ProcessIdentity.startSeconds, \.startMicroseconds] as [WritableKeyPath<ProcessIdentity, UInt64>] {
            var other = process
            other[keyPath: change] += 1
            #expect(process.isSameProcess(as: other) == false)
        }
    }

    // MARK: bounded work

    /// One decision reads a bounded amount of `/proc`. Past it every read
    /// fails, so the answer is the one an unbounded scan gives or "cannot
    /// tell", never a different one.
    @Test func aScanThatRunsOutOfReadsCannotTell() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.process(201, parent: 200, group: 200, sockets: Array(5_000..<5_040))
        try proc.process(202, parent: 201, group: 200, sockets: [ProcFixture.clientInode])
        try proc.process(300, parent: 1, group: 300, sockets: [ProcFixture.clientInode])
        let group = try proc.group(200)
        let outside = try proc.group(300)
        try proc.remove("300/fd/3")
        #expect(proc.verdict(group) == .member)
        #expect(proc.verdict(outside) == .outsider)
        var undecided = 0
        for allowance in 0..<400 {
            let member = GatewayPeerScan.verdict(proc.peer, group: group, in: proc.table(maximumReads: allowance))
            let outsider = GatewayPeerScan.verdict(proc.peer, group: outside, in: proc.table(maximumReads: allowance))
            #expect(member == .member || member == .unverifiable, "allowance \(allowance)")
            #expect(outsider == .outsider || outsider == .unverifiable, "allowance \(allowance)")
            #expect(GatewayPeerBinding.probe(pid: proc.selfPID, in: proc.table(maximumReads: allowance)) == false)
            if member == .unverifiable { undecided += 1 }
        }
        #expect(undecided > 0)
        #expect(GatewayPeerScan.verdict(proc.peer, group: group, in: proc.table(maximumReads: 400)) == .member)
    }

    /// A descriptor table larger than what is left of the allowance is not
    /// read at all.
    @Test func aDescriptorTableLargerThanTheAllowanceCannotTell() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, sockets: Array(5_000..<5_600))
        let group = try proc.group(200)
        #expect(proc.verdict(group) == .outsider)
        #expect(GatewayPeerScan.verdict(proc.peer, group: group, in: proc.table(maximumReads: 500)) == .unverifiable)
        #expect(ProcFSReader.directory(proc.root + "/200/fd", limit: 100).isUnavailable)
    }

    // MARK: io_uring

    /// A socket registered with an io_uring instance, its descriptor closed:
    /// no `fd` link names it, the ring holds it, and whoever holds the ring
    /// holds the socket.
    @Test func aSocketHeldOnlyByARingIsHeldByTheRingsHolder() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.process(201, parent: 200, group: 200)
        try proc.ring(201, fdinfo: ProcFixture.ringInfo(files: ["socket:[5]", "socket:[\(ProcFixture.clientInode)]"]))
        let group = try proc.group(200)
        #expect(proc.verdict(group) == .member)
        #expect(GatewayPeerScan.holders(proc.peer, group: group, in: proc.table)?.map(\.pid) == [201])
    }

    @Test func aRingInAThreadsOwnTableCounts() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.thread(200, 250, sockets: [])
        try proc.ring(200, thread: 250, fdinfo: ProcFixture.ringInfo(files: ["socket:[\(ProcFixture.clientInode)]"]))
        #expect(proc.verdict(try proc.group(200)) == .member)
    }

    @Test func aRingWithoutTheSocketHoldsNothing() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.ring(200, fdinfo: ProcFixture.ringInfo(files: ["socket:[5]", "/tmp/socket:[\(ProcFixture.clientInode)]"]))
        #expect(proc.verdict(try proc.group(200)) == .outsider)
    }

    /// The kernel leaves `UserFiles` out while the ring is busy; a ring can
    /// hold another ring, whose files are not followed. Either way the ring
    /// might hold the socket.
    @Test(arguments: [
        "pos:\t0\nflags:\t02000002\nmnt_id:\t17\nino:\t1597616\n",
        "UserFiles:\tmany\n",
        ProcFixture.ringInfo(files: ["socket:[5]", ProcFSParse.ringLink]),
        "locked",
    ])
    func aRingWhoseFilesCannotBeReadLeavesTheScanUndecided(fdinfo: String) throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.ring(200, fdinfo: fdinfo)
        if fdinfo == "locked" { proc.lock("200/fdinfo/9") }
        let group = try proc.group(200)
        #expect(proc.verdict(group) == .unverifiable)
        // A holder elsewhere in the runtime still makes a member.
        try proc.process(201, parent: 200, group: 200, sockets: [ProcFixture.clientInode])
        #expect(proc.verdict(group) == .member)
    }

    /// The ring's descriptor closed between the listing and the read.
    @Test func aRingClosedSinceTheListingHoldsNothing() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.ring(200, fdinfo: nil)
        #expect(proc.verdict(try proc.group(200)) == .outsider)
    }

    /// The tree was read; then a user process's session could not be: it
    /// could be in the leader's session, and the holder.
    @Test(arguments: [true, false])
    func aUserProcessWhoseSessionCannotBeReadLeavesTheSessionUndecided(leaderHolds: Bool) throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, session: 200, sockets: leaderHolds ? [ProcFixture.clientInode] : [])
        try proc.process(400, parent: 1, group: 400, session: 200)
        let group = try proc.group(200)
        let table = proc.table
        #expect(table.children(of: 200) == [])  // the tree is read with 400's stat
        try proc.write("400/stat", "400 (x\n")
        if leaderHolds {
            #expect(GatewayPeerScan.holders(proc.peer, group: group, in: table) == nil)
        } else {
            #expect(GatewayPeerScan.verdict(proc.peer, group: group, in: table) == .unverifiable)
        }
    }

    /// An unreaped child in the session has exited: skipped, as on macOS.
    @Test func aZombieInTheSessionIsSkipped() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, session: 200)
        try proc.process(400, parent: 1, group: 400, session: 200, state: "Z")
        #expect(proc.verdict(try proc.group(200)) == .outsider)
    }

    /// A thread that unshared its descriptor table holds what is in it.
    @Test func aThreadWithItsOwnDescriptorTableHoldingTheSocketIsAHolder() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.process(201, parent: 200, group: 200)
        try proc.thread(201, 205, sockets: [ProcFixture.clientInode])
        let group = try proc.group(200)
        #expect(proc.verdict(group) == .member)
        #expect(GatewayPeerScan.holders(proc.peer, group: group, in: proc.table)
            == [GatewayHolder(pid: 201, startSeconds: 10, startMicroseconds: 0)])
    }

    @Test(.enabled(if: getuid() != 0, "root reads through chmod 0"))
    func aThreadWhoseDescriptorsCannotBeReadIsUnverifiable() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.thread(200, 205, sockets: [])
        proc.lock("200/task/205/fd")
        #expect(proc.verdict(try proc.group(200)) == .unverifiable)
    }

    /// Linux shows a process whose main thread exited as a zombie while its
    /// other threads run, and its descriptors are theirs. It is alive: its
    /// group is not taken for stopped, its children are still its own, and
    /// it holds what they hold. A zombie with no other thread has exited.
    @Test func aProcessWhoseMainThreadExitedIsAlive() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, state: "Z")
        try proc.thread(200, 205, sockets: [])
        try proc.process(201, parent: 200, group: 200, state: "Z")
        try proc.thread(201, 206, sockets: [ProcFixture.clientInode])
        try proc.process(202, parent: 200, group: 200, state: "Z")
        let table = proc.table
        guard case .found = table.lookup(200) else {
            Issue.record("a running process was read as exited")
            return
        }
        #expect(table.lookup(202) == .absent)
        #expect(table.children(of: 200) == [201])
        #expect(proc.verdict(try proc.group(200)) == .member)
    }

    /// The kernel gives an exited main thread's `fd` directory to root, so a
    /// gateway running as the user cannot open it. That thread has no
    /// descriptors any more: the ones that run are read instead.
    @Test func anExitedMainThreadsUnreadableTableIsNotRead() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.process(201, parent: 200, group: 200, state: "Z")
        try proc.thread(201, 206, sockets: [ProcFixture.clientInode])
        proc.lock("201/fd")
        #expect(proc.verdict(try proc.group(200)) == .member)
        // A running main thread's unreadable table is still "cannot tell".
        let running = try ProcFixture()
        try running.process(200, parent: 1, group: 200)
        try running.process(201, parent: 200, group: 200)
        try running.thread(201, 206, sockets: [])
        running.lock("201/fd")
        #expect(running.verdict(try running.group(200)) == (unprivileged ? .unverifiable : .outsider))
    }

    // MARK: holders and binaries

    @Test func everyRuntimeHolderOfASharedSocketIsListed() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, start: 1_000, sockets: [ProcFixture.clientInode])
        try proc.process(201, parent: 200, group: 200, start: 1_234, sockets: [ProcFixture.clientInode])
        try proc.process(300, parent: 1, group: 300, sockets: [ProcFixture.clientInode])
        let holders = try #require(GatewayPeerScan.holders(proc.peer, group: try proc.group(200), in: proc.table))
        #expect(holders == [
            GatewayHolder(pid: 200, startSeconds: 10, startMicroseconds: 0),
            GatewayHolder(pid: 201, startSeconds: 12, startMicroseconds: 340_000),
        ])
    }

    @Test func binaryBindingWalksTheFixtureTree() throws {
        // Links name the resolved paths, as the kernel reports them.
        let sh = try GatewayBinaryPin.pin("/bin/sh").get()
        let ls = try GatewayBinaryPin.pin("/bin/ls").get()
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, exe: ls.path)
        try proc.process(201, parent: 200, group: 200, sockets: [ProcFixture.clientInode], exe: sh.path)
        #expect(GatewayPeerScan.binaries(proc.peer, group: try proc.group(200), pins: [sh], in: proc.table) == .allowed)
    }

    @Test func everyHolderMustRunOrDescendFromAPinnedBinary() throws {
        let sh = try GatewayBinaryPin.pin("/bin/sh").get()
        let ls = try GatewayBinaryPin.pin("/bin/ls").get()
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, sockets: [ProcFixture.clientInode], exe: ls.path)
        try proc.process(201, parent: 200, group: 200, sockets: [ProcFixture.clientInode], exe: sh.path)
        let group = try proc.group(200)
        #expect(GatewayPeerScan.binaries(proc.peer, group: group, pins: [sh], in: proc.table) == .mismatch)
        // The leader passes as ls; the child as sh or as ls's descendant.
        #expect(GatewayPeerScan.binaries(proc.peer, group: group, pins: [ls], in: proc.table) == .allowed)
    }

    /// The kernel marks a replaced or removed binary ` (deleted)`. Even a
    /// pinned file whose name really ends that way does not match it.
    @Test func aDeletedExecutableNeverMatches() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv-deleted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tool = directory.appendingPathComponent("tool (deleted)")
        try Data([0x7F, 0x45, 0x4C, 0x46]).write(to: tool)
        let pin = try GatewayBinaryPin.pin(tool.path).get()
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, exe: "/bin/ls")
        try proc.process(201, parent: 200, group: 200, sockets: [ProcFixture.clientInode], exe: pin.path)
        #expect(GatewayPeerScan.binaries(proc.peer, group: try proc.group(200), pins: [pin], in: proc.table) == .mismatch)
    }

    @Test func anExecutableThatCannotBeReadIsUnverifiable() throws {
        let sh = try GatewayBinaryPin.pin("/bin/sh").get()
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, exe: sh.path)
        try proc.process(201, parent: 200, group: 200, sockets: [ProcFixture.clientInode], exe: "/nonexistent/tool")
        #expect(GatewayPeerScan.binaries(proc.peer, group: try proc.group(200), pins: [sh], in: proc.table)
            == .unverifiable)
    }

    // MARK: group capture

    @Test func captureRecordsALeadersStartAsSecondsAndMicroseconds() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, start: 123_456)
        try proc.process(201, parent: 200, group: 200)
        try proc.process(202, parent: 1, group: 202, state: "Z")
        let table = proc.table
        #expect(ProcessGroupRecovery.capture(pid: 200, in: table)
            == ProcessGroupFact(pgid: try #require(ValidatedPGID(200)), startSeconds: 1_234, startMicroseconds: 560_000))
        #expect(ProcessGroupRecovery.capture(pid: 201, in: table) == nil)
        #expect(ProcessGroupRecovery.capture(pid: 202, in: table) == nil)
        #expect(ProcessGroupRecovery.capture(pid: 203, in: table) == nil)
        #expect(ProcessGroupRecovery.capture(pid: 1, in: table) == nil)
        let noClock = ProcFSProcessTable(root: proc.root, uid: proc.uid, selfPID: proc.selfPID, hz: nil)
        #expect(noClock.lookup(200) == .unavailable)
    }

    @Test func userProcessesAreThoseWhoseRealEffectiveOrSavedUidIsOurs() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200)
        try proc.process(201, parent: 1, group: 201, uids: [0, 1000, 0, 0])
        try proc.process(202, parent: 1, group: 202, uids: [0, 0, 1000, 0])
        try proc.process(203, parent: 1, group: 203, uids: [0, 0, 0, 1000])
        try proc.process(204, parent: 1, group: 204, uids: [0, 0, 0, 0])
        #expect(proc.table.userProcesses().map(Set.init) == [100, 200, 201, 202])
        try proc.write("204/status", "Name:\tx\n")
        #expect(proc.table.userProcesses() == nil)
    }

    // MARK: reader

    @Test func readerSeparatesGoneFromUnreadable() throws {
        let proc = try ProcFixture()
        try proc.process(200, parent: 1, group: 200, exe: "/bin/sh")
        guard case .absent = ProcFSReader.file(proc.root + "/999/stat") else { Issue.record("missing file"); return }
        guard case .absent = ProcFSReader.directory(proc.root + "/999/fd") else { Issue.record("missing dir"); return }
        guard case .absent = ProcFSReader.link(proc.root + "/999/exe") else { Issue.record("missing link"); return }
        guard case .value(let target) = ProcFSReader.link(proc.root + "/200/exe"), target == "/bin/sh" else {
            Issue.record("link")
            return
        }
        guard case .unavailable = ProcFSReader.link(proc.root + "/200/stat") else { Issue.record("not a link"); return }
        guard case .value(let names) = ProcFSReader.directory(proc.root + "/200/fd"), Set(names) == ["0", "1"] else {
            Issue.record("listing")
            return
        }
        if unprivileged == false { try Test.cancel("the unreadable half: root reads through chmod 0") }
        proc.lock("200/stat")
        guard case .unavailable = ProcFSReader.file(proc.root + "/200/stat") else { Issue.record("locked"); return }
        proc.lock("200/fd")
        guard case .unavailable = ProcFSReader.directory(proc.root + "/200/fd") else { Issue.record("locked dir"); return }
    }

    #if os(macOS)
    @Test func pidfdsAreUnsupportedOffLinux() {
        #expect(PidFD.open(getpid()) == .unsupported)
        #expect(PidFD.signal(0, 0) == false)
    }
    #endif
}

extension ProcFSRead {
    var isUnavailable: Bool {
        if case .unavailable = self { true } else { false }
    }
}
