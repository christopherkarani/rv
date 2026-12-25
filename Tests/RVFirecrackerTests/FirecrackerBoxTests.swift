import Foundation
import Glibc
import RVBoxHost
import RVMicroVMCore
import Synchronization
import Testing
@testable import RVFirecracker

/// What happens around a boot and before the first agent, against a guest
/// the test plays. `Scripts/firecracker-box-e2e.sh` boots the real one.
@Suite("Firecracker box", .timeLimit(.minutes(1)))
struct FirecrackerBoxTests {
    /// What rv ran in the guest, in order, and how each ends there: the
    /// first word that a command holds decides.
    private final class Script: Sendable {
        let asked = Mutex<[[String]]>([])
        let answers: [(word: String, status: UInt8, output: String)]

        init(_ answers: [(word: String, status: UInt8, output: String)] = []) { self.answers = answers }

        var commands: [[String]] { asked.withLock { $0 } }

        func play(_ peer: FakeGuest.Peer) {
            let request = peer.request()
            // The host asked for the VM's end: nothing is asked for.
            guard request.isEmpty == false else { return }
            asked.withLock { $0.append(request) }
            peer.send("R")
            // Everything the host sends goes in, as the guest's tar takes it.
            while let frame = peer.frame() {
                if frame.type == "C" { break }
                if frame.type == "I" {
                    let count = UInt32(frame.payload.count).bigEndian
                    peer.send("K", withUnsafeBytes(of: count) { Array($0) })
                }
            }
            let answer = answers.first { answer in request.contains { $0.contains(answer.word) } }
            if let output = answer?.output, output.isEmpty == false { peer.send("O", output) }
            peer.send("Q", [answer?.status ?? 0])
        }
    }

    private struct Fixture {
        let folder: String
        let guest: FakeGuest
        let box: FirecrackerBox
        var source: String { "\(folder)/copy" }
    }

    /// A box whose VM is `sleep` and whose guest is `script`.
    private func withBox(_ script: Script, _ body: (Fixture) async throws -> Void) async throws {
        let guest = try FakeGuest { script.play($0) }
        let folder = guest.folder
        try FileManager.default.createDirectory(atPath: "\(folder)/copy/src", withIntermediateDirectories: true)
        try "one\n".write(toFile: "\(folder)/copy/src/a.txt", atomically: false, encoding: .utf8)
        let id = try #require(BoxProjectID(String(repeating: "ab", count: 16)))
        let layout = BoxProjectVMLayout(stateRoot: "\(folder)/state", project: id)
        let plan = try BoxVMBoot.plan(
            request: BoxRunRequest(project: "/work/app", id: id, agent: "codex", publishPorts: []), layout: layout,
            home: "/home/rv", user: "rv", seeded: false, treeBytes: 0, servicePorts: [], grants: BoxPortGrants(),
            devices: .firecracker
        ).get()
        let process = try await FirecrackerProcess.launch("/bin/sleep", ["60"]).get()
        let box = FirecrackerBox(
            plan: plan, project: "/work/app",
            ports: BoxPortForwarder.start(
                hostSocket: "\(folder)/none.sock", project: "/work/app", layout: layout, reserved: []),
            channel: guest.channel, process: process, folders: try BootFolders.make(files: "\(folder)/boot"))
        defer { process.kill() }
        try await body(Fixture(folder: folder, guest: guest, box: box))
        box.ports.stop()
    }

    private func setUp(_ fixture: Fixture, addons: [String] = [], settles: Bool = false) async throws -> [String] {
        try await fixture.box.setUp(
            source: TreeArchive(fixture.source, skipsBuildFolders: true), addons: addons, settles: settles)
    }

    // MARK: setup

    @Test("the clock and the plan first, then the copy, then the setup, all as root; the copy goes last")
    func order() async throws {
        let script = Script([(BoxVMBoot.initPath, 0, "rv-box-init: kept src/b.txt\n")])
        try await withBox(script) { fixture in
            _ = try await setUp(fixture, addons: ["/opt/swift", "/opt/other"])
            let commands = script.commands
            try #require(commands.count == 4)
            #expect(commands.allSatisfy { $0.contains("U root") })
            #expect(commands[0].suffix(6).contains("A /opt/other"))
            #expect(commands[0].contains("A /dev/vdg") && commands[0].contains("A /dev/vdh"))
            #expect(commands[1].contains("A /rv/stage/source"))
            #expect(commands[2].contains("E RV_BOX_USER=rv"))
            #expect(commands[2].contains { $0.contains(BoxVMBoot.initPath) })
            #expect(commands[3].contains("A /bin/rm") && commands[3].contains("A /rv/stage/source"))
        }
    }

    @Test("a step that fails ends the setup there, with what the guest said made safe to print")
    func failures() async throws {
        let cases: [(word: String, says: String, steps: Int)] = [
            ("rv-prepare", "cannot prepare the box (exit 3): no", 1),
            ("rv-copy", "cannot copy files into the box (exit 3): no", 2),
            (BoxVMBoot.initPath, "box setup failed (exit 3): no", 3),
        ]
        for (word, says, steps) in cases {
            let script = Script([(word, 3, "no\u{1B}[2J such device\n")])
            try await withBox(script) { fixture in
                let error = await #expect(throws: SetupError.self) { _ = try await setUp(fixture) }
                let text = "\(try #require(error))"
                #expect(text.hasPrefix(says) && text.contains("such device"))
                #expect(text.contains("\u{1B}") == false)
                #expect(script.commands.count == steps)
            }
        }
    }

    @Test("a copy that cannot be read whole stops the box, though the guest unpacked what came")
    func unreadableSource() async throws {
        let script = Script()
        try await withBox(script) { fixture in
            // Deeper than ``TreeWalk`` goes, below files that did arrive.
            let deep = String(repeating: "/d", count: 210)
            try FileManager.default.createDirectory(atPath: fixture.source + deep, withIntermediateDirectories: true)
            let error = await #expect(throws: SetupError.self) { _ = try await setUp(fixture) }
            #expect("\(try #require(error))".contains("/d/d/"))
            #expect(script.commands.contains { $0.contains { $0.contains(BoxVMBoot.initPath) } } == false)
        }
    }

    @Test("home files that do not arrive are said to be missing, and no token leaves the stage")
    func homeFiles() async throws {
        let script = Script()
        try await withBox(script) { fixture in
            #expect(await fixture.box.stageHome(token: "../../etc", home: nil) == false)
            #expect(await fixture.box.stageHome(token: String(repeating: "7", count: 32), home: nil) == false)
            #expect(script.commands.isEmpty)
        }
    }

    // MARK: before a boot

    @Test("a box needs rv's copy of the project, and refuses ports it could not connect")
    func refusals() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let options = BoxHoldOptions(
            layout: MicroVMLayout(root: root), image: "img", project: "/work/app",
            id: try #require(BoxProjectID(String(repeating: "ab", count: 16))), cpus: 1, memoryMiB: 512)
        let parts = FirecrackerBox.Parts(
            files: BoxBootFiles(firecracker: "/none", kernel: "/none", root: "/none"), addons: [], guestInit: "/none",
            helper: "/none")
        func refusal(_ source: String?, relay: [Int] = [], publish: [Int] = []) async -> String {
            let request = BoxAttachRequest(
                project: "/work/app", image: "img", agent: "codex", command: ["/bin/true"], environment: [],
                terminal: false, relayPorts: relay, publishPorts: publish, source: source)
            do {
                _ = try await FirecrackerBox.boot(options, request, parts: parts, activity: nil, note: { _ in })
                return "booted"
            } catch {
                return "\(error)"
            }
        }
        #expect(await refusal(nil).contains("--source"))
        #expect(await refusal("/copy", relay: [41_000]).contains("cannot connect ports"))
        #expect(await refusal("/copy", publish: [3000]).contains("cannot connect ports"))
        #expect(FileManager.default.fileExists(atPath: root.path) == false)
        #expect(await refusal(root.path + "/missing").contains("cannot read rv's copy"))
    }

    // MARK: pieces

    /// The image's environment is not in its file system.
    @Test("the environment is the one the image's Containerfile sets")
    func imageEnvironment() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(
            contentsOf: repository.appendingPathComponent("Packages/rv-microvm/image/Containerfile"), encoding: .utf8)
        var set: [String] = []
        for line in text.replacing("\\\n", with: " ").split(separator: "\n") where line.hasPrefix("ENV ") {
            set += line.dropFirst(4).split(separator: " ").map(String.init)
        }
        #expect(set.isEmpty == false)
        #expect(Set(set) == Set(FirecrackerBox.imageEnvironment) && set.count == FirecrackerBox.imageEnvironment.count)
    }

    @Test("the console's reason is shown, one line of it and safe to print")
    func lastWords() {
        let console = "[ 0.1] noise\r\nrv-guest-init: FAILED no \u{1B}[31mroot\r\n[ 0.2] reboot: Restarting system\r\n"
        let words = FirecrackerBox.lastWords(console)
        #expect(words.hasPrefix(": rv-guest-init: FAILED no ") && words.hasSuffix("root"))
        #expect(words.contains("\u{1B}") == false && words.contains("noise") == false)
        #expect(FirecrackerBox.lastWords("one\ntwo\n") == ": two")
        #expect(FirecrackerBox.lastWords("") == "")
        #expect(FirecrackerBox.lastWords(String(repeating: "x", count: 5000)).count < 400)
    }

    @Test("a disk file is sparse and the owner's, keeps what it has, and is never a link")
    func disks() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("project.ext4").path
        try BoxDiskFiles.make(path, bytes: 8 << 30)
        var info = stat()
        #expect(lstat(path, &info) == 0)
        #expect(info.st_size == 8 << 30 && info.st_blocks == 0 && info.st_mode & 0o7777 == 0o600)
        try BoxDiskFiles.make(path, bytes: 1 << 20)
        #expect(lstat(path, &info) == 0 && info.st_size == 8 << 30)
        try BoxDiskFiles.makeNew(path, bytes: 1 << 20)
        #expect(lstat(path, &info) == 0 && info.st_size == 1 << 20)

        let link = folder.appendingPathComponent("home.ext4").path
        #expect(symlink(path, link) == 0)
        #expect(throws: SetupError.self) { try BoxDiskFiles.make(link, bytes: 1) }
        let empty = folder.appendingPathComponent("build.ext4").path
        #expect(FileManager.default.createFile(atPath: empty, contents: nil))
        #expect(throws: SetupError.self) { try BoxDiskFiles.make(empty, bytes: 1) }
        #expect(try BoxDiskFiles.resolved(link) == BoxDiskFiles.resolved(path))
        #expect(throws: SetupError.self) { try BoxDiskFiles.resolved(path + ".missing") }
    }
}
