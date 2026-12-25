import Foundation
import Testing

@testable import RVIsolation
@testable import RVSecrets

@Suite("Linux agent cage plan")
struct LinuxAgentCageTests {
    private let cage = LinuxAgentCage(
        project: "/home/u/.local/share/rv/boxes/p1/project", agentHome: "/home/u/.local/share/rv/boxes/p1/home",
        extraReadable: ["/home/u/.local/share/rv/agents/claude"], proxyPort: 41_000)

    @Test("the helper's arguments: system reads, two write roots, devices, the proxy, loopback listening")
    func arguments() {
        let arguments = cage.arguments(executable: "/usr/bin/env", argv: ["/usr/bin/env", "claude", "--x"])
        #expect(Array(arguments.prefix(2)) == ["--confine", "4"])
        #expect(Array(arguments.suffix(5)) == ["--", "/usr/bin/env", "/usr/bin/env", "claude", "--x"])
        func values(_ flag: String) -> [String] {
            zip(arguments, arguments.dropFirst()).filter { $0.0 == flag }.map(\.1)
        }
        #expect(values("--write") == [cage.project, cage.agentHome] + LinuxAgentCage.plainDevices)
        #expect(values("--read") == LinuxAgentCage.systemReadRoots + cage.extraReadable)
        #expect(values("--temp").isEmpty)
        var shared = cage
        shared.sharedScratch = LinuxAgentCage.sharedScratchRoots
        let opted = shared.arguments(executable: "/bin/true", argv: ["true"])
        #expect(zip(opted, opted.dropFirst()).filter { $0.0 == "--temp" }.map(\.1) == ["/tmp", "/dev/shm"])
        #expect(values("--device") == ["/dev/ptmx", "/dev/pts/ptmx", "/dev/tty"])
        #expect(values("--terminal") == ["own"])
        #expect(values("--tcp") == ["41000"])
        #expect(values("--listen") == ["loopback"])
        // The user's home is never a read root.
        #expect(values("--read").contains { $0 == "/home" || $0 == "/home/u" || $0 == "/root" } == false)
    }

    @Test("without terminals or listening the cage is the MCP cage's shape")
    func narrow() {
        var plain = cage
        plain.terminals = false
        plain.loopbackListen = false
        let arguments = plain.arguments(executable: "/bin/true", argv: ["true"])
        #expect(arguments.contains("--device") == false)
        #expect(arguments.contains("--listen") == false)
        #expect(arguments.contains("--tcp"))
    }

    @Test("roots that would expose a protected path are refused")
    func validate() {
        let protected: Set<String> = ["/home/u/.ssh", "/home/u/.config/rv", "/home/u/src/project"]
        #expect(cage.validate(protecting: protected) == nil)
        var inside = cage
        inside.agentHome = "/home/u/.config/rv/workspaces/p1"
        #expect(inside.validate(protecting: protected) == .exposes(path: inside.agentHome, protected: "/home/u/.config/rv"))
        var holder = cage
        holder.extraReadable = ["/home/u"]
        #expect(holder.validate(protecting: protected) == .exposes(path: "/home/u", protected: "/home/u/.config/rv"))
        var original = cage
        original.project = "/home/u/src/project"
        #expect(original.validate(protecting: protected) == .exposes(path: "/home/u/src/project", protected: "/home/u/src/project"))
        var root = cage
        root.sharedScratch = ["/"]
        #expect(root.validate(protecting: []) == .exposes(path: "/", protected: "/"))
    }

    @Test("a folder of the box's own may be inside rv's, and nothing else there")
    func ownFolders() {
        let protected: Set<String> = ["/home/u/.config/rv", "/home/u/.ssh"]
        var box = cage
        box.project = "/home/u/.config/rv/boxes/p1/copy-a"
        box.agentHome = "/home/u/.config/rv/cage/p1-a"
        let own = [box.project, box.agentHome]
        #expect(box.validate(protecting: protected, home: "/home/u", ownFolders: own) == nil)
        #expect(box.validate(protecting: protected, home: "/home/u", ownFolders: [box.project])
            == .exposes(path: box.agentHome, protected: "/home/u/.config/rv"))
        // It holds what is protected, so no box owns it.
        box.extraWritable = ["/home/u/.config/rv"]
        #expect(box.validate(protecting: protected, home: "/home/u", ownFolders: own + box.extraWritable)
            == .exposes(path: "/home/u/.config/rv", protected: "/home/u/.config/rv"))
        // The box's own to write is not a reason to read more.
        box.extraWritable = []
        box.extraReadable = ["/home/u/.config/rv/boxes/p1/copy-a/tools"]
        #expect(box.validate(protecting: protected, home: "/home/u", ownFolders: own)
            == .exposes(path: box.extraReadable[0], protected: "/home/u/.config/rv"))
    }

    @Test("a person's home, or what holds it, is never a root; a tool inside it may be read", arguments: [
        ("/home/u", false), ("/home", false), ("/home/u/.cargo", true), ("/home/user2", true),
    ])
    func home(path: String, allowed: Bool) {
        var box = cage
        box.extraReadable = [path]
        #expect((box.validate(protecting: [], home: "/home/u") == nil) == allowed)
        box.extraReadable = []
        box.extraWritable = [path]
        #expect((box.validate(protecting: [], home: "/home/u") == nil) == allowed)
    }

    @Test("what a box of rv's adds: a folder to write, rv's second port, and the word it says at the end")
    func boxArguments() {
        var box = cage
        box.extraWritable = ["/home/u/.config/rv/microvm/claude-login"]
        box.relayPorts = [41_001, 41_000]
        box.box = "0123456789abcdef"
        let arguments = box.arguments(executable: "/bin/true", argv: ["true"])
        func values(_ flag: String) -> [String] {
            zip(arguments, arguments.dropFirst()).filter { $0.0 == flag }.map(\.1)
        }
        #expect(values("--write") == [box.project, box.agentHome] + box.extraWritable + LinuxAgentCage.plainDevices)
        // Each port once, the proxy's first.
        #expect(values("--tcp") == ["41000", "41001"])
        #expect(values("--box") == ["0123456789abcdef"])
        #expect(cage.arguments(executable: "/bin/true", argv: ["true"]).contains("--box") == false)
    }

    @Test("more of rv's ports than the connector takes are refused, not dropped")
    func ports() {
        var box = cage
        box.relayPorts = [1, 2, 3]
        #expect(box.validate(protecting: []) == nil)
        box.relayPorts.append(4)
        #expect(box.validate(protecting: []) == .tooManyPorts(5))
    }

    @Test("roots must be absolute and normalized", arguments: ["relative", "/a/../b", "/a/./b", "/a//b", "/a/"])
    func normalized(path: String) {
        var bad = cage
        bad.project = path
        #expect(bad.validate(protecting: []) == .notAbsolute(path))
    }

    @Test("the environment: the agent's home and scratch, the proxy, loopback direct")
    func environment() throws {
        let environment = try cage.environment(
            base: ["PATH": "/usr/bin", "HOME": "/home/u"], proxyURL: "http://127.0.0.1:41000").get()
        #expect(environment["HOME"] == cage.agentHome)
        #expect(environment["TMPDIR"] == cage.agentHome + "/tmp")
        #expect(environment["HTTPS_PROXY"] == "http://127.0.0.1:41000")
        #expect(environment["https_proxy"] == "http://127.0.0.1:41000")
        #expect(environment["NO_PROXY"] == "localhost,127.0.0.1,::1")
        #expect(environment["PATH"] == "/usr/bin")
    }

    @Test("a loader variable is refused before the helper runs")
    func loaderVariable() {
        let result = cage.environment(base: ["LD_PRELOAD": "/x.so"], proxyURL: "http://127.0.0.1:1")
        #expect(result == .failure(.loaderVariable("LD_PRELOAD")))
        #expect(cage.environment(base: ["GLIBC_TUNABLES": "x"], proxyURL: "") == .failure(.loaderVariable("GLIBC_TUNABLES")))
    }
}

#if os(Linux)
import Glibc

/// The agent cage on this machine's kernel, through the real helper and a
/// real /bin/sh. Needs Landlock ABI 4+ and a host that lets the connector
/// copy a caged process's sockets (not a container without
/// CAP_SYS_PTRACE); elsewhere these are disabled, and
/// Sources/rv-c/tests/agent_cage_test.sh covers the same ground natively.
enum AgentCageHost {
    static let helper = SecretRunLauncher.path()

    static let cageWorksHere: Bool = {
        guard let helper,
            let report = LinuxHostProbe.parseLandlockReport(
                BoundedProcess.run(helper, ["--landlock-abi"], environment: [:], timeout: 10, workingDirectory: "/")
                    .map { String(decoding: $0.stdout, as: UTF8.self) }),
            report.abi >= LinuxAgentCage.floorABI, report.socketFilter
        else { return false }
        // The connector's own check: a port, and /bin/true.
        let outcome = BoundedProcess.run(
            helper, ["--confine", "4", "--read", "/usr", "--read", "/bin", "--read", "/lib", "--read", "/lib64",
                     "--tcp", "9", "--", "/bin/true", "true"],
            environment: [:], timeout: 10, workingDirectory: "/")
        return outcome?.status == 0
    }()
}

@Suite("Linux agent cage launch", .serialized, .enabled(if: AgentCageHost.cageWorksHere))
struct LinuxAgentCageLaunchTests {

    private func withBox(_ body: (LinuxAgentCage, String) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-agent-cage-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root + "/project", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/outside", withIntermediateDirectories: true)
        try "secret".write(toFile: root + "/outside/secret", atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: root) }
        // The proxy stand-in: a loopback listener outside the cage.
        let proxy = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        defer { close(proxy) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(0x7f00_0001).bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(proxy, $0, size) }
        }
        listen(proxy, 8)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(proxy, $0, &size) }
        }
        let cage = LinuxAgentCage(
            project: root + "/project", agentHome: root + "/home", proxyPort: UInt16(bigEndian: address.sin_port))
        try body(cage, root)
    }

    private func sh(_ cage: LinuxAgentCage, _ script: String) throws -> Int32 {
        let helper = try #require(AgentCageHost.helper)
        let null = try FileHandle(forWritingTo: URL(fileURLWithPath: "/dev/null"))
        return try LinuxAgentCageLaunch.run(
            cage,
            command: .init(executable: "/bin/sh", arguments: ["-c", script], environment: ["PATH": "/usr/bin:/bin"],
                           workingDirectory: cage.project),
            helper: helper, protecting: [], proxyURL: "http://127.0.0.1:\(cage.proxyPort)",
            standardInput: FileHandle.nullDevice, standardOutput: null, standardError: null
        ).get()
    }

    @Test("writes land in the project and the agent home, and nowhere else")
    func files() throws {
        try withBox { cage, root throws in
            #expect(try sh(cage, "echo made > made && echo home > \"$HOME/made\" && test \"$TMPDIR\" = \"$HOME/tmp\"") == 0)
            #expect(FileManager.default.fileExists(atPath: cage.project + "/made"))
            #expect(FileManager.default.fileExists(atPath: cage.agentHome + "/made"))
            #expect(try sh(cage, "echo no > \(root)/outside/made") != 0)
            #expect(FileManager.default.fileExists(atPath: root + "/outside/made") == false)
            #expect(try sh(cage, "cat \(root)/outside/secret") != 0)
        }
    }

    @Test("the exit status passes through the connector")
    func exitStatus() throws {
        try withBox { cage, _ throws in
            #expect(try sh(cage, "exit 7") == 7)
        }
    }
}
#endif
