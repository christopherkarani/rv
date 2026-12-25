#if os(Linux)
import Foundation
import Glibc
import RVDomain
import Testing
@testable import RVIsolation

/// Against the kernel this runs on, with a real program at the other end of
/// a real socket. The program is a copy of perl, which every Ubuntu has, put
/// where one of rv's own would be.
@Suite("Which rv program is calling, on Linux", .timeLimit(.minutes(1)))
struct LinuxPeerIdentityTests {
    /// The programs' folder, a folder that is not theirs, and a socket.
    private struct Place: ~Copyable {
        let root: String
        var programs: String { root + "/bin" }
        var elsewhere: String { root + "/other" }
        var socket: String { root + "/s" }
        var identity: LinuxPeerIdentity { LinuxPeerIdentity(folder: programs) }

        init() throws {
            // Short: a socket's path has little room.
            var template = Array("/tmp/rvp.XXXXXX".utf8CString)
            let made = try String(cString: #require(mkdtemp(&template)))
            for folder in ["/bin", "/other"] {
                try FileManager.default.createDirectory(atPath: made + folder, withIntermediateDirectories: false)
            }
            root = made
        }

        deinit { try? FileManager.default.removeItem(atPath: root) }

        /// Copied by another program: a file this process has open to write
        /// can't be run while any child it starts meanwhile still has it.
        func install(_ path: String) throws {
            let copy = Process()
            copy.executableURL = URL(fileURLWithPath: "/usr/bin/cp")
            copy.arguments = ["/usr/bin/perl", path]
            try copy.run()
            copy.waitUntilExit()
            try #require(copy.terminationStatus == 0)
        }
    }

    /// Connects, says so with a byte, and stays until its input closes.
    private static let connects = """
        use Socket; $| = 1;
        socket(my $s, AF_UNIX, SOCK_STREAM, 0) or die; connect($s, sockaddr_un($ARGV[0])) or die;
        syswrite($s, "x"); sysread(STDIN, my $end, 1);
        """

    /// The same, but the process that connected ends at once and leaves the
    /// connection to its child.
    private static let handsOver = """
        use Socket; $| = 1;
        socket(my $s, AF_UNIX, SOCK_STREAM, 0) or die; connect($s, sockaddr_un($ARGV[0])) or die;
        exit 0 if fork; while (getppid() == $ARGV[1]) { select(undef, undef, undef, 0.01) }
        syswrite($s, "x"); sysread(STDIN, my $end, 1);
        """

    /// Listens and stays until its input closes.
    private static let listens = """
        use Socket; $| = 1;
        socket(my $s, AF_UNIX, SOCK_STREAM, 0) or die; bind($s, sockaddr_un($ARGV[0])) or die; listen($s, 1) or die;
        syswrite(STDOUT, "x"); sysread(STDIN, my $end, 1);
        """

    private struct Running: ~Copyable {
        let process: Process
        let input = Pipe()
        let output = Pipe()

        init(_ program: String, _ script: String, _ arguments: [String]) throws {
            process = Process()
            process.executableURL = URL(fileURLWithPath: program)
            process.arguments = ["-e", script] + arguments
            process.standardInput = input
            process.standardOutput = output
            try process.run()
        }

        deinit {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }
    }

    /// What the check says of `program` once it has connected. `meanwhile`
    /// runs between the two.
    private static func calling(
        _ program: String, in place: borrowing Place, script: String = connects,
        by identity: LinuxPeerIdentity? = nil, meanwhile: () throws -> Void = {}
    ) throws -> PlatformPeerEvidence? {
        let identity = identity ?? place.identity
        return try connected(program, in: place, script: script, meanwhile: meanwhile) { identity.evidence($0) }
    }

    /// What `ask` says of the socket that `program` connected.
    private static func connected<Answer>(
        _ program: String, in place: borrowing Place, script: String = connects, meanwhile: () throws -> Void = {},
        ask: (Int32) -> Answer
    ) throws -> Answer {
        let (listener, _) = try WorkspaceControlSocket.openListener(path: place.socket).get()
        defer { close(listener) }
        let running = try Running(program, script, [place.socket, "\(getpid())"])
        let connection = accept(listener, nil, nil)
        try #require(connection >= 0)
        defer { close(connection) }
        var byte: UInt8 = 0
        try #require(read(connection, &byte, 1) == 1)
        try meanwhile()
        let answer = ask(connection)
        _ = running.process.processIdentifier
        return answer
    }

    @Test(arguments: LinuxPeerIdentity.programs.map { ($0.key, $0.value) })
    func rvsOwnProgramHasItsRole(_ name: String, _ role: TrustedRVComponentRole) throws {
        let place = try Place()
        try place.install(place.programs + "/" + name)
        let peer = try #require(try Self.calling(place.programs + "/" + name, in: place))
        #expect(peer.componentRole == role)
        #expect(peer.codeIdentity.identifier == name)
        #expect(peer.effectiveUserID == getuid())
        #expect(peer.processID != getpid())
    }

    /// A client learns who listens the same way.
    @Test func theProgramThatListensHasItsRole() throws {
        let place = try Place()
        let host = place.programs + "/rv-workspace-host"
        try place.install(host)
        let running = try Running(host, Self.listens, [place.socket])
        _ = running.output.fileHandleForReading.readData(ofLength: 1)
        let connection = try WorkspaceControlSocket.connect(path: place.socket, timeout: 5).get()
        defer { close(connection) }
        let peer = try #require(place.identity.evidence(connection))
        #expect(peer.componentRole == .workspaceHost)
        #expect(peer.processID == running.process.processIdentifier)
    }

    /// The same bytes under the same name, but not the installed file; one
    /// of rv's programs that has no business with a host; and any other.
    @Test func anyOtherProgramHasNoRole() throws {
        let place = try Place()
        try place.install(place.programs + "/rv-cli")
        try place.install(place.elsewhere + "/rv-cli")
        try place.install(place.programs + "/rv-microvm")
        for program in [place.elsewhere + "/rv-cli", place.programs + "/rv-microvm", "/usr/bin/perl"] {
            let peer = try #require(try Self.calling(program, in: place), "\(program)")
            #expect(peer.componentRole == nil, "\(program)")
            unlink(place.socket)
        }
    }

    @Test func aProgramThatWasReplacedOrRemovedHasNoRole() throws {
        let place = try Place()
        let program = place.programs + "/rv-cli"
        try place.install(program)
        let new = place.programs + "/.new"
        try place.install(new)
        let replaced = try Self.calling(program, in: place) { try #require(rename(new, program) == 0) }
        #expect(try #require(replaced).componentRole == nil)
        unlink(place.socket)
        let removed = try Self.calling(program, in: place) { try #require(unlink(program) == 0) }
        #expect(try #require(removed).componentRole == nil)
    }

    /// Its pid could be another program's by now.
    @Test func aProcessThatHasEndedIsRefused() throws {
        let place = try Place()
        let program = place.programs + "/rv-cli"
        try place.install(program)
        // The one that connected is a child of this shell and not of the
        // test, so that it is gone for good when it ends.
        let script = "my $p = fork; if ($p) { waitpid($p, 0); sysread(STDIN, my $e, 1); exit 0 } $ARGV[1] = $$;" + Self.handsOver
        #expect(try Self.calling(program, in: place, script: script) == nil)
    }

    @Test func anotherUsersProgramIsRefused() throws {
        let place = try Place()
        let program = place.programs + "/rv-cli"
        try place.install(program)
        let other = LinuxPeerIdentity(folder: place.programs, user: getuid() + 1)
        #expect(try Self.calling(program, in: place, by: other) == nil)
    }

    /// What rv's commands ask before anything goes to rvd, on kernels that
    /// can't hold the peer too: is this the rvd installed beside me?
    @Test func rvdIsTheInstalledFileAndNoOther() throws {
        let place = try Place()
        let rvd = place.programs + "/rvd"
        for path in [rvd, place.programs + "/rv-cli", place.elsewhere + "/rvd"] { try place.install(path) }
        func isRVD(_ program: String, as user: uid_t = getuid(), meanwhile: () throws -> Void = {}) throws -> Bool {
            defer { unlink(place.socket) }
            let identity = LinuxPeerIdentity(folder: place.programs, user: user)
            return try Self.connected(program, in: place, meanwhile: meanwhile) { identity.runs("rvd", $0) }
        }
        #expect(try isRVD(rvd))
        #expect(try isRVD(place.programs + "/rv-cli") == false)
        #expect(try isRVD(place.elsewhere + "/rvd") == false)
        #expect(try isRVD(rvd, as: getuid() + 1) == false)
        // An update put another file there while the old one still runs.
        let new = place.programs + "/.new"
        try place.install(new)
        #expect(try isRVD(rvd) { try #require(rename(new, rvd) == 0) } == false)
        #expect(place.identity.runs("rvd", -1) == false)
    }

    /// In its own view of the disk a process can mount any file over an rv
    /// program. The kernel then shows the program's path for it.
    @Test(.enabled(if: canMountForItself, "no user namespaces for this user here"))
    func aProgramMountedOverRvsPathHasNoRole() throws {
        let place = try Place()
        let program = place.programs + "/rv-cli"
        try place.install(program)
        try place.install(place.elsewhere + "/evil")
        let script = """
            system("/usr/bin/mount", "--bind", $ARGV[2], $ARGV[3]) == 0 or die; exec($ARGV[3], "-e", $ARGV[4], $ARGV[0]);
            """
        let (listener, _) = try WorkspaceControlSocket.openListener(path: place.socket).get()
        defer { close(listener) }
        let running = try Running(
            "/usr/bin/perl",
            "exec('/usr/bin/unshare', '-r', '-m', '/usr/bin/perl', '-e', $ARGV[0], @ARGV[1..5])",
            [script, place.socket, "0", place.elsewhere + "/evil", program, Self.connects])
        let connection = accept(listener, nil, nil)
        try #require(connection >= 0)
        defer { close(connection) }
        var byte: UInt8 = 0
        try #require(read(connection, &byte, 1) == 1)
        let peer = try #require(place.identity.evidence(connection))
        #expect(peer.codeIdentity.executablePath == program)
        #expect(peer.componentRole == nil)
        #expect(place.identity.runs("rv-cli", connection) == false)
        _ = running.process.processIdentifier
    }

    private static let canMountForItself: Bool = {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/unshare")
        probe.arguments = ["-r", "-m", "/usr/bin/mount", "-t", "tmpfs", "rv", "/tmp"]
        probe.standardError = FileHandle.nullDevice
        guard (try? probe.run()) != nil else { return false }
        probe.waitUntilExit()
        return probe.terminationStatus == 0
    }()

    @Test func whatIsNoConnectionIsRefused() throws {
        let place = try Place()
        #expect(place.identity.evidence(-1) == nil)
        let (listener, _) = try WorkspaceControlSocket.openListener(path: place.socket).get()
        defer { close(listener) }
        let file = open("/dev/null", O_RDONLY)
        defer { close(file) }
        #expect(place.identity.evidence(file) == nil)
    }

    /// The host's own check looks beside the program it is part of, and this
    /// test runner is none of rv's programs.
    @Test func theHostRefusesThisTestRunner() throws {
        let place = try Place()
        let (listener, _) = try WorkspaceControlSocket.openListener(path: place.socket).get()
        defer { close(listener) }
        let client = try WorkspaceControlSocket.connect(path: place.socket, timeout: 5).get()
        defer { close(client) }
        let connection = accept(listener, nil, nil)
        try #require(connection >= 0)
        defer { close(connection) }
        let here = try #require(LinuxPeerIdentity.installed())
        #expect(here.folder == URL(fileURLWithPath: "/proc/self/exe").resolvingSymlinksInPath().deletingLastPathComponent().path)
        for end in [connection, client] {
            let peer = try #require(WorkspaceHostPeer.evidence(end))
            #expect(peer.processID == getpid())
            #expect(peer.componentRole == nil)
        }
    }

    /// A host that an update replaced is told apart from any other program,
    /// and close can still stop it.
    @Test func aReplacedHostIsKnownAsOne() throws {
        let place = try Place()
        let host = place.programs + "/rv-workspace-host"
        try place.install(host)
        try place.install(place.programs + "/other")
        func endpoint(_ pid: Int32?) -> WorkspaceEndpoint {
            WorkspaceEndpoint(
                host: WorkspaceHostID(rawValue: UUID()), workspace: UUID(), canonicalPath: "/p", socketPath: "/p.sock",
                socketDevice: 1, socketInode: 2, ownerToken: UUID(), uid: getuid(), hostPID: pid)
        }
        let running = try Running(host, Self.listens, [place.socket])
        _ = running.output.fileHandleForReading.readData(ofLength: 1)
        let other = try Running(place.programs + "/other", Self.listens, [place.socket + "2"])
        _ = other.output.fileHandleForReading.readData(ofLength: 1)
        let pid = running.process.processIdentifier
        #expect(WorkspaceHostStaleBuild.stalePID(of: endpoint(pid)) == nil)
        #expect(WorkspaceHostLaunchRecord.StopSeams().executable(pid) == host)
        try #require(unlink(host) == 0 && unlink(place.programs + "/other") == 0)
        try place.install(host)
        #expect(WorkspaceHostStaleBuild.stalePID(of: endpoint(pid)) == pid)
        #expect(WorkspaceHostLaunchRecord.StopSeams().executable(pid) == host)
        for none in [nil, 1, 0, Int32.max, getpid(), other.process.processIdentifier] {
            #expect(WorkspaceHostStaleBuild.stalePID(of: endpoint(none)) == nil)
        }
    }
}
#endif
