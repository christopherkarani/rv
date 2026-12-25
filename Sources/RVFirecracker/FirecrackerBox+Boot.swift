import Foundation
import Glibc
import RVBoxHost
import RVMicroVMCore

extension FirecrackerBox {
    /// How long the VM may take until rv's program in it answers.
    private static let readyLimit: Duration = .seconds(20)

    /// Boots the project's box for `request` and sets it up. Nothing is
    /// left running, and nothing but the project's disks is left behind,
    /// when it throws.
    package static func boot(
        _ options: BoxHoldOptions, _ request: BoxAttachRequest, parts: Parts, activity: BoxActivity?,
        note: @escaping @Sendable (String) -> Void
    ) async throws -> FirecrackerBox {
        guard let source = request.source else {
            throw SetupError("on Linux a box starts from rv's own copy of the project (--source)")
        }
        let layout = options.boxLayout
        try makePrivateDirectory(layout.directory)
        try makePrivateDirectory(layout.homeStage)
        let record = BoxVMRecordFile.read(layout)
        let seeded = record.skipsSeed(projectDiskExists: FileManager.default.fileExists(atPath: layout.projectDisk))
        let treeBytes: UInt64
        let archive: TreeArchive
        do {
            treeBytes = try TreeWalk.bytes(in: source)
            archive = try TreeArchive(source, skipsBuildFolders: true)
        } catch {
            throw SetupError("cannot read rv's copy of the project: \(error)")
        }
        let plan = try plan(options, request, seeded: seeded, treeBytes: treeBytes, grants: record.grants)
        if let line = BoxEgressCheck.refusal(environment: request.environment, relayPorts: plan.relayPorts) {
            throw SetupError(line)
        }
        if seeded == false { note("first start: copying \(options.project) into its box (once)") }
        if FileManager.default.fileExists(atPath: layout.loginDisk) == false {
            // What the box said was about a disk that is gone.
            BoxVMRecordFile.update(layout) { $0.claudeSignedIn = nil }
        }
        for disk in plan.disks { try BoxDiskFiles.make(disk.hostPath, bytes: disk.bytes) }

        let folders = try BootFolders.make(files: plan.bootDirectory)
        do {
            try BoxDiskFiles.makeNew(folders.scratch, bytes: BoxDiskFiles.scratchBytes(treeBytes: treeBytes))
            let channel = GuestChannel(socketPath: folders.socket)
            let ways = try BoxWays.open(
                channel, sockets: folders.sockets, plan: plan, gatewayPort: request.gatewayPort,
                project: options.project, layout: layout, activity: activity)
            let process: FirecrackerProcess
            do {
                process = try await startMachine(options, plan: plan, parts: parts, folders: folders)
            } catch {
                ways.stop()
                throw error
            }
            let box = FirecrackerBox(
                plan: plan, project: options.project, channel: channel, ways: ways, process: process, folders: folders)
            do {
                guard await box.channel.waitReady(within: readyLimit, isAlive: { process.isRunning }) else {
                    process.kill()
                    throw SetupError("the box VM did not start\(lastWords(process.console))")
                }
                let settles = BoxLandedSettle.claim(layout: layout)
                let lines = try await box.setUp(source: archive, addons: parts.addons.map(\.mount), settles: settles)
                lines.forEach(note)
                if settles { BoxLandedSettle.finish(layout: layout) }
                try await box.connect()
            } catch {
                await box.stop()
                throw error
            }
            BoxVMRecordFile.update(layout) {
                $0.seeded = true
                $0.image = options.image
            }
            await box.recordSignIn(in: layout)
            return box
        } catch {
            folders.remove()
            throw error
        }
    }

    private static func plan(
        _ options: BoxHoldOptions, _ request: BoxAttachRequest, seeded: Bool, treeBytes: UInt64, grants: BoxPortGrants
    ) throws -> BoxVMBootPlan {
        let boxRequest: BoxRunRequest
        switch BoxRunRequest.validate(
            project: options.project, id: options.id.rawValue, agent: request.agent, publishPorts: request.publishPorts
        ) {
        case .failure(let refusal): throw SetupError(refusal.description)
        case .success(nil): throw SetupError("invalid box request")
        case .success(let value?): boxRequest = value
        }
        let image = BoxAgentImage.current
        switch BoxVMBoot.plan(
            request: boxRequest, layout: options.boxLayout, home: image.home, user: image.user, seeded: seeded,
            treeBytes: treeBytes, servicePorts: request.relayPorts, grants: grants, devices: .firecracker
        ) {
        case .failure(let refusal): throw SetupError("cannot box \(options.project): \(refusal)")
        case .success(let plan): return plan
        }
    }

    private static func startMachine(
        _ options: BoxHoldOptions, plan: BoxVMBootPlan, parts: Parts, folders: BootFolders
    ) async throws -> FirecrackerProcess {
        func disk(_ role: BoxDisk.Role) throws -> String {
            guard let disk = plan.disks.first(where: { $0.role == role }) else {
                throw SetupError("the box has no \(role.rawValue) disk")
            }
            return try BoxDiskFiles.resolved(disk.hostPath)
        }
        let machine = FirecrackerMachine(
            image: .init(
                kernel: try BoxDiskFiles.resolved(parts.files.kernel),
                initialRamdisk: try BoxDiskFiles.resolved(parts.guestInit),
                rootFilesystem: try BoxDiskFiles.resolved(parts.files.root)),
            disks: .init(
                project: try disk(.project), home: try disk(.home), build: try disk(.build),
                scratch: try BoxDiskFiles.resolved(folders.scratch), signIn: try disk(.signIn),
                addons: try parts.addons.map { try BoxDiskFiles.resolved($0.file) }),
            vcpuCount: options.cpus, memoryMiB: options.memoryMiB, vsockPath: folders.socket)
        let limits = FirecrackerLimits(
            helper: parts.helper, binary: try BoxDiskFiles.resolved(parts.files.firecracker),
            configuration: folders.configuration)
        let disks = try await holdDisks(options.boxLayout)
        // Firecracker has it from here.
        defer { HostSocket.close(disks) }
        switch await FirecrackerProcess.start(machine, limits: limits, id: "rvbox-\(getpid())", holding: disks) {
        case .failure(let failure): throw SetupError("cannot start the box VM: \(failure)")
        case .success(let process): return process
        }
    }

    /// The lock on the box's disks, which Firecracker keeps until it ends:
    /// a holder that was killed may leave its VM a moment longer, and two
    /// VMs on one disk destroy it.
    private static func holdDisks(_ layout: BoxProjectVMLayout) async throws -> Int32 {
        let path = "\(layout.directory)/disks.lock"
        // unsafe: open gets the path as a C string that lives for the call.
        let fd = unsafe open(path, O_RDONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SetupError("cannot open \(path): \(errorText())") }
        let deadline = ContinuousClock.now + .seconds(5)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, ContinuousClock.now < deadline else {
                HostSocket.close(fd)
                throw SetupError("the box's last VM has not ended yet; run the command again")
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return fd
    }

    /// Why the guest gave up, from its console, for the end of a sentence.
    static func lastWords(_ console: String) -> String {
        let lines = console.split(whereSeparator: \.isNewline)
        let why = lines.last { $0.contains("rv-guest-init: FAILED") } ?? lines.last
        return why.map { ": \(BoxGuestInitOutput.printable(String($0.prefix(300))))" } ?? ""
    }
}

/// The host folders of one boot, gone with its VM.
struct BootFolders: Sendable {
    /// For the VM's Unix sockets: a short path, as their addresses are short.
    let sockets: String
    /// For what Firecracker reads its machine from, and the scratch disk.
    let files: String

    var socket: String { "\(sockets)/v.sock" }
    var configuration: String { "\(files)/machine.json" }
    var scratch: String { "\(files)/scratch.ext4" }

    static func make(files: String) throws -> BootFolders {
        try makePrivateDirectory(files)
        return BootFolders(
            sockets: try BoxDiskFiles.resolved(try makeRelayDirectory()), files: try BoxDiskFiles.resolved(files))
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: sockets)
        try? FileManager.default.removeItem(atPath: files)
    }
}
