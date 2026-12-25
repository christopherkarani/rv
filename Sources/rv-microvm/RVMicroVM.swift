import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVBoxHost
import RVMicroVMCore

/// The command line rv starts on both hosts, so that one set of arguments
/// fits both: on macOS `Packages/rv-microvm` compiles this file with
/// Containerization behind it, on Linux the main package does with
/// Firecracker (`LinuxAssets.swift`).
@main
struct RVMicroVM: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rv-microvm",
        abstract: "Run one command in a network-less Linux micro-VM (rv contained launch backend).",
        subcommands: [Prepare.self, Run.self, Status.self, Hold.self, Turn.self]
    )

    /// Empty without a HOME, which `RootOption` refuses.
    static var defaultRoot: String {
        ProcessInfo.processInfo.environment["HOME"].map { "\($0)/.config/rv/microvm" } ?? ""
    }
}

struct RootOption: ParsableArguments {
    @Option(help: "Micro-VM state directory.")
    var root: String = RVMicroVM.defaultRoot

    var layout: MicroVMLayout { MicroVMLayout(root: URL(fileURLWithPath: root, isDirectory: true)) }

    func validate() throws {
        guard root.hasPrefix("/") else { throw ValidationError("--root must be an absolute path") }
    }
}

struct Prepare: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Download and cache what the VM boots, and optionally an image."
    )

    @OptionGroup var root: RootOption

    @Option(help: "OCI image to pull and unpack, e.g. alpine:3.20.")
    var image: String?

    #if os(macOS)
    @Option(help: "rv-guest-relay to install (default: next to this executable).")
    var relayBinary: String?
    #endif

    @Option(help: "Folder to take --image from instead of downloading it (a local build of rv's agent image): an OCI image layout on a Mac, what build-linux.sh wrote on Linux.")
    var load: String?

    func run() async throws {
        var reference: String?
        if let image {
            switch ImageReference.normalize(image) {
            case .failure(let error): throw ValidationError(error.description)
            case .success(let value): reference = value
            }
        }
        if load != nil, reference == nil { throw ValidationError("--load needs --image (the reference to store it under)") }
        if let load, !load.hasPrefix("/") { throw ValidationError("--load must be an absolute path") }
        let folder = load.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let reporter = PrepareReporter(layout: root.layout)
        do {
            #if os(macOS)
            let relay = relayBinary.map { URL(fileURLWithPath: $0) } ?? siblingExecutable(MicroVMGuest.relayName)
            try await AssetPreparer(layout: root.layout, reporter: reporter).prepare(
                image: reference, relayBinary: relay, layoutDirectory: folder)
            #else
            try await LinuxAssets(layout: root.layout).prepare(image: reference, built: folder, reporter: reporter)
            #endif
        } catch {
            // rv says the reason plainly from this line; the helper's own
            // words stay for `--verbose`.
            reporter.failed(prepareFailure(error))
            report("prepare failed: \(error)")
            throw ExitCode(1)
        }
    }
}

struct Status: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Report whether launches can start without network access. Exit 0 when ready."
    )

    @OptionGroup var root: RootOption

    @Option(help: "Also require this image to be prepared.")
    var image: String?

    func run() async throws {
        var reference: String?
        if let image {
            switch ImageReference.normalize(image) {
            case .failure(let error): throw ValidationError(error.description)
            case .success(let value): reference = value
            }
        }
        #if os(macOS)
        let problems = await AssetStatus(layout: root.layout).problems(image: reference)
        #else
        let problems = LinuxAssets(layout: root.layout).problems(image: reference)
        #endif
        guard problems.isEmpty else {
            problems.forEach { print("not ready: \($0)") }
            throw ExitCode(1)
        }
        print("ready")
    }
}

struct Run: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run a guest command in a fresh micro-VM; exits with the guest's status (125: could not start)."
    )

    @OptionGroup var root: RootOption

    @Option(help: "Prepared OCI image.")
    var image: String

    @Option(help: "Host directory shared read-write at the same path; the guest working directory.")
    var workspace: String

    #if !os(macOS)
    @Option(help: "Boxed agent run: rv's private copy of --workspace, which the box takes its files from when this run boots it.")
    var source: String?

    @Flag(help: "Boxed agent run: ask at this terminal before a port that listens in the box opens on this computer.")
    var askPorts = false
    #endif

    @Option(help: "Virtual CPUs.")
    var cpus: Int = RunOptions.defaultCPUs

    @Option(name: .customLong("memory-mib"), help: "Guest memory in MiB.")
    var memoryMiB: Int = RunOptions.defaultMemoryMiB

    @Option(help: "Host loopback TCP port to expose at guest 127.0.0.1 (repeatable).")
    var relayPort: [Int] = []

    @Option(help: "Environment variable to copy from this process into the guest (repeatable).")
    var forwardEnv: [String] = []

    @Option(help: "Descriptor that receives --nonce once the guest command runs.")
    var handshakeFd: Int32?

    @Option(help: "Boxed agent run: the project's VM name (16-64 lowercase hex). The project is --workspace; its private copy, home and build disks persist and the VM stays warm for the next agent.")
    var boxId: String?

    @Option(help: "Boxed agent run: the agent's launcher name (claude, codex, agy, ...), which picks its seat in the shared VM.")
    var boxAgent: String?

    @Option(help: "Boxed agent run: guest loopback TCP port the Mac reaches at its own 127.0.0.1 (repeatable).")
    var publishPort: [Int] = []

    @Option(help: "Boxed agent run: the launch's folder under the project's home-stage (16-64 lowercase hex), whose files the guest home takes before the agent starts. Removed when the run ends.")
    var boxHomeStage: String?

    @Option(help: "Boxed agent run: rv's secret gateway port (also a --relay-port); gh in the guest reaches GitHub's API through it.")
    var gatewayPort: Int?

    @Option(help: "Boxed agent run: an add-on toolchain the VM attaches read-only when this run boots it, /opt/rv/<name>=<prepared image> (repeatable).")
    var addon: [String] = []

    @Option(help: "Handshake nonce.")
    var nonce: String?

    @Argument(parsing: .postTerminator, help: "Guest command; the executable is an absolute path in the image.")
    var command: [String] = []

    func run() async throws {
        #if os(macOS)
        let source: String? = nil
        let askPorts = false
        #endif
        let validated = RunOptions.validate(
            root: root.root,
            image: image,
            workspace: workspace,
            cpus: cpus,
            memoryMiB: memoryMiB,
            relayPorts: relayPort,
            forwardedEnvironment: forwardEnv,
            command: command,
            handshakeDescriptor: handshakeFd,
            nonce: nonce,
            hostCPUs: ProcessInfo.processInfo.activeProcessorCount,
            hostMemoryMiB: Int(ProcessInfo.processInfo.physicalMemory / 1_048_576),
            boxID: boxId,
            boxAgent: boxAgent,
            publishPorts: publishPort,
            boxHomeStage: boxHomeStage,
            gatewayPort: gatewayPort,
            addons: addon,
            source: source,
            asksPorts: askPorts
        )
        let options: RunOptions
        switch validated {
        case .failure(let error):
            report(error.description)
            throw ExitCode(MicroVMExit.usage)
        case .success(let value):
            options = value
        }
        let environment = ProcessInfo.processInfo.environment
        if let box = options.box {
            #if !os(macOS)
            guard options.source != nil else {
                report("on Linux --box-id also needs --source")
                throw ExitCode(MicroVMExit.usage)
            }
            #endif
            throw ExitCode(await BoxRunClient(options: options, box: box, hostEnvironment: environment).run())
        }
        #if os(macOS)
        let status = await MicroVMRunner(options: options, hostEnvironment: environment).run()
        throw ExitCode(status)
        #else
        report("on Linux it runs boxes only (--box-id)")
        throw ExitCode(MicroVMExit.couldNotEstablish)
        #endif
    }
}

/// Internal: the process that holds one project's warm VM. Started by
/// `run --box-id`; not for direct use.
struct Hold: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Hold one project's warm box VM (started by `run --box-id`).",
        shouldDisplay: false
    )

    @OptionGroup var root: RootOption

    @Option(help: "Prepared agent image.")
    var image: String

    @Option(help: "The project path.")
    var workspace: String

    @Option(help: "The project's VM name.")
    var boxId: String

    @Option(help: "Virtual CPUs.")
    var cpus: Int = RunOptions.defaultCPUs

    @Option(name: .customLong("memory-mib"), help: "Guest memory in MiB.")
    var memoryMiB: Int = RunOptions.defaultMemoryMiB

    @Option(help: "Add-on toolchain to attach read-only, /opt/rv/<name>=<prepared image> (repeatable).")
    var addon: [String] = []

    @Option(help: "Descriptor that receives one line: ready, busy or error: <why>.")
    var readyFd: Int32?

    func run() async throws {
        // Same checks as `run`, through the same validator.
        let validated = RunOptions.validate(
            root: root.root, image: image, workspace: workspace, cpus: cpus, memoryMiB: memoryMiB,
            relayPorts: [], forwardedEnvironment: [], command: ["/bin/true"], handshakeDescriptor: nil, nonce: nil,
            hostCPUs: ProcessInfo.processInfo.activeProcessorCount,
            hostMemoryMiB: Int(ProcessInfo.processInfo.physicalMemory / 1_048_576),
            boxID: boxId, boxAgent: "holder", addons: addon)
        guard case .success(let options) = validated, let box = options.box, readyFd.map({ $0 >= 3 }) ?? true else {
            if case .failure(let error) = validated { report(error.description) }
            throw ExitCode(MicroVMExit.usage)
        }
        let hold = BoxHoldOptions(
            layout: options.layout, image: options.image, project: box.project, id: box.id, cpus: options.cpus,
            memoryMiB: options.memoryMiB, addons: options.addons)
        throw ExitCode(await BoxHolderMain(options: hold, readyDescriptor: readyFd, boot: BoxMachine.start).run())
    }
}

func siblingExecutable(_ name: String) -> URL {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let path = Bundle.main.executableURL?.resolvingSymlinksInPath() ?? executable
    return path.deletingLastPathComponent().appendingPathComponent(name)
}
