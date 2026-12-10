// SPIKE ONLY (Mac box spikes S1 to S4, Scripts/spikes/macbox). Never merge.
//
// `rv-macvm spike` boots ONE LASTING clone of a prepared image and takes
// commands on stdin, one per line. It exists to answer the questions the
// Mac box plan could not answer from reading code:
//   - what a guest with no network card can reach (S1),
//   - whether Xcode and the Simulator work in the guest (S2),
//   - whether save and restore work, and what a snapshot costs (S3),
//   - what a session can open (S4).
// Results are printed as `@@ name key=value ...` lines so a script can
// collect them. Nothing here is hardened: the guest is told to run
// commands with no Seatbelt and its user has passwordless sudo.
import ArgumentParser
import CryptoKit
import Darwin
import Foundation
import RVMicroVMCore
import Synchronization
@preconcurrency import Virtualization

/// What a boot was configured with; written next to a snapshot so a restore
/// uses the same machine.
struct SpikeBoot: Codable {
    var cpus: Int
    var memoryMiB: Int
    var usbInput: Bool
    var entropy: Bool
    var nat: Bool
    var shares: [String]
    var disks: [String]
}

func say(_ line: String) {
    _ = writeAll(STDOUT_FILENO, Data((line + "\n").utf8))
}

func elapsed(_ from: Date, _ to: Date = Date()) -> String {
    String(format: "%.2f", to.timeIntervalSince(from))
}

/// One exec session on an open agent connection.
final class SpikeExec: @unchecked Sendable {
    struct Outcome {
        var status: Int32
        var bytes: Int
        var sha256: String?
        var note: String?
    }

    private let connection: VZVirtioSocketConnection
    private let descriptor: Int32
    private let channel: MacVMChannel

    init?(_ connection: VZVirtioSocketConnection) {
        let descriptor = dup(connection.fileDescriptor)
        guard descriptor >= 0 else { return nil }
        self.connection = connection
        self.descriptor = descriptor
        self.channel = MacVMChannel(descriptor: descriptor)
    }

    /// Blocks until the command exits, the connection ends or the timeout
    /// passes. `sink` gets the output (stdout and stderr, as they arrive).
    func run(_ request: MacVMExecRequest, hash: Bool, timeoutSeconds: Int, sink: (Data) -> Void) -> Outcome {
        defer {
            connection.close()
            close(descriptor)
        }
        let timedOut = Mutex(false)
        let channel = self.channel
        let timer = DispatchWorkItem {
            timedOut.withLock { $0 = true }
            channel.shutdown()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeoutSeconds), execute: timer)
        defer { timer.cancel() }

        channel.send(.exec(request))
        // No stdin: the command reads end of file.
        channel.send(.input(Data()))
        var outcome = Outcome(status: 255, bytes: 0, sha256: nil, note: nil)
        switch try? channel.receive() {
        case .started?:
            break
        case .failure(let message)?:
            outcome.note = "agent refused: \(message)"
            return outcome
        default:
            outcome.note = "connection closed before the command started"
            return outcome
        }
        var hasher = SHA256()
        while true {
            guard let frame = try? channel.receive() else {
                outcome.note = timedOut.withLock { $0 } ? "timeout after \(timeoutSeconds) s" : "connection lost"
                break
            }
            var finished = false
            switch frame {
            case .output(let data), .errorOutput(let data):
                outcome.bytes += data.count
                if hash { hasher.update(data: data) }
                sink(data)
            case .exit(let status):
                outcome.status = status
                finished = true
            default:
                break
            }
            if finished { break }
        }
        if hash { outcome.sha256 = hasher.finalize().map { String(format: "%02x", $0) }.joined() }
        return outcome
    }
}

struct Spike: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spike",
        abstract: "SPIKE ONLY: boot one lasting clone of an image and drive it from stdin."
    )

    @OptionGroup var root: MacRootOption

    @Option(help: "Prepared image name.")
    var image: String = "spike"

    @Option(help: "Name of the lasting VM (a clone of the image, kept between boots).")
    var vm: String = "main"

    @Option(help: "Host directory shared read-write at the same path.")
    var workspace: String

    @Option(help: "Virtual CPUs.")
    var cpus: Int = MacVMRun.defaultCPUs

    @Option(name: .customLong("memory-mib"), help: "Guest memory in MiB.")
    var memoryMiB: Int = MacVMRun.defaultMemoryMiB

    @Option(help: "Extra share, TAG=/host/path or TAG=/host/path:ro (repeatable). Mount it in the guest with mount_virtiofs.")
    var share: [String] = []

    @Option(help: "Extra disk image, /host/image or /host/image:ro (repeatable).")
    var disk: [String] = []

    @Option(help: "Host loopback TCP port to expose at guest 127.0.0.1 (repeatable).")
    var relayPort: [Int] = []

    @Flag(help: "Give the guest a NAT network card (a control run; rv's guests have none).")
    var nat = false

    @Flag(help: "USB keyboard and pointer, as rv-macvm run uses today (default: Mac keyboard and trackpad).")
    var usbInput = false

    @Flag(help: "Add the entropy device, as rv-macvm run uses today.")
    var entropy = false

    @Flag(help: "Throw the lasting VM away and clone the image again.")
    var fresh = false

    @Option(help: "Start from this snapshot (made by the save or suspend command) instead of a cold boot.")
    var restoreFrom: String?

    @Flag(help: "Only print whether each device set supports save and restore, then exit.")
    var validateOnly = false

    @Option(help: "Seconds before a session is abandoned.")
    var execTimeout: Int = 3600

    func run() async throws {
        do {
            try await execute()
        } catch let error as ExitCode {
            throw error
        } catch {
            say("@@ error \(error)")
            throw ExitCode(1)
        }
    }

    // MARK: files

    private var spikeRoot: URL { root.layout.root.appendingPathComponent("spike", isDirectory: true) }
    private var machineDirectory: URL { spikeRoot.appendingPathComponent("vm-\(vm)", isDirectory: true) }
    private func snapshot(_ name: String) -> URL {
        spikeRoot.appendingPathComponent("snap-\(vm)", isDirectory: true).appendingPathComponent(name, isDirectory: true)
    }

    private func clone(_ source: URL, to destination: URL) throws {
        try? FileManager.default.removeItem(at: destination)
        guard clonefile(source.path, destination.path, 0) == 0 else {
            throw SetupError("cannot clone \(source.path): \(String(cString: strerror(errno))) (the root must be on APFS)")
        }
    }

    private func bytes(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? -1
    }

    /// Bytes the file really occupies on disk (a sparse or cloned file is smaller than its size).
    private func allocated(_ url: URL) -> Int64 {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return -1 }
        return Int64(info.st_blocks) * 512
    }

    private func volumeFree() -> Int64 {
        let values = try? spikeRoot.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return Int64(values?.volumeAvailableCapacity ?? -1)
    }

    // MARK: boot

    private func execute() async throws {
        guard let name = MacVMImageName.validate(image) else { throw ValidationError("invalid image name \(image)") }
        guard vm.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }), !vm.isEmpty else {
            throw ValidationError("--vm must be letters, digits or '-'")
        }
        let layout = root.layout
        let record = try JSONDecoder().decode(MacVMImageRecord.self, from: Data(contentsOf: layout.record(name)))
        guard let model = VZMacHardwareModel(dataRepresentation: record.hardwareModel), model.isSupported else {
            throw SetupError("this Mac cannot run image \(name) (macOS \(record.osVersion))")
        }
        let fm = FileManager.default
        if fresh { try? fm.removeItem(at: machineDirectory) }
        try fm.createDirectory(at: machineDirectory, withIntermediateDirectories: true)
        let diskURL = machineDirectory.appendingPathComponent(MacVMLayout.diskName)
        let auxiliaryURL = machineDirectory.appendingPathComponent(MacVMLayout.auxiliaryStorageName)

        // A restore uses the machine the snapshot was taken on.
        var boot = SpikeBoot(
            cpus: cpus, memoryMiB: memoryMiB, usbInput: usbInput, entropy: entropy, nat: nat, shares: share, disks: disk
        )
        var restoreDirectory: URL?
        if let restoreFrom {
            let directory = snapshot(restoreFrom)
            boot = try JSONDecoder().decode(SpikeBoot.self, from: Data(contentsOf: directory.appendingPathComponent("boot.json")))
            let started = Date()
            try clone(directory.appendingPathComponent(MacVMLayout.diskName), to: diskURL)
            try clone(directory.appendingPathComponent(MacVMLayout.auxiliaryStorageName), to: auxiliaryURL)
            say("@@ restore-clone snapshot=\(restoreFrom) seconds=\(elapsed(started))")
            restoreDirectory = directory
        } else if !fm.fileExists(atPath: diskURL.path) {
            let started = Date()
            try clone(layout.disk(name), to: diskURL)
            try clone(layout.auxiliaryStorage(name), to: auxiliaryURL)
            say("@@ first-clone image=\(name) seconds=\(elapsed(started))")
        }

        // One identity and one MAC for the life of this VM.
        let identifierURL = machineDirectory.appendingPathComponent("machine-id")
        let identifier: VZMacMachineIdentifier
        if let data = try? Data(contentsOf: identifierURL), let saved = VZMacMachineIdentifier(dataRepresentation: data) {
            identifier = saved
        } else {
            identifier = VZMacMachineIdentifier()
            try identifier.dataRepresentation.write(to: identifierURL)
        }
        let macURL = machineDirectory.appendingPathComponent("mac-address")
        let mac: VZMACAddress
        if let text = try? String(contentsOf: macURL, encoding: .utf8), let saved = VZMACAddress(string: text) {
            mac = saved
        } else {
            mac = VZMACAddress.randomLocallyAdministered()
            try mac.string.write(to: macURL, atomically: true, encoding: .utf8)
        }

        func spec(usbInput: Bool, entropy: Bool) throws -> MachineSpec {
            var shares = [MachineSpec.Share(tag: MacVMAgent.workspaceTag, path: workspace, readOnly: false)]
            for entry in boot.shares {
                guard let equals = entry.firstIndex(of: "=") else { throw ValidationError("--share must be TAG=/path[:ro]") }
                var path = String(entry[entry.index(after: equals)...])
                let readOnly = path.hasSuffix(":ro")
                if readOnly { path.removeLast(3) }
                shares.append(.init(tag: String(entry[..<equals]), path: path, readOnly: readOnly))
            }
            let disks = boot.disks.map { entry -> SpikeDisk in
                entry.hasSuffix(":ro") ? SpikeDisk(path: String(entry.dropLast(3)), readOnly: true) : SpikeDisk(path: entry, readOnly: false)
            }
            return MachineSpec(
                hardwareModel: model, auxiliaryStorage: auxiliaryURL, disk: diskURL,
                cpus: boot.cpus, memoryMiB: boot.memoryMiB, shares: shares,
                networkMAC: boot.nat ? mac : nil,
                machineIdentifier: identifier, macInput: !usbInput, entropy: entropy, extraDisks: disks
            )
        }

        // S3, first question: which device sets may be saved at all.
        if validateOnly {
            for (label, usb, withEntropy) in [
                ("usb-input+entropy(today)", true, true), ("usb-input", true, false),
                ("mac-input+entropy", false, true), ("mac-input", false, false),
            ] {
                do {
                    try spec(usbInput: usb, entropy: withEntropy).configuration().validateSaveRestoreSupport()
                    say("@@ validate devices=\(label) nat=\(boot.nat) shares=\(boot.shares.count) save_restore=ok")
                } catch {
                    say("@@ validate devices=\(label) nat=\(boot.nat) shares=\(boot.shares.count) save_restore=refused reason=\"\(error.localizedDescription)\"")
                }
            }
            return
        }
        let machineConfiguration = try spec(usbInput: boot.usbInput, entropy: boot.entropy).configuration()
        do {
            try machineConfiguration.validateSaveRestoreSupport()
            say("@@ validate this-boot save_restore=ok")
        } catch {
            say("@@ validate this-boot save_restore=refused reason=\"\(error.localizedDescription)\"")
        }

        let machine = Machine(machineConfiguration)
        let budget = BridgeBudget()
        for port in relayPort {
            machine.listen(port: UInt32(port)) { connection in bridgeToLoopback(connection, port: port, budget: budget) }
        }
        say("@@ boot cpus=\(boot.cpus) memory_mib=\(boot.memoryMiB) usb_input=\(boot.usbInput) entropy=\(boot.entropy) nat=\(boot.nat) mac=\(mac.string) shares=\(boot.shares.count) disks=\(boot.disks.count)")
        let started = Date()
        if let restoreDirectory {
            try await machine.restoreState(from: restoreDirectory.appendingPathComponent("state.vzvmsave"))
            let restored = Date()
            try await machine.resume()
            say("@@ restore seconds=\(elapsed(started, restored)) resume_seconds=\(elapsed(restored))")
        } else {
            try await machine.start()
            say("@@ start seconds=\(elapsed(started))")
        }
        if let connection = await connectAgent(machine, port: MacVMAgent.controlPort, seconds: MacVMRun.agentTimeoutSeconds) {
            connection.close()
            say("@@ agent-ready seconds=\(elapsed(started)) since=\(restoreDirectory == nil ? "start" : "restore")")
        } else {
            say("@@ agent-ready failed after=\(MacVMRun.agentTimeoutSeconds)")
        }
        try await commandLoop(machine, boot: boot, disk: diskURL, auxiliary: auxiliaryURL)
    }

    private func connectAgent(_ machine: Machine, port: UInt32, seconds: Int) async -> VZVirtioSocketConnection? {
        let deadline = Date().addingTimeInterval(TimeInterval(seconds))
        while true {
            if let connection = try? await machine.connect(port: port) { return connection }
            guard Date() < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    // MARK: commands

    private func commandLoop(_ machine: Machine, boot: SpikeBoot, disk: URL, auxiliary: URL) async throws {
        var port = MacVMAgent.controlPort
        var profile = MacVMSpike.noSandboxProfile
        var relays = true
        var directory = workspace
        var extra: [String: String] = [:]
        var background = 0

        func request(_ command: String, relays: Bool) -> MacVMExecRequest {
            var environment = GuestEnvironment.macOS(forwarded: [], host: [:], terminal: false)
            if extra["RVSPIKE"] == nil { environment.append("RVSPIKE=\(workspace)") }
            environment += extra.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            // {now} is the host's clock, so a guest script can compare its own.
            let line = command.replacingOccurrences(of: "{now}", with: String(Int(Date().timeIntervalSince1970)))
            return MacVMExecRequest(
                workspace: directory, arguments: ["/bin/zsh", "-c", line], environment: environment,
                terminal: false, rows: 0, columns: 0, relayPorts: relays ? relayPort : [], sandboxProfile: profile
            )
        }

        func session() async -> SpikeExec? {
            guard let connection = await connectAgent(machine, port: port, seconds: 60) else { return nil }
            return SpikeExec(connection)
        }

        func takeSnapshot(_ name: String, thenStop: Bool) async throws {
            let target = snapshot(name)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            let state = target.appendingPathComponent("state.vzvmsave")
            let freeBefore = volumeFree()
            let started = Date()
            try await machine.pause()
            let paused = Date()
            try await machine.saveState(to: state)
            let saved = Date()
            try clone(disk, to: target.appendingPathComponent(MacVMLayout.diskName))
            try clone(auxiliary, to: target.appendingPathComponent(MacVMLayout.auxiliaryStorageName))
            try JSONEncoder().encode(boot).write(to: target.appendingPathComponent("boot.json"))
            let cloned = Date()
            if thenStop { await machine.stop() } else { try await machine.resume() }
            let finished = Date()
            say(
                "@@ \(thenStop ? "suspend" : "save") name=\(name) memory_mib=\(boot.memoryMiB)"
                    + " pause_seconds=\(elapsed(started, paused)) save_seconds=\(elapsed(paused, saved))"
                    + " clone_seconds=\(elapsed(saved, cloned)) \(thenStop ? "stop" : "resume")_seconds=\(elapsed(cloned, finished))"
                    + " total_seconds=\(elapsed(started, finished)) state_bytes=\(bytes(state)) state_on_disk=\(allocated(state))"
                    + " disk_on_disk=\(allocated(disk)) volume_free_delta=\(freeBefore - volumeFree())"
            )
        }

        func shutDown(_ command: String) async {
            if let exec = await session() {
                let shutdownRequest = request(command, relays: false)
                Thread.detachNewThread { _ = exec.run(shutdownRequest, hash: false, timeoutSeconds: 120) { _ in } }
            }
            if machine.waitStopped(seconds: 180) {
                say("@@ shutdown clean=true")
            } else {
                say("@@ shutdown clean=false (hard stop; the last guest writes may be lost)")
                await machine.stop()
            }
        }

        let defaultShutdown = "sudo -n /sbin/shutdown -h now"
        while let raw = readLine(strippingNewline: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let split = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            let verb = String(split[0])
            let rest = split.count > 1 ? String(split[1]) : ""
            switch verb {
            case "note":
                say("@@ note \(rest)")
            case "agent":
                port = rest == "gui" ? MacVMSpike.guiAgentPort : MacVMAgent.controlPort
            case "profile":
                profile = rest == "rv"
                    ? "(version 1)\n(allow default)\n(deny lsopen)\n(deny appleevent-send)\n(deny file-link)\n(deny file-clone)\n"
                    : MacVMSpike.noSandboxProfile
            case "relays":
                relays = rest == "on"
            case "cwd":
                directory = rest.isEmpty ? workspace : rest
            case "env":
                if let equals = rest.firstIndex(of: "=") {
                    extra[String(rest[..<equals])] = String(rest[rest.index(after: equals)...])
                }
            case "unenv":
                extra[rest] = nil
            case "sleep":
                try? await Task.sleep(for: .seconds(Int(rest) ?? 1))
            case "wait-agent":
                let started = Date()
                if let connection = await connectAgent(machine, port: port, seconds: Int(rest) ?? 180) {
                    connection.close()
                    say("@@ wait-agent port=\(port) seconds=\(elapsed(started))")
                } else {
                    say("@@ wait-agent port=\(port) failed")
                }
            case "exec", "exechash":
                say("@@ begin \(verb) \(rest)")
                let started = Date()
                guard let exec = await session() else {
                    say("@@ \(verb) status=255 note=\"no agent on port \(port)\"")
                    continue
                }
                let hash = verb == "exechash"
                let outcome = exec.run(request(rest, relays: relays), hash: hash, timeoutSeconds: execTimeout) { data in
                    if !hash { _ = writeAll(STDOUT_FILENO, data) }
                }
                say(
                    "@@ \(verb) status=\(outcome.status) seconds=\(elapsed(started)) bytes=\(outcome.bytes)"
                        + (outcome.sha256.map { " sha256=\($0)" } ?? "") + (outcome.note.map { " note=\"\($0)\"" } ?? "")
                )
            case "bg":
                // Output goes to a file next to the VM; the session never asks for relays.
                background += 1
                let number = background
                let log = machineDirectory.appendingPathComponent("bg-\(number).log").path
                guard let exec = await session() else {
                    say("@@ bg n=\(number) status=255 note=\"no agent on port \(port)\"")
                    continue
                }
                let detached = request(rest, relays: false)
                let timeout = execTimeout
                say("@@ bg n=\(number) started log=\(log) command=\(rest)")
                Thread.detachNewThread {
                    let started = Date()
                    let file = open(log, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
                    let outcome = exec.run(detached, hash: false, timeoutSeconds: timeout) { data in
                        if file >= 0 { _ = writeAll(file, data) }
                    }
                    if file >= 0 { close(file) }
                    say(
                        "@@ bg n=\(number) status=\(outcome.status) seconds=\(elapsed(started)) bytes=\(outcome.bytes)"
                            + (outcome.note.map { " note=\"\($0)\"" } ?? "")
                    )
                }
            case "pause":
                let started = Date()
                try await machine.pause()
                say("@@ pause seconds=\(elapsed(started))")
            case "resume":
                let started = Date()
                try await machine.resume()
                say("@@ resume seconds=\(elapsed(started))")
            case "save":
                do {
                    try await takeSnapshot(rest, thenStop: false)
                } catch {
                    say("@@ save name=\(rest) failed reason=\"\(error.localizedDescription)\"")
                    // A failed save leaves the guest paused.
                    try? await machine.resume()
                }
            case "suspend":
                do {
                    try await takeSnapshot(rest, thenStop: true)
                    return
                } catch {
                    say("@@ suspend name=\(rest) failed reason=\"\(error.localizedDescription)\"")
                    try? await machine.resume()
                }
            case "shutdown":
                await shutDown(rest.isEmpty ? defaultShutdown : rest)
                return
            case "stop":
                await machine.stop()
                say("@@ stop hard=true")
                return
            default:
                say("@@ unknown command: \(line)")
            }
        }
        // End of the command file: shut down cleanly so the disk keeps every write.
        await shutDown(defaultShutdown)
    }
}
