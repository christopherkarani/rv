import Containerization
import ContainerizationEXT4
import ContainerizationExtras
import ContainerizationOCI
import ContainerizationOS
import Darwin
import Foundation
import RVBoxHost
import RVMicroVMCore
import SystemPackage
import Synchronization

/// One booted project VM (plan pieces 1.3, 1.4, 1.7, 1.9): the agent image
/// as root filesystem (a fresh clone each boot), the project copy, home and
/// build disks attached as virtio block devices, no network card, and only
/// the relayed loopback ports. `rv-box-init` has run when `boot` returns.
final class BoxMachine: BoxGuestMachine {
    let container: LinuxContainer
    let imageConfig: ImageConfig?
    let plan: BoxVMBootPlan
    let project: String
    /// Mac ports that were already in use and so are not published.
    let busyPublishPorts: [Int]
    private let relay: HostRelay
    /// Spare relay lanes for joining runs (``BoxSeatLanes``).
    private let lanes: BoxLaneRelay
    private let publish: PublishRelay
    /// Box ports found at run time, asked about once each.
    let ports: BoxPortForwarder
    private let github: GitHubAPIRelay?
    private let relayDirectory: String
    private let containerDirectory: URL
    private let stopped = Atomic<Bool>(false)

    private static let readyTimeout: Duration = .seconds(20)

    private init(
        container: LinuxContainer, imageConfig: ImageConfig?, plan: BoxVMBootPlan, project: String,
        busyPublishPorts: [Int], relay: HostRelay, lanes: BoxLaneRelay, publish: PublishRelay,
        ports: BoxPortForwarder, github: GitHubAPIRelay?, relayDirectory: String, containerDirectory: URL
    ) {
        self.container = container
        self.imageConfig = imageConfig
        self.plan = plan
        self.project = project
        self.busyPublishPorts = busyPublishPorts
        self.relay = relay
        self.lanes = lanes
        self.publish = publish
        self.ports = ports
        self.github = github
        self.relayDirectory = relayDirectory
        self.containerDirectory = containerDirectory
    }

    /// ``boot(_:request:activity:note:)`` as the shared holder calls it.
    static let start: BoxBoot = { options, request, activity, note in
        try await boot(options, request: request, activity: activity, note: note)
    }

    /// Boots the project's VM for `request`'s rv services. `note` gets the
    /// progress lines worth showing (first copy of the project).
    /// Bytes on the VM's ports touch `activity` (``BoxRest``).
    static func boot(
        _ options: BoxHoldOptions, request: BoxAttachRequest, activity: BoxActivity?,
        note: @escaping @Sendable (String) -> Void
    ) async throws -> BoxMachine {
        let layout = options.layout
        let problems = await AssetStatus(layout: layout).problems(image: nil)
        guard problems.isEmpty else {
            throw SetupError("\(problems.joined(separator: "; ")); run `rv-microvm prepare`")
        }
        let (image, cachedRootfs): (Containerization.Image, URL)
        do {
            (image, cachedRootfs) = try await AssetStatus(layout: layout).cachedRootfs(options.image)
        } catch {
            throw SetupError(
                "rv's agent image \(options.image) is not on this Mac yet; "
                    + "run `rv-microvm prepare --image \(options.image)` (or `--load <oci-dir>` for a local build)")
        }
        // Add-on toolchains (Swift): attached only once prepared. rv
        // prepares them before the launch and says when that failed; a box
        // without its add-on still starts (the guest's `swift` says why).
        var addons: [(mount: BoxAddonMount, rootfs: URL)] = []
        for addon in options.addons {
            if let prepared = try? await AssetStatus(layout: layout).cachedRootfs(addon.image) {
                addons.append((addon, prepared.1))
            } else {
                note("the \(addon.name) add-on is not on this Mac; the box starts without it")
            }
        }
        let imageConfig = try await image.config(for: guestPlatform).config
        let imageUser: String? = imageConfig?.user
        let user = (imageUser?.isEmpty ?? true) ? "rv" : (imageUser ?? "rv")
        let homeEntry: String? = imageConfig?.env?.first(where: { $0.hasPrefix("HOME=") })
        let home = homeEntry.map { String($0.dropFirst(5)) } ?? "/home/\(user)"

        let boxLayout = options.boxLayout
        try makePrivateDirectory(boxLayout.directory)
        let record = BoxVMRecordFile.read(boxLayout)
        let projectDiskExists = FileManager.default.fileExists(atPath: boxLayout.projectDisk)
        let seeded = record.skipsSeed(projectDiskExists: projectDiskExists)
        let treeBytes = projectDiskExists ? 0 : measureTree(options.project)
        let boxRequest: BoxRunRequest
        switch BoxRunRequest.validate(
            project: options.project, id: options.id.rawValue, agent: request.agent, publishPorts: request.publishPorts
        ) {
        case .failure(let refusal): throw SetupError(refusal.description)
        case .success(nil): throw SetupError("invalid box request")
        case .success(let value?): boxRequest = value
        }
        let plan: BoxVMBootPlan
        switch BoxVMBoot.plan(
            request: boxRequest, layout: boxLayout, home: home, user: user, seeded: seeded, treeBytes: treeBytes,
            servicePorts: request.relayPorts, grants: record.grants
        ) {
        case .failure(let refusal): throw SetupError("cannot box \(options.project): \(refusal)")
        case .success(let value): plan = value
        }
        if let line = BoxEgressCheck.refusal(environment: request.environment, relayPorts: plan.relayPorts) {
            throw SetupError(line)
        }
        if !seeded {
            note("first start: copying \(options.project) into its box (once)")
        }
        for disk in plan.disks { try createDisk(disk) }
        try makePrivateDirectory(plan.bootDirectory)
        // The guest user (not the Mac user's uid) reads the launch folders
        // here; the project's 0700 folder keeps them private on the Mac.
        try makeSharedDirectory(plan.homeStageShare)
        // Claude's own login, written by Claude in the box: owner-only on
        // the Mac (the share maps the guest user to this user).
        try makeOwnerOnlyDirectory(plan.claudeLoginShare)
        try writeAtomically(plan.planText, to: "\(plan.bootDirectory)/\(BoxVMBoot.planFileName)")

        var teardown = Cleanup()
        do {
            // gh's socket only for a gateway the VM relays anyway.
            let gatewayPort = request.gatewayPort.flatMap { plan.relayPorts.contains($0) ? $0 : nil }
            return try await bootContainer(
                options: options, image: image, cachedRootfs: cachedRootfs, addons: addons, imageConfig: imageConfig,
                plan: plan, record: record, gatewayPort: gatewayPort, activity: activity, teardown: &teardown,
                note: note)
        } catch {
            await teardown.run()
            throw error
        }
    }

    private static func bootContainer(
        options: BoxHoldOptions, image: Containerization.Image, cachedRootfs: URL,
        addons: [(mount: BoxAddonMount, rootfs: URL)], imageConfig: ImageConfig?,
        plan: BoxVMBootPlan, record: BoxVMRecord, gatewayPort: Int?, activity: BoxActivity?, teardown: inout Cleanup,
        note: @Sendable (String) -> Void
    ) async throws -> BoxMachine {
        let layout = options.layout
        sweepStaleBoxContainers(layout)
        let relayDirectory = try makeRelayDirectory()
        teardown.add { try? FileManager.default.removeItem(atPath: relayDirectory) }
        let relayPlan: RelayPlan
        switch RelayPlan.make(ports: plan.relayPorts, hostDirectory: relayDirectory) {
        case .failure(let error): throw SetupError(error.description)
        case .success(let value): relayPlan = value
        }
        let relay: HostRelay
        switch HostRelay.start(relayPlan, activity: activity) {
        case .failure(let error): throw SetupError(error.description)
        case .success(let value): relay = value
        }
        teardown.add { relay.stop() }
        let lanes: BoxLaneRelay
        switch BoxLaneRelay.start(relayDirectory: relayDirectory, activity: activity) {
        case .failure(let error): throw SetupError(error.description)
        case .success(let value): lanes = value
        }
        teardown.add { lanes.stop() }
        let laneSockets = BoxLaneRelay.sockets(relayDirectory: relayDirectory)
        // Mac-to-box: the guest relay listens on a guest unix socket per
        // port, Containerization relays it out to a host unix socket, and
        // PublishRelay bridges the Mac's 127.0.0.1:<port> to that.
        let published = plan.publishPorts.map { port in
            (port: port, guest: "\(MicroVMGuest.socketDirectory)/pub\(port).sock", host: "\(relayDirectory)/q\(port).sock")
        }
        for entry in published where entry.host.utf8.count > RelayPlan.maxSocketPathBytes {
            throw SetupError("relay socket path is too long: \(entry.host)")
        }
        // Box ports found at run time: one more socket out of the guest,
        // outside the relay's pair limit (BoxPortForwardWire).
        let forwardSocket = "\(relayDirectory)/\(BoxPortForwardWire.hostSocketName)"
        guard forwardSocket.utf8.count <= RelayPlan.maxSocketPathBytes else {
            throw SetupError("relay socket path is too long: \(forwardSocket)")
        }
        let guestArguments = relayPlan.guestArguments + published.map { "pub:\($0.port)=\($0.guest)" }
            + [BoxPortForwardWire.guestArgument()]
        // gh in the box: guest /run/rv/gh.sock -> this socket -> the gateway.
        var githubRelay: GitHubAPIRelay?
        var githubSocket: String?
        if let gatewayPort {
            let host = "\(relayDirectory)/\(BoxGitHubRelay.hostSocketName)"
            guard host.utf8.count <= RelayPlan.maxSocketPathBytes else {
                throw SetupError("relay socket path is too long: \(host)")
            }
            switch GitHubAPIRelay.start(hostSocket: host, gatewayPort: gatewayPort) {
            case .failure(let error): throw SetupError(error.description)
            case .success(let relay):
                githubRelay = relay
                githubSocket = host
                teardown.add { relay.stop() }
            }
        }
        let githubHostSocket = githubSocket

        let id = "rvbox-\(getpid())-\(String(UInt32.random(in: 0...UInt32.max), radix: 16))"
        let containerDirectory = layout.containers.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: containerDirectory, withIntermediateDirectories: true)
        teardown.add { try? FileManager.default.removeItem(at: containerDirectory) }
        let rootfs = containerDirectory.appendingPathComponent("rootfs.ext4")
        guard clonefile(cachedRootfs.path, rootfs.path, 0) == 0 else {
            throw SetupError("cannot clone root filesystem: \(String(cString: strerror(errno)))")
        }
        // Each add-on gets its own clone too, so no two VMs ever share a
        // writable disk file, and the cached copy stays as unpacked.
        var addonDisks: [(mount: BoxAddonMount, disk: URL)] = []
        for addon in addons {
            let disk = containerDirectory.appendingPathComponent("addon-\(addon.mount.name).ext4")
            guard clonefile(addon.rootfs.path, disk.path, 0) == 0 else {
                throw SetupError("cannot clone the \(addon.mount.name) add-on: \(String(cString: strerror(errno)))")
            }
            addonDisks.append((addon.mount, disk))
        }

        var manager = try ContainerManager(
            kernel: Kernel(path: layout.kernel, platform: .linuxArm),
            initfs: .block(format: "ext4", source: layout.initfs.path, destination: "/", options: ["ro"]),
            root: layout.store
        )
        let ready = ReadyLatch()
        let relayErrors = CapturedOutput()
        let container = try await manager.create(
            id,
            image: image,
            rootfs: .block(
                format: "ext4", source: rootfs.path, destination: "/",
                runtimeOptions: ["vzDiskImageSynchronizationMode=fsync"]),
            networking: false,
            vm: VMResources(cpus: options.cpus, memoryInBytes: UInt64(options.memoryMiB).mib())
        ) { config in
            config.process.arguments = guestArguments
            config.process.environmentVariables = ["PATH=\(MicroVMGuest.defaultPath)"]
            config.process.workingDirectory = "/"
            config.process.user = User()
            config.process.terminal = false
            config.process.stdout = SinkWriter(sink: ready)
            config.process.stderr = SinkWriter(sink: relayErrors)
            config.hostname = "rv-box"
            // The disks, in BoxGuestDevices.containerization order: block
            // mounts get vdc, vdd, vde after the init filesystem (vda) and
            // this root filesystem (vdb). Containerization mounts them at
            // their guest paths; rv-box-init sees the mountpoints and skips
            // its own mount steps.
            for disk in plan.disks {
                config.mounts.append(.block(
                    format: "ext4", source: disk.hostPath, destination: disk.guestMount,
                    options: ["noatime"], runtimeOptions: ["vzDiskImageSynchronizationMode=fsync"]))
            }
            // Add-ons after the disks, so the disks keep their devices.
            for addon in addonDisks {
                config.mounts.append(.block(
                    format: "ext4", source: addon.disk.path, destination: addon.mount.mount, options: ["ro", "noatime"]))
            }
            config.mounts.append(.share(
                source: plan.bootDirectory, destination: BoxVMBoot.guestBootDirectory, options: ["ro"]))
            config.mounts.append(.share(
                source: plan.homeStageShare, destination: BoxHomeStage.guestDirectory, options: ["ro"]))
            config.mounts.append(.share(source: plan.claudeLoginShare, destination: BoxClaudeLogin.guestDirectory))
            // The real folder only until the first copy finished, read-only.
            if let source = plan.sourceShare {
                config.mounts.append(.share(source: source, destination: BoxGuestPlan.sourceShare, options: ["ro"]))
            }
            config.mounts.append(.share(source: layout.guestTools.path, destination: MicroVMGuest.toolsMount, options: ["ro"]))
            for entry in relayPlan.entries {
                config.sockets.append(UnixSocketConfiguration(
                    source: URL(fileURLWithPath: entry.hostSocket),
                    destination: URL(fileURLWithPath: entry.guestSocket),
                    direction: .into))
            }
            // Spare lanes: guest sockets only; a joining session's own
            // guest relay listens on loopback for them.
            for entry in laneSockets {
                config.sockets.append(UnixSocketConfiguration(
                    source: URL(fileURLWithPath: entry.host),
                    destination: URL(fileURLWithPath: entry.guest),
                    direction: .into))
            }
            for entry in published {
                config.sockets.append(UnixSocketConfiguration(
                    source: URL(fileURLWithPath: entry.guest),
                    destination: URL(fileURLWithPath: entry.host),
                    direction: .outOf))
            }
            config.sockets.append(UnixSocketConfiguration(
                source: URL(fileURLWithPath: BoxPortForwardWire.guestSocket),
                destination: URL(fileURLWithPath: forwardSocket),
                direction: .outOf))
            // The guest user runs gh; the VM is the wall, so any guest
            // process may connect (the gateway still wants the stand-in).
            if let githubHostSocket {
                config.sockets.append(UnixSocketConfiguration(
                    source: URL(fileURLWithPath: githubHostSocket),
                    destination: URL(fileURLWithPath: BoxGitHubRelay.guestSocket),
                    permissions: FilePermissions(rawValue: 0o666),
                    direction: .into))
            }
        }
        // The wall is the missing network card: refuse before anything runs.
        guard container.interfaces.isEmpty else {
            throw SetupError("the box VM has a network interface; refusing to start")
        }
        try await container.create()
        teardown.addAsync { try? await container.stop() }
        try await container.start()
        guard await waitReady(ready) else {
            let detail = BoxGuestInitOutput.printable(
                relayErrors.text.trimmingCharacters(in: .whitespacesAndNewlines), keepingNewlines: true)
            throw SetupError("guest relay did not start\(detail.isEmpty ? "" : ": \(detail)")")
        }
        // Live folder: what the refresh brought in, and what the box kept.
        // After a landing the Mac is the truth: the box's tree is first
        // recorded as what the Mac gave (BoxLandedSettle).
        let settles = BoxLandedSettle.claim(layout: options.boxLayout)
        for line in try await runGuestInit(container: container, plan: plan, settles: settles) { note(line) }
        if settles { BoxLandedSettle.finish(layout: options.boxLayout) }
        if !record.seeded || record.image != options.image {
            var updated = record
            updated.seeded = true
            updated.image = options.image
            BoxVMRecordFile.write(updated, options.boxLayout)
        }
        let (publish, busy) = PublishRelay.start(
            published.map { (port: $0.port, hostSocket: $0.host) }, activity: activity)
        teardown.add { publish.stop() }
        let ports = BoxPortForwarder.start(
            hostSocket: forwardSocket, project: options.project, layout: options.boxLayout,
            reserved: Set(plan.relayPorts + plan.publishPorts), activity: activity)
        teardown.add { ports.stop() }
        return BoxMachine(
            container: container, imageConfig: imageConfig, plan: plan, project: options.project,
            busyPublishPorts: busy, relay: relay, lanes: lanes, publish: publish, ports: ports,
            github: githubRelay, relayDirectory: relayDirectory, containerDirectory: containerDirectory)
    }

    /// `rv-box-init` as root, with the capabilities its mounts and chowns
    /// need. Nothing else ever runs with them.
    private static func runGuestInit(
        container: LinuxContainer, plan: BoxVMBootPlan, settles: Bool
    ) async throws -> [String] {
        let output = CapturedOutput()
        var process = LinuxProcessConfiguration()
        process.arguments = settles ? BoxLandedSettle.initArguments(plan.initArguments) : plan.initArguments
        process.environmentVariables = ["PATH=\(MicroVMGuest.defaultPath)", "RV_BOX_USER=\(plan.user)"]
        process.workingDirectory = "/"
        process.user = User()
        process.capabilities = .allCapabilities
        process.terminal = false
        process.stdout = SinkWriter(sink: output)
        process.stderr = SinkWriter(sink: output)
        let setup = try await container.exec("rv-box-init", configuration: process)
        try await setup.start()
        let status = try await setup.wait()
        try? await setup.delete()
        guard status.exitCode == 0 else {
            let detail = BoxGuestInitOutput.printable(
                output.text.trimmingCharacters(in: .whitespacesAndNewlines), keepingNewlines: true)
            if let line = BoxGuestInitOutput.outdatedImage(detail) { throw SetupError(line) }
            throw SetupError("box setup failed (exit \(status.exitCode))\(detail.isEmpty ? "" : ": \(detail)")")
        }
        return BoxGuestInitOutput.ownerLines(output.text)
    }

    var imageEnvironment: [String] { imageConfig?.env ?? [] }

    func command(_ request: BoxGuestCommand) async throws -> any BoxGuestProcess {
        var process: LinuxProcessConfiguration
        switch request.account {
        case .imageUser:
            process = imageConfig.map { LinuxProcessConfiguration(from: $0) } ?? LinuxProcessConfiguration()
        case .root:
            process = LinuxProcessConfiguration()
            process.user = User()
        }
        process.arguments = request.arguments
        if let environment = request.environment { process.environmentVariables = environment }
        process.workingDirectory = request.directory
        process.terminal = request.terminal
        if let input = request.input { process.stdin = StreamReader(input: input) }
        if let output = request.output { process.stdout = SinkWriter(sink: output) }
        if let errors = request.errors { process.stderr = SinkWriter(sink: errors) }
        return ContainerProcess(try await container.exec(
            "\(request.name)-\(UInt32.random(in: 0...UInt32.max))", configuration: process))
    }

    func stageHome(token: String, home: String?) async -> Bool {
        await copyStagedHome(token: token, home: home)
    }

    /// Opens the VM's relays to rv's ports on the Mac that a live session
    /// relays (`ports`: the proxy, gateway and MCP bridge relays, and gh's
    /// socket, which leads to the gateway) and shuts the rest; the relay
    /// lanes open or shut together (`lanesOpen`).
    func setRelays(openPorts ports: Set<Int>, lanesOpen: Bool) {
        relay.setOpen(ports: ports)
        lanes.setOpen(lanesOpen)
        if let github { github.setOpen(ports.contains(github.gatewayPort)) }
    }

    /// Opens relay lane `lane` for a joining session: the lane's host side
    /// leads to `ports`, and a guest relay (as root, like the boot relay)
    /// listens on guest loopback on the same ports, which the port
    /// forwarder then never offers. Nil, with the lane closed, when the
    /// guest relay did not come up.
    func openLane(_ lane: Int, ports: [Int]) async -> (any BoxGuestProcess)? {
        guard let arguments = BoxSeatLanes.relayArguments(
            relayPath: MicroVMGuest.relayPath, socketDirectory: MicroVMGuest.socketDirectory, lane: lane, ports: ports)
        else { return nil }
        self.ports.reserveLane(ports)
        lanes.open(lane: lane, ports: ports)
        var command = BoxGuestCommand(name: "rv-lane-\(lane)", arguments: arguments)
        command.account = .root
        command.environment = ["PATH=\(MicroVMGuest.defaultPath)"]
        let ready = ReadyLatch()
        command.output = ready
        command.errors = CapturedOutput()
        guard let relay = try? await self.command(command) else {
            shutLane(lane)
            return nil
        }
        guard (try? await relay.start()) != nil, await Self.waitReady(ready) else {
            try? await relay.signal(SIGKILL)
            await relay.close()
            shutLane(lane)
            return nil
        }
        return relay
    }

    /// Closes lane `lane` and ends its guest relay. Its ports may be
    /// offered again only once that relay stopped listening on them.
    func closeLane(_ lane: Int, relay: (any BoxGuestProcess)?) async {
        let freed = lanes.close(lane: lane)
        if let relay {
            try? await relay.signal(SIGKILL)
            _ = try? await relay.wait()
            await relay.close()
        }
        ports.releaseLane(freed)
    }

    /// The lane's host side leads nowhere; its ports may be offered again.
    private func shutLane(_ lane: Int) {
        ports.releaseLane(lanes.close(lane: lane))
    }

    func pause() async throws {
        try await container.withVirtualMachineInstance { try await $0.pause() }
    }

    func resume() async throws {
        try await container.withVirtualMachineInstance { try await $0.resume() }
    }

    /// Pauses the VM for a rest (``BoxRest``): the port watch stops asking
    /// the guest first, since a paused guest answers nothing.
    func rest() async throws {
        ports.rest()
        do {
            try await pause()
        } catch {
            ports.wake()
            throw error
        }
    }

    /// Resumes a resting VM and puts the guest's clock right at once
    /// (Containerization only syncs it every 30 s, and a guest clock
    /// minutes behind breaks logins and TLS).
    func wake() async throws {
        try await resume()
        await syncClock()
        ports.wake()
    }

    private func syncClock() async {
        _ = try? await container.withVirtualMachineInstance { vm in
            let agent = try await vm.dialAgent()
            if let vminitd = agent as? Vminitd {
                var now = timeval()
                if gettimeofday(&now, nil) == 0 {
                    try? await vminitd.setTime(sec: Int64(now.tv_sec), usec: Int32(now.tv_usec))
                }
            }
            try? await agent.close()
        }
    }

    /// The guest programs' memory and CPU (its container's cgroup); nil
    /// when the guest did not answer.
    func usage() async -> BoxGuestUsage? {
        guard let stats = try? await container.statistics(categories: [.memory, .cpu]) else { return nil }
        guard let memory = stats.memory, let cpu = stats.cpu else { return nil }
        return BoxGuestUsage(
            anonBytes: memory.anon, fileBytes: memory.cacheBytes, usageBytes: memory.usageBytes,
            limitBytes: memory.limitBytes, inactiveFileBytes: memory.inactiveFile, slabBytes: memory.slabBytes,
            refaultFile: memory.workingsetRefaultFile, cpuMicros: cpu.usageUsec)
    }

    /// Stops the VM and removes everything this boot made on the host. The
    /// disks stay. Safe to call twice.
    func stop() async {
        guard stopped.exchange(true, ordering: .acquiringAndReleasing) == false else { return }
        publish.stop()
        ports.stop()
        // `container.stop()` flushes the disks only as its last step, and
        // skips that when an earlier step fails: homes came back with
        // OpenCode's service.json as 64 zero bytes and every disk marked
        // needs_recovery. The guest writes its page cache out first.
        await syncGuest()
        try? await container.stop()
        relay.stop()
        lanes.stop()
        github?.stop()
        try? FileManager.default.removeItem(atPath: relayDirectory)
        try? FileManager.default.removeItem(at: containerDirectory)
    }

    /// Runs `sync` in the guest, waiting at most `syncTimeout`: a hung
    /// guest must not hold the stop.
    private func syncGuest() async {
        let done = Mutex(false)
        let task = Task {
            _ = await finish(BoxGuestCommand(name: "rv-sync", arguments: ["/bin/sync"]))
            done.withLock { $0 = true }
        }
        let deadline = ContinuousClock.now + Self.syncTimeout
        while done.withLock({ $0 }) == false, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if done.withLock({ $0 }) == false { task.cancel() }
    }

    /// How long a stop waits for the guest's `sync`.
    static let syncTimeout: Duration = .seconds(5)

    // MARK: Host files

    /// Creates a missing disk as an empty journalled ext4 file (sparse).
    /// Containerization mounts it at once; rv-box-init never formats it.
    private static func createDisk(_ disk: BoxDisk) throws {
        if FileManager.default.fileExists(atPath: disk.hostPath) { return }
        let staged = "\(disk.hostPath).\(getpid()).new"
        try? FileManager.default.removeItem(atPath: staged)
        do {
            let formatter = try EXT4.Formatter(FilePath(staged), minDiskSize: disk.bytes, journal: .default)
            try formatter.close()
        } catch {
            try? FileManager.default.removeItem(atPath: staged)
            throw SetupError("cannot create the \(disk.role.rawValue) disk: \(error)")
        }
        guard chmod(staged, 0o600) == 0, rename(staged, disk.hostPath) == 0 else {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(atPath: staged)
            throw SetupError("cannot install the \(disk.role.rawValue) disk: \(reason)")
        }
    }

    /// Bytes the first copy needs, to size the project disk. Bounded: past
    /// a million entries the disk is big enough to hold the tree's growth
    /// for the minimum size anyway, and the walk stops.
    private static func measureTree(_ root: String) -> UInt64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(
            at: URL(fileURLWithPath: root, isDirectory: true), includingPropertiesForKeys: keys,
            options: [], errorHandler: { _, _ in true })
        else { return 0 }
        var total: UInt64 = 0
        var entries = 0
        for case let url as URL in walker {
            entries += 1
            if entries > 1_000_000 { break }
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total &+= UInt64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    private static func makePrivateDirectory(_ path: String) throws {
        try FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// A 0700 directory of this user, not a link (made when missing).
    private static func makeOwnerOnlyDirectory(_ path: String) throws {
        try FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
            chmod(path, 0o700) == 0
        else {
            throw SetupError("\(path) is not a private directory rv can share")
        }
    }

    /// A 0755 directory, not a link (made when missing).
    private static func makeSharedDirectory(_ path: String) throws {
        try FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, chmod(path, 0o755) == 0 else {
            throw SetupError("\(path) is not a directory rv can share")
        }
    }

    private static func makeRelayDirectory() throws -> String {
        RelayDirectories.sweep(in: RelayDirectories.parent, isAlive: { kill($0, 0) == 0 || errno != ESRCH })
        var template = Array(RelayDirectories.template(pid: getpid()).utf8CString)
        guard let created = template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress!) }),
            String(cString: created).hasPrefix("/")
        else {
            throw SetupError("cannot create relay directory: \(String(cString: strerror(errno)))")
        }
        return String(cString: created)
    }

    private static func sweepStaleBoxContainers(_ layout: MicroVMLayout) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: layout.containers.path) else { return }
        for name in names {
            let parts = name.split(separator: "-")
            guard parts.count == 3, parts[0] == "rvbox", let pid = pid_t(parts[1]) else { continue }
            if kill(pid, 0) != 0, errno == ESRCH {
                try? FileManager.default.removeItem(at: layout.containers.appendingPathComponent(name))
            }
        }
    }

    private static func waitReady(_ latch: ReadyLatch) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await latch.wait() }
            group.addTask {
                try? await Task.sleep(for: BoxMachine.readyTimeout)
                latch.fail()
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}

/// A process in the box's container.
final class ContainerProcess: BoxGuestProcess {
    private let process: LinuxProcess

    init(_ process: LinuxProcess) { self.process = process }

    func start() async throws { try await process.start() }
    func wait() async throws -> Int32 { try await process.wait().exitCode }

    func signal(_ number: Int32) async throws {
        let signal = Signal(rawValue: number)
        try await process.kill(signal.linuxSignal() ?? signal)
    }

    func resize(columns: UInt16, rows: UInt16) async throws {
        try await process.resize(to: Terminal.Size(width: columns, height: rows))
    }

    func close() async { try? await process.delete() }
}
