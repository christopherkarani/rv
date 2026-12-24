import Foundation
import Glibc
import RVBoxHost
import Testing
@testable import RVFirecracker

@Suite("Firecracker limits")
struct FirecrackerLimitsTests {
    private let machine = FirecrackerMachine(
        image: .init(kernel: "/i/vmlinux", initialRamdisk: "/i/init.cpio", rootFilesystem: "/i/agent.erofs"),
        disks: .init(
            project: "/b/project.ext4", home: "/b/home.ext4", build: "/b/build.ext4", scratch: "/b/scratch.ext4",
            signIn: "/b/login.ext4", addons: ["/i/swift.erofs"]),
        vsockPath: "/b/s/v.sock")
    private let limits = FirecrackerLimits(
        helper: "/x/rv-isolation-exec", binary: "/i/firecracker", configuration: "/b/firecracker.json")

    @Test("reads what is shared, writes its own disks, and gets one device and one socket")
    func arguments() throws {
        let arguments = limits.arguments(for: machine, id: "box-1", parent: 41)
        let split = try #require(arguments.firstIndex(of: "--"))
        let options = Array(arguments[..<split])
        #expect(options.prefix(2) == ["--confine", "4"])
        func values(_ flag: String) -> [String] {
            stride(from: 2, to: options.count, by: 2).filter { options[$0] == flag }.map { options[$0 + 1] }
        }
        #expect(values("--read") == [
            "/i/firecracker", "/b/firecracker.json", "/i/vmlinux", "/i/init.cpio", "/i/agent.erofs", "/i/swift.erofs",
        ])
        #expect(values("--write") == [
            "/b/project.ext4", "/b/home.ext4", "/b/build.ext4", "/b/scratch.ext4", "/b/login.ext4",
        ])
        #expect(values("--device") == ["/dev/kvm"])
        #expect(values("--vsock") == ["/b/s/v.sock"])
        #expect(values("--parent") == ["41"])
        // Nothing else: no port, no temporary folder, no folder at all.
        #expect(Set(stride(from: 2, to: options.count, by: 2).map { options[$0] })
            == ["--read", "--write", "--device", "--vsock", "--parent"])
        // No API socket: nothing on the host can change the VM after boot.
        #expect(Array(arguments[(split + 1)...]) == [
            "/i/firecracker", "firecracker", "--no-api", "--config-file", "/b/firecracker.json", "--id", "box-1",
        ])
    }

    /// `Scripts/firecracker-e2e.sh` runs Firecracker under this file's
    /// arguments, so what it proves holds for what this type writes.
    @Test("the boot proof uses the limits this type writes")
    func bootProofLimits() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let proof = try JSONDecoder().decode(
            [String].self,
            from: Data(contentsOf: repository.appendingPathComponent("Scripts/firecracker-e2e/limits.json")))
        let run = "/RUN"
        let booted = FirecrackerMachine(
            image: .init(
                kernel: run + "/vmlinux", initialRamdisk: run + "/init.cpio", rootFilesystem: run + "/rootfs.erofs"),
            disks: .init(
                project: run + "/project.ext4", home: run + "/home.ext4", build: run + "/build.ext4",
                scratch: run + "/scratch.ext4", signIn: run + "/signin.ext4", addons: [run + "/addon.erofs"]),
            vsockPath: run + "/v.sock")
        let written = FirecrackerLimits(
            helper: "", binary: run + "/firecracker", configuration: run + "/machine.json"
        ).arguments(for: booted, id: "rv-e2e", parent: 41)
        #expect(written.map { $0 == "41" ? "PARENT" : $0 } == proof)
    }

    @Test("a box without a sign-in disk writes one disk less")
    func withoutSignIn() {
        var plain = machine
        plain.disks.signIn = nil
        plain.disks.addons = []
        let arguments = limits.arguments(for: plain, id: "box-1", parent: 41)
        #expect(arguments.contains("/b/login.ext4") == false)
        #expect(arguments.filter { $0 == "--write" }.count == 4)
    }

    @Test("a machine that cannot be, or a folder that is gone, starts nothing")
    func refused() async {
        var relative = machine
        relative.image.kernel = "vmlinux"
        if case .failure(let why) = await FirecrackerProcess.start(relative, limits: limits, id: "x") {
            #expect(why == .invalid(.notAbsolute("vmlinux")))
        } else {
            Issue.record("started")
        }
        var gone = limits
        gone.configuration = "/no/such/folder/firecracker.json"
        if case .failure(let why) = await FirecrackerProcess.start(machine, limits: gone, id: "x") {
            #expect(why == .configurationNotWritten("/no/such/folder/firecracker.json"))
        } else {
            Issue.record("started")
        }
    }
}

/// The real helper with a shell in Firecracker's place. Needs Landlock
/// ABI 4 and a host that lets the helper copy a caged process's sockets
/// (not a container without CAP_SYS_PTRACE);
/// `Sources/rv-c/tests/vmm_cage_test.sh` tests the limits themselves.
enum VMMCageHost {
    static let helper: String? = {
        let beside = URL(fileURLWithPath: "/proc/self/exe").resolvingSymlinksInPath().deletingLastPathComponent()
            .appendingPathComponent("rv-isolation-exec").path
        return access(beside, X_OK) == 0 ? beside : nil
    }()

    static func arguments(_ script: String, socket: String = "/tmp/rv-no-such/v.sock") -> [String] {
        ["--confine", "4"] + ["/bin", "/usr", "/lib", "/lib64"].flatMap { ["--read", $0] }
            + ["--vsock", socket, "--parent", String(getpid()), "--", "/bin/sh", "sh", "-c", script]
    }

    static let works: Bool = {
        guard let helper else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = arguments("exit 0")
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }()
}

@Suite("Firecracker process", .serialized, .timeLimit(.minutes(1)), .enabled(if: VMMCageHost.works))
struct FirecrackerProcessTests {
    private func launch(_ script: String) async throws -> FirecrackerProcess {
        try await FirecrackerProcess.launch(try #require(VMMCageHost.helper), VMMCageHost.arguments(script)).get()
    }

    private func waitForConsole(_ process: FirecrackerProcess, _ text: String) async throws {
        for _ in 0..<400 where process.console.contains(text) == false { try await Task.sleep(for: .milliseconds(5)) }
        #expect(process.console.contains(text))
    }

    /// Gone, or dead and waiting for init to reap it.
    private func hasEnded(_ pid: pid_t) -> Bool {
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8) else { return true }
        return stat.split(separator: ")").last?.hasPrefix(" Z") == true
    }

    @Test func itsConsoleAndStatusComeBack() async throws {
        let process = try await launch("echo out; echo err >&2; exit 7")
        #expect(await process.wait() == 7)
        #expect(process.console == "out\nerr\n")
        #expect(process.isRunning == false)
        // Its number may be another process's by now.
        process.kill()
    }

    @Test func aRequestTheHelperRefusesSaysWhy() async throws {
        let helper = try #require(VMMCageHost.helper)
        let process = try await FirecrackerProcess.launch(helper, ["--confine", "4", "--vsock", "v.sock", "--", "/bin/true", "true"]).get()
        #expect(await process.wait() == 125)
        #expect(process.console.hasPrefix("rv box: the VM was not started: "))
    }

    @Test func killingItEndsBothProcesses() async throws {
        let process = try await launch("echo $$; while :; do :; done")
        try await waitForConsole(process, "\n")
        let inside = try #require(pid_t(process.console.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(process.isRunning && hasEnded(inside) == false)
        process.kill()
        #expect(await process.wait() == 128 + SIGKILL)
        #expect(hasEnded(inside))
    }

    @Test func aPausedVMStandsStill() async throws {
        let process = try await launch("i=0; while :; do i=$((i+1)); echo $i; done")
        try await waitForConsole(process, "\n")
        process.pause()
        try await Task.sleep(for: .milliseconds(100))
        let paused = process.console
        try await Task.sleep(for: .milliseconds(100))
        #expect(process.console == paused && process.isRunning)
        process.resume()
        for _ in 0..<400 where process.console == paused { try await Task.sleep(for: .milliseconds(5)) }
        #expect(process.console != paused)
        process.kill()
        #expect(await process.wait() == 128 + SIGKILL)
    }
}
