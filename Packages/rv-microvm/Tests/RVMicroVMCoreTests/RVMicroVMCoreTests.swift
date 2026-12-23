import Darwin
import Foundation
import Testing
@testable import RVMicroVMCore

private func validate(
    root: String = "/state",
    image: String = "alpine:3.20",
    workspace: String = "/Users/dev/project",
    cpus: Int = 2,
    memoryMiB: Int = 1024,
    relayPorts: [Int] = [],
    env: [String] = [],
    command: [String] = ["/bin/sh"],
    fd: Int32? = nil,
    nonce: String? = nil
) -> Result<RunOptions, MicroVMOptionError> {
    RunOptions.validate(
        root: root, image: image, workspace: workspace, cpus: cpus, memoryMiB: memoryMiB,
        relayPorts: relayPorts, forwardedEnvironment: env, command: command,
        handshakeDescriptor: fd, nonce: nonce, hostCPUs: 8, hostMemoryMiB: 16384
    )
}

private func failure(_ result: Result<RunOptions, MicroVMOptionError>) -> MicroVMOptionError? {
    if case .failure(let error) = result { return error }
    return nil
}

@Suite("RunOptions")
struct RunOptionsTests {
    @Test("the guest programs get the VM's memory less a reserve, never Containerization's 1 GiB")
    func guestMemoryIsTheVMs() {
        // 23 Dec 2026: a 2048 MiB box held its programs to 1023 MiB and froze.
        #expect(RunOptions.guestMemoryBytes(vmMiB: 2048) == UInt64(1792) << 20)
        #expect(RunOptions.guestMemoryBytes(vmMiB: 4096) == UInt64(3840) << 20)
        #expect(RunOptions.guestMemoryBytes(vmMiB: RunOptions.minimumMemoryMiB) == UInt64(128) << 20)
        #expect(RunOptions.guestMemoryBytes(vmMiB: RunOptions.defaultMemoryMiB) > UInt64(1024) << 20)
    }

    @Test("accepts a complete request and normalizes the image")
    func acceptsComplete() throws {
        let options = try validate(
            relayPorts: [8080, 9090], env: ["HTTPS_PROXY", "TERM"],
            command: ["/usr/bin/env", "bash"], fd: 3, nonce: "abc123"
        ).get()
        #expect(options.image == "docker.io/library/alpine:3.20")
        #expect(options.handshake == RunOptions.Handshake(descriptor: 3, nonce: "abc123"))
        #expect(options.layout.root.path == "/state")
        #expect(options.command == ["/usr/bin/env", "bash"])
    }

    @Test("refuses relative paths and missing commands")
    func refusesRelative() {
        #expect(failure(validate(root: "state")) == .rootMustBeAbsolute)
        #expect(failure(validate(workspace: "project")) == .workspaceMustBeAbsolute)
        #expect(failure(validate(command: [])) == .commandMissing)
        #expect(failure(validate(command: ["sh"])) == .commandMustBeAbsolute("sh"))
    }

    @Test("refuses NUL anywhere")
    func refusesNUL() {
        #expect(failure(validate(command: ["/bin/sh", "a\0b"])) == .containsNUL)
        #expect(failure(validate(env: ["A\0"])) == .containsNUL)
    }

    @Test("bounds cpus and memory by the host")
    func boundsResources() {
        #expect(failure(validate(cpus: 0)) == .cpusOutOfRange(0, maximum: 8))
        #expect(failure(validate(cpus: 9)) == .cpusOutOfRange(9, maximum: 8))
        #expect(failure(validate(memoryMiB: 128)) == .memoryOutOfRange(128, minimum: 256, maximum: 16384))
        #expect(failure(validate(memoryMiB: 16385)) == .memoryOutOfRange(16385, minimum: 256, maximum: 16384))
    }

    @Test("validates relay ports")
    func relayPorts() {
        #expect(failure(validate(relayPorts: [0])) == .invalidRelayPort(0))
        #expect(failure(validate(relayPorts: [65536])) == .invalidRelayPort(65536))
        #expect(failure(validate(relayPorts: [80, 80])) == .duplicateRelayPort(80))
        #expect(failure(validate(relayPorts: Array(1...9))) == .tooManyRelayPorts(9))
    }

    @Test("validates forwarded names")
    func forwardedNames() {
        #expect(failure(validate(env: ["1BAD"])) == .invalidEnvironmentName("1BAD"))
        #expect(failure(validate(env: ["A-B"])) == .invalidEnvironmentName("A-B"))
        #expect(failure(validate(env: ["A", "A"])) == .duplicateEnvironmentName("A"))
    }

    @Test("handshake needs both a descriptor and a nonce")
    func handshake() {
        #expect(failure(validate(fd: 3)) == .handshakeIncomplete)
        #expect(failure(validate(nonce: "abc")) == .handshakeIncomplete)
        #expect(failure(validate(fd: 2, nonce: "abc")) == .invalidHandshakeDescriptor(2))
        #expect(failure(validate(fd: 3, nonce: "a b")) == .invalidNonce)
        #expect(failure(validate(fd: 3, nonce: "")) == .invalidNonce)
    }
}

@Suite("ImageReference")
struct ImageReferenceTests {
    @Test(
        "normalizes Docker-style references",
        arguments: [
            ("alpine", "docker.io/library/alpine:latest"),
            ("alpine:3.20", "docker.io/library/alpine:3.20"),
            ("node:22-bookworm", "docker.io/library/node:22-bookworm"),
            ("org/tool:v1", "docker.io/org/tool:v1"),
            ("ghcr.io/org/tool", "ghcr.io/org/tool:latest"),
            ("localhost:5000/team/img:dev", "localhost:5000/team/img:dev"),
            ("docker.io/library/alpine:3.20", "docker.io/library/alpine:3.20"),
            (
                "alpine@sha256:" + String(repeating: "a", count: 64),
                "docker.io/library/alpine@sha256:" + String(repeating: "a", count: 64)
            ),
        ]
    )
    func normalizes(input: String, expected: String) throws {
        #expect(try ImageReference.normalize(input).get() == expected)
    }

    @Test(
        "rejects malformed references",
        arguments: ["", "Alpine", "a b", "alpine:", "alpine:-x", "/alpine", "org//img", "alpine@sha256:abc", "img:tag/x"]
    )
    func rejects(input: String) {
        #expect(throws: MicroVMOptionError.self) { try ImageReference.normalize(input).get() }
    }
}

@Suite("GuestEnvironment")
struct GuestEnvironmentTests {
    @Test("image env, then defaults for unset names, then forwarded host values")
    func layering() {
        let env = GuestEnvironment.build(
            image: ["PATH=/opt/node/bin:/usr/bin", "NODE_VERSION=22", "garbage", "1X=y"],
            forwarded: ["HTTPS_PROXY", "MISSING", "LANG"],
            host: [
                "RV_GUEST_HTTPS_PROXY": "http://u:p@127.0.0.1:4000", "RV_GUEST_LANG": "en_US.UTF-8",
                "LANG": "ignored-unprefixed", "RV_GUEST_SECRET": "nope",
            ],
            terminal: true
        )
        #expect(env == [
            "PATH=/opt/node/bin:/usr/bin",
            "NODE_VERSION=22",
            "HOME=/root",
            "LANG=en_US.UTF-8",
            "TERM=xterm-256color",
            "HTTPS_PROXY=http://u:p@127.0.0.1:4000",
        ])
    }

    @Test("never forwards a host value that was not named")
    func onlyNamed() {
        let env = GuestEnvironment.build(image: [], forwarded: [], host: ["RV_GUEST_AWS_SECRET_ACCESS_KEY": "x"], terminal: false)
        #expect(env == ["PATH=\(MicroVMGuest.defaultPath)", "HOME=/root", "LANG=C.UTF-8"])
    }
}

@Suite("RelayPlan")
struct RelayPlanTests {
    @Test("maps each port to host and guest sockets")
    func plan() throws {
        let plan = try RelayPlan.make(ports: [4000, 5000], hostDirectory: "/tmp/rvmvm.abc").get()
        #expect(plan.entries.map(\.hostSocket) == ["/tmp/rvmvm.abc/p4000.sock", "/tmp/rvmvm.abc/p5000.sock"])
        #expect(plan.guestArguments == ["/.rv/rv-guest-relay", "4000=/run/rv/p4000.sock", "5000=/run/rv/p5000.sock"])
    }

    @Test("an empty plan still starts the idle relay")
    func empty() throws {
        #expect(try RelayPlan.make(ports: [], hostDirectory: "/tmp/x").get().guestArguments == ["/.rv/rv-guest-relay"])
    }

    @Test("refuses socket paths longer than sun_path")
    func tooLong() {
        let dir = "/" + String(repeating: "d", count: 100)
        #expect(throws: MicroVMOptionError.self) { try RelayPlan.make(ports: [1], hostDirectory: dir).get() }
    }
}

@Suite("Guest command")
struct GuestCommandTests {
    @Test("terminal launches wait for a window size through the guest helper")
    func terminalWrap() {
        #expect(MicroVMGuest.commandArguments(["/bin/sh", "-l"], terminal: true)
            == ["/.rv/rv-guest-relay", "--exec-sized", "/bin/sh", "-l"])
        #expect(MicroVMGuest.commandArguments(["/bin/sh", "-l"], terminal: false) == ["/bin/sh", "-l"])
    }
}

@Suite("Layout and exit codes")
struct LayoutTests {
    @Test("rootfs cache is keyed by manifest digest hex only")
    func rootfsKey() {
        let layout = MicroVMLayout(root: URL(fileURLWithPath: "/s"))
        let hex = String(repeating: "b", count: 64)
        #expect(layout.rootfs(forDigest: "sha256:\(hex)")?.path == "/s/rootfs/\(hex).ext4")
        #expect(layout.rootfs(forDigest: "sha256:../../etc") == nil)
        #expect(layout.rootfs(forDigest: "sha512:\(hex)") == nil)
        let digestHex = MicroVMDigest.hex(MicroVMPins.initImageDigest)
        #expect(digestHex != nil)
        #expect(layout.initfs.lastPathComponent == "vminit-\(MicroVMPins.initImageTag)-\(digestHex ?? "").ext4")
    }

    @Test("init image is pinned by digest, never a tag")
    func pins() {
        #expect(MicroVMPins.initImageReference.hasSuffix("@\(MicroVMPins.initImageDigest)"))
        let name = MicroVMPins.initImageReference.split(separator: "@", maxSplits: 1)[0]
        let lastComponent = name.split(separator: "/").last ?? ""
        #expect(lastComponent.contains(":") == false, "no :tag before the digest")
    }

    @Test("guest statuses clamp to 0...255")
    func exitStatus() {
        #expect(MicroVMExit.status(fromGuest: 0) == 0)
        #expect(MicroVMExit.status(fromGuest: 130) == 130)
        #expect(MicroVMExit.status(fromGuest: 300) == 255)
        #expect(MicroVMExit.status(fromGuest: -1) == 128)
    }
}

@Suite("BridgeBudget")
struct BridgeBudgetTests {
    @Test("refuses bridges beyond the limit and frees a slot on release")
    func limit() {
        let budget = BridgeBudget(limit: 2)
        #expect(budget.tryAcquire())
        #expect(budget.tryAcquire())
        #expect(budget.tryAcquire() == false)
        budget.release()
        #expect(budget.tryAcquire())
        #expect(budget.tryAcquire() == false)
    }

    @Test("the shared relay budget is bounded")
    func defaultLimit() {
        #expect(BridgeBudget.relayLimit == 128)
    }
}

@Suite("WorkspaceControlMounts")
struct WorkspaceControlMountTests {
    private func plan(_ kinds: [String: WorkspaceControlMounts.Kind]) -> Result<[WorkspaceControlMounts.Mount], WorkspaceControlMounts.Refusal> {
        WorkspaceControlMounts.plan(workspace: "/w") { kinds[$0] ?? .absent }
    }

    @Test("a git repo with rv config: control paths read-only, entries pinned, parents first")
    func repo() throws {
        let mounts = try plan([
            ".git": .directory, ".git/hooks": .directory, ".git/config": .file,
            ".rv": .directory, ".config": .directory, ".config/rv": .directory,
        ]).get()
        #expect(mounts == [
            .init(path: "/w/.git", readOnly: false),
            .init(path: "/w/.git/hooks", readOnly: true),
            .init(path: "/w/.git/config", readOnly: true),
            .init(path: "/w/.rv", readOnly: true),
            .init(path: "/w/.config", readOnly: false),
            .init(path: "/w/.config/rv", readOnly: true),
        ])
    }

    @Test("a worktree gitfile is read-only; nothing under it is probed")
    func gitfile() throws {
        let mounts = try plan([".git": .file, ".git/hooks": .directory]).get()
        #expect(mounts == [.init(path: "/w/.git", readOnly: true)])
    }

    @Test("an empty .git or .config (rv's placeholder in a plain folder) is read-only whole")
    func emptyPlaceholders() throws {
        let mounts = try plan([".git": .emptyDirectory, ".rv": .emptyDirectory, ".config": .emptyDirectory]).get()
        #expect(mounts == [
            .init(path: "/w/.git", readOnly: true),
            .init(path: "/w/.rv", readOnly: true),
            .init(path: "/w/.config", readOnly: true),
        ])
    }

    @Test("an empty hooks placeholder inside a real repo is read-only")
    func emptyHooks() throws {
        let mounts = try plan([".git": .directory, ".git/hooks": .emptyDirectory, ".git/config": .file]).get()
        #expect(mounts == [
            .init(path: "/w/.git", readOnly: false),
            .init(path: "/w/.git/hooks", readOnly: true),
            .init(path: "/w/.git/config", readOnly: true),
        ])
    }

    @Test("absent paths add no mounts")
    func absent() throws {
        #expect(try plan([:]).get().isEmpty)
    }

    @Test("a non-empty .git or .config missing its protected children is refused")
    func missingChildren() {
        #expect(plan([".git": .directory, ".git/config": .file]) == .failure(.missingChild("/w/.git/hooks")))
        #expect(plan([".git": .directory, ".git/hooks": .directory]) == .failure(.missingChild("/w/.git/config")))
        #expect(plan([".config": .directory]) == .failure(.missingChild("/w/.config/rv")))
    }

    @Test("a symlinked control path is refused: sharing it would follow the link out of the workspace")
    func symlink() {
        #expect(plan([".git": .symlink]) == .failure(.unsupported("/w/.git")))
        #expect(plan([".config": .directory, ".config/rv": .symlink]) == .failure(.unsupported("/w/.config/rv")))
    }

    @Test("other file types are refused")
    func other() {
        #expect(plan([".rv": .other]) == .failure(.unsupported("/w/.rv")))
    }

    @Test("agent and editor config a host tool runs later is read-only inside a pinned directory")
    func runLaterInsidePinned() throws {
        let mounts = try plan([
            ".claude": .directory, ".claude/settings.json": .file, ".claude/settings.local.json": .file,
            ".claude/hooks": .emptyDirectory, ".claude/commands": .directory,
        ]).get()
        #expect(mounts == [
            .init(path: "/w/.claude", readOnly: false),
            .init(path: "/w/.claude/settings.json", readOnly: true),
            .init(path: "/w/.claude/settings.local.json", readOnly: true),
            .init(path: "/w/.claude/hooks", readOnly: true),
        ], "other .claude content (commands, skills) stays writable")
    }

    @Test("root run-later files are read-only when present")
    func runLaterRootFiles() throws {
        let mounts = try plan([".mcp.json": .file, ".envrc": .file, "opencode.json": .file, "opencode.jsonc": .file]).get()
        #expect(mounts == [
            .init(path: "/w/.mcp.json", readOnly: true),
            .init(path: "/w/opencode.json", readOnly: true),
            .init(path: "/w/opencode.jsonc", readOnly: true),
            .init(path: "/w/.envrc", readOnly: true),
        ])
    }

    @Test("an empty agent config directory (rv's placeholder) is read-only whole")
    func runLaterEmptyPinned() throws {
        let mounts = try plan([".vscode": .emptyDirectory, ".gemini": .emptyDirectory]).get()
        #expect(mounts == [
            .init(path: "/w/.gemini", readOnly: true),
            .init(path: "/w/.vscode", readOnly: true),
        ])
    }

    @Test("a nested directory on the way to a protected file is pinned too")
    func nestedPinned() throws {
        let mounts = try plan([
            ".gemini": .directory, ".gemini/settings.json": .file,
            ".gemini/config": .directory, ".gemini/config/hooks.json": .file,
        ]).get()
        #expect(mounts == [
            .init(path: "/w/.gemini", readOnly: false),
            .init(path: "/w/.gemini/settings.json", readOnly: true),
            .init(path: "/w/.gemini/config", readOnly: false),
            .init(path: "/w/.gemini/config/hooks.json", readOnly: true),
        ])
        #expect(
            plan([".gemini": .directory, ".gemini/settings.json": .file, ".gemini/config": .emptyDirectory])
                == .success([
                    .init(path: "/w/.gemini", readOnly: false),
                    .init(path: "/w/.gemini/settings.json", readOnly: true),
                    .init(path: "/w/.gemini/config", readOnly: true),
                ])
        )
    }

    @Test("a non-empty agent config directory missing a protected child is refused")
    func runLaterMissingChild() {
        #expect(plan([".vscode": .directory, ".vscode/settings.json": .file])
            == .failure(.missingChild("/w/.vscode/tasks.json")))
        #expect(plan([".claude": .directory, ".claude/settings.json": .file, ".claude/settings.local.json": .file])
            == .failure(.missingChild("/w/.claude/hooks")))
    }

    @Test("a symlinked agent config file is refused")
    func runLaterSymlink() {
        #expect(plan([".mcp.json": .symlink]) == .failure(.unsupported("/w/.mcp.json")))
    }

    @Test("every run-later path is covered by a mount when its parents exist")
    func layoutCoversEveryPath() throws {
        var kinds: [String: WorkspaceControlMounts.Kind] = [:]
        let all = ProtectedWorkspacePaths.controlFiles + ProtectedWorkspacePaths.runLaterFiles
        let trees = ProtectedWorkspacePaths.trees
        for path in all { kinds[path] = .file }
        for path in trees { kinds[path] = .directory }
        for path in all + trees {
            var parts = path.split(separator: "/").dropLast()
            while parts.isEmpty == false {
                kinds[parts.joined(separator: "/")] = .directory
                parts = parts.dropLast()
            }
        }
        let mounts = try plan(kinds).get()
        let readOnly = Set(mounts.filter(\.readOnly).map(\.path))
        for path in all + trees {
            #expect(readOnly.contains("/w/\(path)"), "\(path) has no read-only mount")
        }
        let writable = Set(mounts.filter { $0.readOnly == false }.map(\.path))
        for directory in ProtectedWorkspacePaths.controlPinned + ProtectedWorkspacePaths.runLaterPinned {
            #expect(writable.contains("/w/\(directory)"), "\(directory) is not pinned by a mount")
        }
    }
}

/// `ProtectedWorkspacePaths` is the catalog RVIsolation's Seatbelt rules,
/// placeholders and transfer check derive from; this package compiles the
/// same file through a symlink. The guest's mount tree must hold every
/// catalog path and pin every catalog directory. Matching is by exact name:
/// a mount covers only the spelling that exists.
@Suite("WorkspaceControlLayout parity")
struct WorkspaceControlLayoutParityTests {
    private static func flatten(_ nodes: [WorkspaceControlLayout.Node], under prefix: String = "")
        -> (protected: Set<String>, pinned: Set<String>) {
        var protected = Set<String>(), pinned = Set<String>()
        for node in nodes {
            let path = prefix.isEmpty ? node.name : "\(prefix)/\(node.name)"
            switch node {
            case .protected: protected.insert(path)
            case .pinned(_, let children):
                pinned.insert(path)
                let inner = flatten(children, under: path)
                protected.formUnion(inner.protected)
                pinned.formUnion(inner.pinned)
            }
        }
        return (protected, pinned)
    }

    @Test("the mount tree holds every catalog path and pins every catalog directory")
    func coversCatalog() {
        let tree = Self.flatten(WorkspaceControlLayout.roots)
        #expect(tree.protected == Set(ProtectedWorkspacePaths.paths))
        #expect(tree.pinned == Set(ProtectedWorkspacePaths.controlPinned + ProtectedWorkspacePaths.runLaterPinned))
    }

    @Test("roots keep their mount order: control paths, agent directories, then root files")
    func order() {
        #expect(WorkspaceControlLayout.roots.map(\.name) == [
            ".git", ".rv", ".config", ".claude", ".codex", ".cursor", ".gemini", ".vscode",
            ".mcp.json", "opencode.json", "opencode.jsonc", ".envrc",
        ])
        #expect(WorkspaceControlLayout.roots.first == .pinned(".git", [.protected("hooks"), .protected("config")]))
        #expect(WorkspaceControlLayout.roots.contains(
            .pinned(".gemini", [.protected("settings.json"), .pinned("config", [.protected("hooks.json")])])
        ))
    }
}

@Suite("SocketBridge")
struct SocketBridgeTests {
    private func pair() -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        return (fds[0], fds[1])
    }

    @Test("a client that drops while upstream is still writing ends the bridge without SIGPIPE")
    func clientDropsMidStream() async {
        // The runner may ignore SIGPIPE; the bridge itself must not depend on it.
        signal(SIGPIPE, SIG_DFL)
        let (clientPeer, client) = pair()
        let (upstream, upstreamPeer) = pair()
        // Guest side vanishes immediately; upstream keeps writing into the bridge.
        // HostRelay sets this at accept(); macOS rejects setsockopt once the peer is gone.
        SocketBridge.suppressSigpipe(client)
        close(clientPeer)
        SocketBridge.suppressSigpipe(upstreamPeer)  // the test's own writer must not die
        let writer = Thread {
            let chunk = [UInt8](repeating: 0x41, count: 65_536)
            for _ in 0..<64 {
                let written = chunk.withUnsafeBytes { write(upstreamPeer, $0.baseAddress, $0.count) }
                if written <= 0 { break }
            }
            close(upstreamPeer)
        }
        writer.start()
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                SocketBridge.bridge(client: client, upstream: upstream)
                continuation.resume()
            }
        }
        // Reaching here means the process survived and both loops ended.
        #expect(Bool(true))
    }

    @Test("bytes flow both ways and EOF ends the bridge")
    func roundTrip() async {
        let (clientPeer, client) = pair()
        let (upstream, upstreamPeer) = pair()
        async let done: Void = withCheckedContinuation { continuation in
            Thread.detachNewThread {
                SocketBridge.bridge(client: client, upstream: upstream)
                continuation.resume()
            }
        }
        _ = "ping".withCString { write(clientPeer, $0, 4) }
        var buffer = [UInt8](repeating: 0, count: 4)
        #expect(read(upstreamPeer, &buffer, 4) == 4)
        #expect(buffer == Array("ping".utf8))
        close(clientPeer)
        close(upstreamPeer)
        await done
    }
}

@Suite("RelayDirectories")
struct RelayDirectoriesTests {
    @Test("the template is absolute and under /tmp, never the cwd")
    func template() {
        let t = RelayDirectories.template(pid: 42)
        #expect(t == "/tmp/rvmvm-42.XXXXXX")
        #expect(RelayDirectories.owner(of: String(t.dropFirst("/tmp/".count)).replacingOccurrences(of: "XXXXXX", with: "abc123")) == 42)
    }

    @Test("a relative relay directory is rejected")
    func relativeRejected() {
        #expect(RelayPlan.make(ports: [4000], hostDirectory: "rvmvm-1.abc") == .failure(.relayDirectoryMustBeAbsolute("rvmvm-1.abc")))
    }

    @Test("owner parses only rvmvm-<pid>.<suffix>")
    func owner() {
        #expect(RelayDirectories.owner(of: "rvmvm-123.AbC123") == 123)
        #expect(RelayDirectories.owner(of: "rvmvm.AbC123") == nil)
        #expect(RelayDirectories.owner(of: "rvmvm-x.AbC123") == nil)
        #expect(RelayDirectories.owner(of: "rvmvm-123") == nil)
        #expect(RelayDirectories.owner(of: "other-123.x") == nil)
    }

    @Test("sweep removes dead-owner directories only")
    func sweep() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("rvsweep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: parent) }
        let fm = FileManager.default
        for name in ["rvmvm-111.aaaaaa", "rvmvm-222.bbbbbb", "rvmvm.legacy", "unrelated"] {
            try fm.createDirectory(at: parent.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try "x".write(to: parent.appendingPathComponent("rvmvm-111.aaaaaa/p1.sock"), atomically: true, encoding: .utf8)
        let removed = RelayDirectories.sweep(in: parent.path) { $0 == 222 }
        #expect(removed == ["rvmvm-111.aaaaaa"])
        let left = Set(try fm.contentsOfDirectory(atPath: parent.path))
        #expect(left == ["rvmvm-222.bbbbbb", "rvmvm.legacy", "unrelated"])
    }
}
